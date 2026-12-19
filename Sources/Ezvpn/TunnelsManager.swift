import Foundation
import NetworkExtension
import TunnelCore

/// Errors surfaced to the UI when managing profiles.
enum TunnelsManagerError: LocalizedError {
    case nameEmpty
    case nameDuplicate
    case system(Error)

    var errorDescription: String? {
        switch self {
        case .nameEmpty: return "Name can't be empty."
        case .nameDuplicate: return "A profile with that name already exists."
        case .system(let error): return error.localizedDescription
        }
    }
}

/// Owns the set of saved VPN profiles, each backed by its own
/// `NETunnelProviderManager` (all pointing at the same PacketTunnel extension).
/// SwiftUI-flavored counterpart of the WireGuard app's `TunnelsManager`: it
/// publishes an array of `TunnelContainer`, does the CRUD, serializes activation
/// (the app runs at most one tunnel at a time), and routes system status
/// notifications to the right container.
@MainActor
final class TunnelsManager: ObservableObject {
    @Published private(set) var tunnels: [TunnelContainer] = []
    @Published private(set) var menuBarIconState: MenuBarIconState = .disconnected
    @Published var lastError: String?
    /// How the running packet-tunnel process compares with this app; nil while
    /// no tunnel is connected (only a live provider process can answer). A
    /// `.mismatch` means the system is still running an older extension build.
    @Published private(set) var runningExtensionCheck: ExtensionVersionCheck?

    #if os(macOS)
    /// Activation state of the packet-tunnel system extension. On macOS the
    /// tunnel cannot start until this reaches `.active`; the UI surfaces the
    /// `.needsApproval`/`.failed` states so the user can act.
    @Published private(set) var systemExtensionState: SystemExtensionState = .idle
    private var systemExtensionManager: SystemExtensionManager?
    #endif

    /// Bundle id of the Packet Tunnel extension. It is always the app's own
    /// bundle id plus the ".PacketTunnel" suffix (see PRODUCT_BUNDLE_IDENTIFIER
    /// in project.yml), so deriving it from Bundle.main keeps it correct under
    /// any $(BUNDLE_ID_PREFIX) the build was signed with — no hardcoded prefix.
    private let providerBundleID = Bundle.main.bundleIdentifier! + ".PacketTunnel"

    /// The version the extension should be: every target shares the app's.
    private let appVersion = BundleVersion(infoDictionary: Bundle.main.infoDictionary)
    /// Bumped per extension-version check so a slow reply for an earlier
    /// session cannot overwrite a newer result.
    private var extensionCheckGeneration = 0

    private var statusObserver: NSObjectProtocol?
    private var configObserver: NSObjectProtocol?

