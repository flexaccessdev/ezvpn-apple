import Foundation
import NetworkExtension
import TunnelCore

extension NEVPNStatus {
    /// The tunnel session is doing something — not fully down. Used to decide
    /// whether a new activation must first wait for this one to deactivate.
    var isInOperation: Bool {
        switch self {
        case .connecting, .connected, .reasserting, .disconnecting: return true
        case .invalid, .disconnected: return false
        @unknown default: return false
        }
    }
}

/// One VPN profile, wrapping its `NETunnelProviderManager`. Mirrors the shape of
/// the WireGuard app's `TunnelContainer`, adapted to SwiftUI: an
/// `ObservableObject` whose `id` is the profile's stable UUID, so list rows
/// survive renames. `TunnelsManager` owns the array of these and drives their
/// lifecycle; a container never starts/stops itself except through the manager.
@MainActor
final class TunnelContainer: ObservableObject, Identifiable {
    let id: UUID
    @Published private(set) var name: String
    /// Raw system connection status.
    @Published private(set) var status: NEVPNStatus
    @Published private(set) var connectedDate: Date?
    @Published private(set) var runtimeInfo: TunnelRuntimeInfo? {
        didSet {
            if Self.standbyChanged(from: oldValue, to: runtimeInfo) { onStandbyChange?() }
        }
    }
    @Published var lastError: String?

    /// Set while this tunnel is queued behind another that must deactivate
    /// first — the UI shows it as connecting even though its own session is
    /// still down. Cleared when its real activation begins.
    @Published var isWaiting = false
    /// Set when the tunnel must stop and immediately start again (config
    /// changed while running, or an add knocked it down). The manager's status
    /// observer restarts it once it reaches `.disconnected`.
    @Published var isRestarting = false
    /// Set when the user turns the tunnel off, until that stop reaches
    /// `.disconnected`: the session it ends (a connect still waiting for the
    /// server included) is not an error to show.
    private var stoppedByUser = false
    /// The system's Connect On Demand rule is armed (`isOnDemandEnabled`):
    /// the system brings the tunnel up on any network until it is turned off
    /// here. The views count an armed tunnel as on, even while it is down
    /// between networks. See `OnDemand`.
    @Published private(set) var isOnDemandArmed: Bool

    /// The manager this container wraps. Owned/mutated by `TunnelsManager`;
    /// re-pointed on preference reloads via `attach`.
    var manager: NETunnelProviderManager

    /// Fired once when this tunnel next reaches `.disconnected` (used to start a
    /// tunnel that was waiting behind it). Consumed and cleared by the observer.
    var onDeactivated: (() -> Void)?

    /// True between `startActivation` and the resulting connected/disconnected.
    var isAttemptingActivation = false

    /// Called when the tunnel goes on or comes off standby as its runtime
    /// configuration reports it: no status notification marks that change.
    var onStandbyChange: (() -> Void)?

    /// Refreshes `runtimeInfo` while the tunnel is reasserting (see
    /// `pollWhileReasserting`).
    private var reassertPoll: Task<Void, Never>?

    /// Why the tunnel is on standby: the network overlap that has it withdraw
    /// its routes until the device leaves that network. nil while it routes or
    /// is down. The tunnel reports standby as reasserting, so the reason comes
    /// from its runtime configuration.
    var standbyReason: String? {
        Self.standbyReason(status: status, runtimeInfo: runtimeInfo)
    }

    /// `standbyReason` for a given status and runtime report: only a
    /// reasserting tunnel can be on standby, whatever an older report said.
    static func standbyReason(status: NEVPNStatus, runtimeInfo: TunnelRuntimeInfo?) -> String? {
        status == .reasserting ? runtimeInfo?.standbyReason : nil
    }

    /// Whether going from one runtime report to the next puts the tunnel on, or
    /// takes it off, standby (a change of reason alone does not).
    static func standbyChanged(from old: TunnelRuntimeInfo?, to new: TunnelRuntimeInfo?) -> Bool {
        (old?.standbyReason != nil) != (new?.standbyReason != nil)
    }

    /// What `runtimeInfo` becomes after a runtime query: the decoded reply, or
    /// for a failed query nothing, except while reasserting. Then the last report
    /// stays: a session being replaced has no reply but keeps its settings
    /// (standby included) applied, and a gap must not read as routing again.
    static func runtimeInfo(
        afterReply decoded: TunnelRuntimeInfo?, current: TunnelRuntimeInfo?, status: NEVPNStatus
    ) -> TunnelRuntimeInfo? {
        decoded ?? (status == .reasserting ? current : nil)
    }

    /// The decoded non-secret profile (connection params + name), or nil if the
    /// manager's providerConfiguration is malformed.
    var profile: TunnelProfile? {
        guard
            let proto = manager.protocolConfiguration as? NETunnelProviderProtocol,
            let conf = proto.providerConfiguration
        else { return nil }
        return TunnelProfile.from(providerConfiguration: conf, name: name)
    }

    /// The saved profile has no valid server key fingerprint, which the core
    /// requires: every connect entry point shows `Self.missingFingerprintNotice`
    /// and refuses to start. Derived from the saved profile, so it clears as
    /// soon as a corrected one is saved.
    var lacksServerFingerprint: Bool {
        guard let profile else { return false }
        return !ServerFingerprint.isValid(profile.serverFingerprint)
    }

    static let missingFingerprintNotice =
        "No server key fingerprint — edit the profile to enter it"

    /// Load the profile's auth key (the ML-DSA-87 secret it authenticates with)
    /// from the Keychain, only when a connect, the editor, or a rollback needs
    /// it. macOS reads by profile identity, iOS through the persistent
    /// reference (see AuthKeyKeychain for why).
    func authKey() throws -> String {
        #if os(macOS)
        return try AuthKeyKeychain.secret(forProfileID: id)
        #else
        guard
            let proto = manager.protocolConfiguration as? NETunnelProviderProtocol,
            let reference = proto.passwordReference
        else {
            throw AuthKeyKeychainError.missingPersistentReference
        }
        return try AuthKeyKeychain.secret(for: reference)
        #endif
    }

    /// Load the profile's optional shared relay token from the Keychain, or nil
    /// when none is stored. Unlike `authKey()` this is read by profile identity
    /// on both platforms (there is no second `passwordReference` slot to carry
    /// it), and a missing item is a normal "no token" result, not an error.
    func relayAuthToken() -> String? {
        try? AuthKeyKeychain.secret(
            forProfileID: id, service: AuthKeyKeychain.relayService)
    }

    /// The profile's stable UUID, read from the manager's providerConfiguration.
    /// A Keychain credential reference is part of the required format.
    static func profileID(of manager: NETunnelProviderManager) -> UUID? {
        guard
            let proto = manager.protocolConfiguration as? NETunnelProviderProtocol,
            let reference = proto.passwordReference,
            !reference.isEmpty,
            let conf = proto.providerConfiguration,
            let idString = conf[ProviderConfigKey.profileID] as? String
        else { return nil }
        return UUID(uuidString: idString)
    }

    /// Whether the manager was saved by an `EZVPN_KEYCHAIN=mock` run (see
    /// `KeychainBackend`).
    static func isMockKeychain(_ manager: NETunnelProviderManager) -> Bool {
        let proto = manager.protocolConfiguration as? NETunnelProviderProtocol
        return proto?.providerConfiguration?[ProviderConfigKey.mockKeychain] as? Bool == true
    }

    /// Fails when the manager carries no stable `profile_id` or has no Keychain
    /// credential reference.
    init?(manager: NETunnelProviderManager) {
        guard let id = TunnelContainer.profileID(of: manager) else { return nil }
        self.id = id
        self.manager = manager
        self.name = manager.localizedDescription ?? "Unnamed"
        self.status = manager.connection.status
        self.connectedDate = manager.connection.connectedDate
        self.isOnDemandArmed = manager.isOnDemandEnabled
    }

    /// Re-point at a freshly reloaded manager object (same profile), keeping this
    /// container's identity and observers intact.
    func attach(_ manager: NETunnelProviderManager) {
        self.manager = manager
        self.name = manager.localizedDescription ?? name
        isOnDemandArmed = manager.isOnDemandEnabled
    }

    /// Armed, and down: the system brings it up once it has a network (or
    /// retries a start that failed). Shown as "On demand".
    var isDownOnDemand: Bool {
        isOnDemandArmed && !status.isInOperation
    }