    init() {
        // Observe globally (object: nil): every preferences reload materializes
        // new connection objects, so a per-object observer would go stale.
        statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange, object: nil, queue: .main
        ) { [weak self] note in
            let object = note.object
            Task { @MainActor in self?.handleStatusNotification(object) }
        }
        // Config edited/removed outside the app (e.g. deleted in Settings).
        configObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNConfigurationChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor in await self?.reload() }
        }
        #if os(macOS)
        // Kick off activation of the packet-tunnel system extension. This is
        // asynchronous (it may need user approval), so it runs alongside the
        // reload below rather than gating it.
        let sysext = SystemExtensionManager(
            extensionIdentifier: providerBundleID
        ) { [weak self] state in
            self?.systemExtensionState = state
        }
        systemExtensionManager = sysext
        sysext.activate()
        #endif
        Task {
            if KeychainBackend.current.isMock { await removeMockLeftovers() }
            await reload()
        }
    }

    deinit {
        if let statusObserver { NotificationCenter.default.removeObserver(statusObserver) }
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
    }

    // MARK: - Loading

    /// Re-read all VPN preferences, re-attaching reloaded managers to existing
    /// containers (so identity, observers, and in-flight activation state
    /// survive) and dropping any removed outside the app. Managers without the
    /// current stable-id + Keychain-reference format are ignored, and so are
    /// those of the other Keychain mode: an `EZVPN_KEYCHAIN=mock` run lists only
    /// the profiles it saved, a normal run never lists one of them.
    func reload() async {
        do {
            let managers = try await NETunnelProviderManager.loadAllFromPreferences()
            var next: [TunnelContainer] = []
            for manager in managers {
                guard
                    TunnelContainer.isMockKeychain(manager) == KeychainBackend.current.isMock,
                    let id = TunnelContainer.profileID(of: manager)
                else { continue }
                if let existing = tunnels.first(where: { $0.id == id }) {
                    existing.attach(manager)
                    existing.refreshStatus()
                    next.append(existing)
                } else if let container = TunnelContainer(manager: manager) {
                    observeStandby(of: container)
                    // A tunnel already running when the app opens (standby
                    // included) gets its runtime configuration queried too.
                    container.refreshStatus()
                    next.append(container)
                }
            }
            tunnels = next.sorted { tunnelNameIsLessThan($0.name, $1.name) }
            refreshMenuBarIconState()
            // Covers a tunnel left connected across an app update: the new app
            // launches while the old extension process keeps serving it.
            refreshExtensionVersionCheck()
        } catch {
            lastError = "load failed: \(error.localizedDescription)"
        }
    }

    /// An `EZVPN_KEYCHAIN=mock` run starts empty: the profiles an earlier mock
    /// run saved lost their secrets with that run's in-memory Keychain, so
    /// they are removed rather than listed unable to connect. Never touches a
    /// normal run's profiles.
    private func removeMockLeftovers() async {
        do {
            for manager in try await NETunnelProviderManager.loadAllFromPreferences()
            where TunnelContainer.isMockKeychain(manager) {
                try await manager.removeFromPreferences()
            }
        } catch {
            lastError = "removing earlier mock profiles failed: \(error.localizedDescription)"
        }
    }

    // MARK: - CRUD

    /// Save a new profile and return its container. Applies the iOS quirk that
    /// saving a fresh manager deactivates any currently active tunnel — the
    /// previously active one is restarted so adding a profile doesn't silently
    /// drop the user's connection.
    @discardableResult
    func add(
        _ profile: TunnelProfile,
        authKey: String,
        relayAuthToken: String?
    ) async throws -> TunnelContainer {
        let name = try validatedName(profile.name, excluding: nil)
        var profile = profile
        profile.name = name

        let activeTunnel = tunnels.first { $0.status.isInOperation }

        let passwordReference: Data
        do {
            passwordReference = try AuthKeyKeychain.store(
                authKey, for: profile.id)
        } catch {
            throw TunnelsManagerError.system(error)
        }
        // Store the optional relay token as a sibling secret. On failure, roll
        // back the auth key just stored for this never-saved profile id.
        do {
            try storeRelayToken(relayAuthToken, for: profile.id)
        } catch {
            // The profile id is a fresh UUID no saved profile references, so a
            // swallowed delete failure would leak the auth key forever —
            // surface it instead, keeping the storage failure as the primary.
            var rollbackErrors: [Error] = []
            do {
                try AuthKeyKeychain.delete(for: profile.id)
            } catch let rollbackError {
                rollbackErrors.append(rollbackError)
            }
            if rollbackErrors.isEmpty {
                throw TunnelsManagerError.system(error)
            }
            throw compoundSystemError(primary: error, rollback: rollbackErrors)
        }

        let manager = NETunnelProviderManager()
        manager.protocolConfiguration = makeProtocol(
            for: profile, passwordReference: passwordReference)
        manager.localizedDescription = name
        manager.isEnabled = true
        TunnelContainer.configureOnDemand(manager, for: profile)
        do {
            try await manager.saveToPreferences()
        } catch {
            // Roll back the secret(s) stored for this never-saved profile. Its id
            // is a fresh UUID no saved profile references, so a swallowed delete
            // failure would leak the Keychain item forever — surface it instead.
            var rollbackErrors: [Error] = []
            do {
                try AuthKeyKeychain.delete(for: profile.id)
            } catch let rollbackError {
                rollbackErrors.append(rollbackError)
            }
            do {
                try AuthKeyKeychain.delete(
                    for: profile.id, service: AuthKeyKeychain.relayService)
            } catch let rollbackError {
                rollbackErrors.append(rollbackError)
            }
            if !rollbackErrors.isEmpty {
                throw compoundSystemError(primary: error, rollback: rollbackErrors)
            }
            throw TunnelsManagerError.system(error)
        }
        // Saved: the profile and its secrets stand. A reload that fails only
        // leaves the manager as it was saved.
        try? await manager.loadFromPreferences()

        // A concurrent reload (triggered by our own save) may have already
        // inserted this profile — don't duplicate it.
        let container = tunnels.first(where: { $0.id == profile.id })
            ?? TunnelContainer(manager: manager)!
        observeStandby(of: container)
        if !tunnels.contains(where: { $0.id == container.id }) {
            tunnels.append(container)
            tunnels.sort { tunnelNameIsLessThan($0.name, $1.name) }
        }

        restoreAfterAddDeactivation(activeTunnel)
        refreshMenuBarIconState()
        return container
    }

    /// Rewrite an existing profile's configuration and/or name. If it is running
    /// and the config changed, restart it so the change takes effect.
    func modify(
        _ tunnel: TunnelContainer,
        to profile: TunnelProfile,
        authKey: String,
        relayAuthToken: String?
    ) async throws {
        let name = try validatedName(profile.name, excluding: tunnel)
        var profile = profile
        profile.name = name

        // Read the existing auth key before any mutation so a rollback can
        // restore it. A genuinely absent key (nothing to restore) is fine; a
        // read failure must abort before we touch the Keychain or preferences.
        let previousKey: String?
        do {
            previousKey = try tunnel.authKey()
        } catch AuthKeyKeychainError.missingPersistentReference {
            previousKey = nil
        } catch {
            throw TunnelsManagerError.system(error)
        }
        // The relay token is optional; a missing item reads back as nil.
        let previousRelayToken = tunnel.relayAuthToken()
        let passwordReference: Data
        do {
            passwordReference = try AuthKeyKeychain.store(
                authKey, for: profile.id)
        } catch {
            throw TunnelsManagerError.system(error)
        }
        do {
            try storeRelayToken(relayAuthToken, for: profile.id)
        } catch {
            // Restore the auth key we just overwrote, then abort. Mirror the
            // save-failure rollback below: restore the previous key if there
            // was one, otherwise delete the key just stored, and surface any
            // rollback failure instead of hiding it (the storage failure stays
            // the primary).
            var rollbackErrors: [Error] = []
            do {
                if let previousKey {
                    _ = try AuthKeyKeychain.store(previousKey, for: profile.id)
                } else {
                    try AuthKeyKeychain.delete(for: profile.id)
                }
            } catch let rollbackError {
                rollbackErrors.append(rollbackError)
            }
            if rollbackErrors.isEmpty {
                throw TunnelsManagerError.system(error)
            }
            throw compoundSystemError(primary: error, rollback: rollbackErrors)
        }

        tunnel.manager.protocolConfiguration = makeProtocol(
            for: profile, passwordReference: passwordReference)
        tunnel.manager.localizedDescription = name
        tunnel.manager.isEnabled = true
        // Turning the switch off disarms; turning it on arms it at the next
        // turn-on. An armed profile, up or down, is saved disarmed and turned
        // on again below by the app: on macOS the system's own start would use
        // the extension's copy of the old secrets, which only an
        // app-initiated start replaces.
        let restartArmed = tunnel.isOnDemandArmed && profile.connectOnDemand
        TunnelContainer.configureOnDemand(tunnel.manager, for: profile)
        if restartArmed { tunnel.manager.isOnDemandEnabled = false }
        do {
            try await tunnel.manager.saveToPreferences()
        } catch {
            // Best-effort rollback of both the Keychain secret and the in-memory
            // manager config; attempt both, but surface any rollback failure
            // instead of hiding it. The preference failure stays the primary.
            var rollbackErrors: [Error] = []
            do {
                if let previousKey {
                    _ = try AuthKeyKeychain.store(previousKey, for: profile.id)
                } else {
                    try AuthKeyKeychain.delete(for: profile.id)
                }
            } catch let rollbackError {
                rollbackErrors.append(rollbackError)
            }
            do {
                try storeRelayToken(previousRelayToken, for: profile.id)
            } catch let rollbackError {
                rollbackErrors.append(rollbackError)
            }
            do {
                try await tunnel.manager.loadFromPreferences()
            } catch let rollbackError {
                rollbackErrors.append(rollbackError)
            }
            if rollbackErrors.isEmpty {
                throw TunnelsManagerError.system(error)
            }
            throw compoundSystemError(primary: error, rollback: rollbackErrors)
        }
        // Saved: the edit and its secrets stand, as in `add`.
        try? await tunnel.manager.loadFromPreferences()
        tunnel.attach(tunnel.manager)
        tunnels.sort { tunnelNameIsLessThan($0.name, $1.name) }

        if tunnel.status.isInOperation {
            tunnel.isRestarting = true
            tunnel.startDeactivation()
        } else if restartArmed {
            await startActivation(of: tunnel)
        }
        refreshMenuBarIconState()
    }

    /// Delete a profile and its saved VPN configuration.
    func remove(_ tunnel: TunnelContainer) async throws {
        do {
            try await tunnel.manager.removeFromPreferences()
        } catch {
            throw TunnelsManagerError.system(error)
        }
        tunnels.removeAll { $0.id == tunnel.id }
        refreshMenuBarIconState()
        #if os(macOS)
        // The extension's System-keychain copy goes at the next connect. A
        // mock profile's copy lived in the extension's memory only.
        if !TunnelContainer.isMockKeychain(tunnel.manager) {
            DaemonSecretForgets().add(tunnel.id)
        }
        #endif
        var deleteErrors: [Error] = []
        do {
            try AuthKeyKeychain.delete(for: tunnel.id)
        } catch {
            deleteErrors.append(error)
        }
        do {
            try AuthKeyKeychain.delete(
                for: tunnel.id, service: AuthKeyKeychain.relayService)
        } catch {
            deleteErrors.append(error)
        }
        if let first = deleteErrors.first {
            throw TunnelsManagerError.system(first)
        }
    }

    /// Persist (or clear) the optional shared relay token for a profile. A nil or
    /// empty token deletes any stored item, so removing a relay token in the
    /// editor also removes the secret. The returned persistent reference is
    /// unused: the relay token is resolved by profile identity, not a
    /// `passwordReference` (there is only one of those per manager).
    private func storeRelayToken(_ token: String?, for profileID: UUID) throws {
        if let token, !token.isEmpty {
            _ = try AuthKeyKeychain.store(
                token, for: profileID, service: AuthKeyKeychain.relayService)
        } else {
            try AuthKeyKeychain.delete(
                for: profileID, service: AuthKeyKeychain.relayService)
        }
    }

    /// Combine a primary failure with one or more rollback failures so the
    /// rollback problem is surfaced rather than silently dropped, while the
    /// primary failure stays the root cause (both localized and chained).
    private func compoundSystemError(
        primary: Error, rollback rollbackErrors: [Error]
    ) -> TunnelsManagerError {
        let detail = rollbackErrors
            .map { $0.localizedDescription }
            .joined(separator: "; ")
        let combined = NSError(domain: "ezvpn", code: 1, userInfo: [
            NSLocalizedDescriptionKey:
                "\(primary.localizedDescription) "
                + "Rolling back the change also failed: \(detail)",
            NSUnderlyingErrorKey: primary as NSError,
        ])
        return .system(combined)
    }

    // MARK: - Activation

    /// Start `tunnel`, first tearing down any other active tunnel and waiting
    /// for it to fully stop.
    func startActivation(of tunnel: TunnelContainer) async {
        guard tunnels.contains(where: { $0.id == tunnel.id }) else { return }
        guard !tunnel.status.isInOperation, !tunnel.isWaiting else { return }
        // The core refuses a profile without a valid server key fingerprint:
        // never tear down a working tunnel to switch to one. The views show
        // why from the same check.
        guard !tunnel.lacksServerFingerprint else { return }

        // One tunnel stays on at a time: every other one armed on demand, up
        // or down between networks, is disarmed first, and the one that is up
        // is stopped below (looked up after the disarms, which may see it go
        // down). A disarm that fails leaves that tunnel free to come back, so
        // this one does not start (the other tunnel says why).
        for other in tunnels where other.id != tunnel.id && other.isOnDemandArmed {
            guard await other.setOnDemand(false) else { return }
        }
        if let active = tunnels.first(where: { $0.id != tunnel.id && $0.status.isInOperation }) {
            tunnel.isWaiting = true
            active.onDeactivated = { [weak tunnel] in
                // Skip if the waiter was cancelled before the active tunnel
                // finished deactivating (startDeactivation clears isWaiting).
                guard let tunnel, tunnel.isWaiting else { return }
                Task { @MainActor in await tunnel.startActivation() }
            }
            active.startDeactivation()
            refreshMenuBarIconState()
            return
        }
        await tunnel.startActivation()
        refreshMenuBarIconState()
    }

    /// Stop `tunnel`.
    func startDeactivation(of tunnel: TunnelContainer) {
        tunnel.isWaiting = false
        tunnel.startDeactivation()
        refreshMenuBarIconState()
    }

    #if os(macOS)
    /// Resubmit the system-extension activation request — what a relaunch
    /// does. When the registered extension is older than the bundled one,
    /// sysextd replaces it and terminates the old process (dropping the
    /// tunnel); the status change then re-runs the version check.
    func reactivateSystemExtension() {
        systemExtensionManager?.activate()
    }
    #endif

    // MARK: - Status routing

    private func handleStatusNotification(_ object: Any?) {
        guard
            let connection = object as? NEVPNConnection,
            let manager = connection.manager as? NETunnelProviderManager,
            let id = TunnelContainer.profileID(of: manager),
            let tunnel = tunnels.first(where: { $0.id == id })
        else { return }

        if connection.status == .disconnected {
            // Fire a pending waiter (a tunnel queued behind this one), then
            // handle a self-restart (config change / add knockdown).
            let onDeactivated = tunnel.onDeactivated
            tunnel.onDeactivated = nil
            onDeactivated?()

            if tunnel.isRestarting {
                tunnel.isRestarting = false
                Task { await tunnel.startActivation() }
                refreshMenuBarIconState()
                return
            }
        }
        tunnel.refreshStatus()
        refreshMenuBarIconState()
        refreshExtensionVersionCheck()
    }

    /// Re-check the running extension's version against the app's. Cleared
    /// when no tunnel is connected; queried whenever one is.
    private func refreshExtensionVersionCheck() {
        extensionCheckGeneration += 1
        let generation = extensionCheckGeneration
        guard
            let appVersion,
            let connected = tunnels.first(where: { $0.status == .connected })
        else {
            runningExtensionCheck = nil
            return
        }
        Task {
            let result = await connected.checkExtensionVersion(expected: appVersion)
            guard generation == extensionCheckGeneration else { return }
            runningExtensionCheck = result
        }
    }

    // MARK: - Helpers

    /// iOS deactivates the active tunnel when a new manager is saved; bring the
    /// previously active one back. If it's already fully down, start it now;
    /// otherwise mark it restarting so the status observer restarts it once it
    /// reaches `.disconnected`.
    ///
    /// macOS keeps each profile in an independent `NETunnelProviderManager`, so
    /// saving a new one never knocks the active tunnel down — there is nothing
    /// to restore. Marking it `isRestarting` there would strand it on a spurious
    /// "Reconnecting…" forever, since no `.disconnected` notification ever
    /// arrives to clear the flag.
    private func restoreAfterAddDeactivation(_ activeTunnel: TunnelContainer?) {
        #if os(iOS)
        guard let activeTunnel else { return }
        if activeTunnel.manager.connection.status == .disconnected {
            Task { await activeTunnel.startActivation() }
        } else {
            activeTunnel.isRestarting = true
        }
        #endif
    }

    private func makeProtocol(
        for profile: TunnelProfile,
        passwordReference: Data
    ) -> NETunnelProviderProtocol {
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = providerBundleID
        // serverAddress is shown in Settings > VPN; node id is fine here.
        proto.serverAddress = profile.serverNodeID
        var configuration = profile.providerConfiguration()
        if KeychainBackend.current.isMock {
            configuration[ProviderConfigKey.mockKeychain] = true
        }
        proto.providerConfiguration = configuration
        proto.passwordReference = passwordReference
        return proto
    }

    private func validatedName(_ raw: String, excluding: TunnelContainer?) throws -> String {
        let others = tunnels.filter { $0.id != excluding?.id }.map(\.name)
        switch validateTunnelName(raw, existing: others) {
        case .success(let name): return name
        case .failure(.empty): throw TunnelsManagerError.nameEmpty
        case .failure(.duplicate): throw TunnelsManagerError.nameDuplicate
        }
    }

    private func refreshMenuBarIconState() {
        menuBarIconState = .resolve(tunnels.map {
            (status: $0.manager.connection.status, standingBy: $0.standbyReason != nil)
        })
    }

    /// Keep the menu-bar icon in step with standby, which changes without a
    /// status notification.
    private func observeStandby(of container: TunnelContainer) {
        container.onStandbyChange = { [weak self] in self?.refreshMenuBarIconState() }
    }
}