    /// Pull `status`/`connectedDate` from the system connection and refresh
    /// runtime info while connected. Surfaces the tunnel's own failure reason
    /// when a session ends unexpectedly (but not during an intentional restart).
    func refreshStatus() {
        let conn = manager.connection
        let previous = status
        status = conn.status
        connectedDate = conn.connectedDate

        if status == .connected || status == .reasserting {
            Task { await refreshRuntimeInfo() }
        } else {
            runtimeInfo = nil
        }
        if status == .reasserting { pollWhileReasserting() }

        let wasActive = previous == .connecting || previous == .connected
            || previous == .reasserting || previous == .disconnecting
        if status == .disconnected, wasActive, !isRestarting, !isWaiting, !stoppedByUser {
            fetchLastDisconnectError()
        }
        // The stop it was set for is over: a later session, started here or
        // from Settings, reports its errors again.
        if status == .disconnected { stoppedByUser = false }
    }

    /// Start this tunnel's session. Ensures the manager is enabled first, and
    /// retries once on a stale/invalid configuration by reloading — the
    /// difference between working on a clean device and after the user toggled
    /// the config in Settings > VPN.
    func startActivation(retriesRemaining: Int = 3) async {
        isWaiting = false
        stoppedByUser = false
        lastError = nil

        if !manager.isEnabled {
            manager.isEnabled = true
            do {
                try await manager.saveToPreferences()
                try await manager.loadFromPreferences()
            } catch {
                isAttemptingActivation = false
                lastError = "enable failed: \(error.localizedDescription)"
                return
            }
        }

        let options: [String: NSObject]?
        #if os(macOS)
        // A mock run leaves the real list (and the System keychain) alone.
        let forgets = KeychainBackend.current.isMock ? [] : DaemonSecretForgets().all
        // The system extension (a root daemon) cannot read the user's
        // data-protection keychain, so every app-initiated connect hands it
        // the secrets; the provider persists them in the System keychain for
        // system-initiated restarts. See AuthKeyKeychain.
        do {
            var startOptions: [String: NSObject] =
                [TunnelStartOption.authKey: try authKey() as NSString]
            // Optional; only handed over when the profile has a relay token.
            if let relayToken = relayAuthToken() {
                startOptions[TunnelStartOption.relayAuthToken] = relayToken as NSString
            }
            if !forgets.isEmpty {
                startOptions[TunnelStartOption.forgetProfileIDs] = forgets as NSArray
            }
            options = startOptions
        } catch {
            isAttemptingActivation = false
            lastError = "auth key unavailable: \(error.localizedDescription)"
            return
        }
        #else
        options = nil
        #endif

        do {
            isAttemptingActivation = true
            try (manager.connection as? NETunnelProviderSession)?.startTunnel(options: options)
            #if os(macOS)
            if !forgets.isEmpty { DaemonSecretForgets().remove(forgets) }
            #endif
            refreshStatus()
            // Armed after the start, not before: on macOS this app-initiated
            // start is what hands the extension the secrets it keeps for the
            // system's own starts (an armed rule could start it first).
            if profile?.connectOnDemand == true, !manager.isOnDemandEnabled {
                await setOnDemand(true)
            }
        } catch let error as NEVPNError
            where (error.code == .configurationInvalid || error.code == .configurationStale)
                && retriesRemaining > 0 {
            try? await manager.loadFromPreferences()
            await startActivation(retriesRemaining: retriesRemaining - 1)
        } catch {
            isAttemptingActivation = false
            lastError = "connect failed: \(error.localizedDescription)"
        }
    }

    /// Stop this tunnel's session, disarming Connect On Demand first: an
    /// armed rule would bring the tunnel straight back, so a disarm that fails
    /// stops nothing (`lastError` says why).
    func startDeactivation() {
        isAttemptingActivation = false
        // Only a session that is up or coming up has a stop to wait for.
        if manager.connection.status != .disconnected { stoppedByUser = true }
        guard manager.isOnDemandEnabled else {
            stopTunnel()
            return
        }
        Task {
            guard await setOnDemand(false) else {
                stoppedByUser = false
                isRestarting = false
                return
            }
            stopTunnel()
        }
    }

    private func stopTunnel() {
        (manager.connection as? NETunnelProviderSession)?.stopTunnel()
        refreshStatus()
    }

    /// Arm or disarm Connect On Demand and save it. A failed save keeps the
    /// state as it was and says why. Once saved the change stands: a reload
    /// that fails then leaves the manager as saved.
    @discardableResult
    func setOnDemand(_ on: Bool) async -> Bool {
        manager.isOnDemandEnabled = on
        do {
            try await manager.saveToPreferences()
        } catch {
            manager.isOnDemandEnabled = !on
            lastError = "connect on demand: \(error.localizedDescription)"
            return false
        }
        try? await manager.loadFromPreferences()
        isOnDemandArmed = manager.isOnDemandEnabled
        return true
    }

    /// The Connect On Demand rule for `profile`: connect on any network, or
    /// none (and disarmed) when the profile has it off. Armed separately, by
    /// `startActivation`.
    static func configureOnDemand(_ manager: NEVPNManager, for profile: TunnelProfile) {
        if profile.connectOnDemand {
            let rule = NEOnDemandRuleConnect()
            rule.interfaceTypeMatch = .any
            manager.onDemandRules = [rule]
        } else {
            manager.onDemandRules = nil
            manager.isOnDemandEnabled = false
        }
    }

    /// Send a one-byte query to the running tunnel process and return its raw
    /// reply (the WireGuard app's provider-message protocol). nil when the
    /// tunnel is down or the message could not be delivered.
    private func sendTunnelQuery(_ byte: UInt8) async -> Data? {
        guard
            status == .connected || status == .reasserting,
            let session = manager.connection as? NETunnelProviderSession
        else { return nil }
        return await withCheckedContinuation { continuation in
            do {
                try session.sendProviderMessage(Data([byte])) { data in
                    continuation.resume(returning: data)
                }
            } catch {
                continuation.resume(returning: nil)
            }
        }
    }

    /// Re-query the runtime configuration every few seconds while the tunnel is
    /// reasserting. Standby and an in-place reconnect both show as reasserting,
    /// and the status does not change when one turns into the other or the
    /// overlap changes, so no status notification would tell the app.
    private func pollWhileReasserting() {
        guard reassertPoll == nil else { return }
        reassertPoll = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard let self, self.status == .reasserting else { break }
                await self.refreshRuntimeInfo()
            }
            self?.reassertPoll = nil
        }
    }

    /// Ask the running tunnel for its applied network config (byte 0).
    func refreshRuntimeInfo() async {
        let decoded = await sendTunnelQuery(0).flatMap(TunnelSnapshotDecoder.runtimeInfo(from:))
        runtimeInfo = Self.runtimeInfo(afterReply: decoded, current: runtimeInfo, status: status)
    }

    /// Snapshot how the running tunnel currently reaches the server (byte 1):
    /// all discovered iroh paths, empty while none are established.
    func queryConnPaths() async -> TunnelConnectionSnapshot {
        guard let reply = await sendTunnelQuery(1) else {
            return TunnelConnectionSnapshot(paths: [], customRelays: [])
        }
        return TunnelSnapshotDecoder.connectionSnapshot(from: reply)
    }

    /// Ask the running tunnel process which build it is (byte 2) and compare
    /// it with this app. nil when the tunnel is not connected. An extension
    /// that predates the query answers nothing, so an empty reply counts as a
    /// mismatch; it is retried once first so a dropped message is not
    /// mistaken for a stale extension.
    func checkExtensionVersion(expected: BundleVersion) async -> ExtensionVersionCheck? {
        guard status == .connected else { return nil }
        var reply = await sendTunnelQuery(2)
        if reply == nil {
            try? await Task.sleep(for: .seconds(1))
            guard status == .connected else { return nil }
            reply = await sendTunnelQuery(2)
        }
        return checkRunningExtension(expected: expected, reply: reply)
    }

    private func fetchLastDisconnectError() {
        guard let session = manager.connection as? NETunnelProviderSession else { return }
        session.fetchLastDisconnectError { [weak self] error in
            guard let error else { return }
            // The system wraps the provider's own error in a generic
            // NEVPNConnectionError; prefer the underlying provider message.
            let nsError = error as NSError
            let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError
            let message = underlying?.localizedDescription ?? error.localizedDescription
            Task { @MainActor in self?.lastError = message }
        }
    }
}
