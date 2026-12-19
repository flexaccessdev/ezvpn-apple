import AppKit
import NetworkExtension
import SwiftUI
import TunnelCore
import XCTest
@testable import ezvpn

@MainActor
final class AppModelTests: XCTestCase {
    func testVPNStatusOperationClassification() {
        XCTAssertFalse(NEVPNStatus.invalid.isInOperation)
        XCTAssertFalse(NEVPNStatus.disconnected.isInOperation)
        XCTAssertTrue(NEVPNStatus.connecting.isInOperation)
        XCTAssertTrue(NEVPNStatus.connected.isInOperation)
        XCTAssertTrue(NEVPNStatus.reasserting.isInOperation)
        XCTAssertTrue(NEVPNStatus.disconnecting.isInOperation)
    }

    func testVPNStatusDisplayText() {
        XCTAssertEqual(NEVPNStatus.invalid.displayText, "Not configured")
        XCTAssertEqual(NEVPNStatus.disconnected.displayText, "Disconnected")
        XCTAssertEqual(NEVPNStatus.connecting.displayText, "Connecting…")
        XCTAssertEqual(NEVPNStatus.connected.displayText, "Connected")
        XCTAssertEqual(NEVPNStatus.reasserting.displayText, "Reconnecting…")
        XCTAssertEqual(NEVPNStatus.disconnecting.displayText, "Disconnecting…")
    }

    func testMenuBarIconStateTracksEstablishedVPN() {
        XCTAssertEqual(MenuBarIconState.resolve([]), .disconnected)
        XCTAssertEqual(
            MenuBarIconState.resolve([
                (.invalid, false), (.disconnected, false), (.connecting, false),
            ]),
            .disconnected
        )
        XCTAssertEqual(MenuBarIconState.resolve([(.connected, false)]), .connected)
        XCTAssertEqual(MenuBarIconState.resolve([(.reasserting, false)]), .connected)
        XCTAssertEqual(
            MenuBarIconState.resolve([(.disconnected, false), (.connected, false)]),
            .connected
        )
    }

    func testMenuBarIconStateShowsStandbyApartFromConnected() {
        XCTAssertEqual(MenuBarIconState.resolve([(.reasserting, true)]), .standby)
        XCTAssertEqual(
            MenuBarIconState.resolve([(.reasserting, true), (.disconnected, false)]),
            .standby
        )
        XCTAssertEqual(
            MenuBarIconState.resolve([(.reasserting, true), (.connected, false)]),
            .connected
        )
    }

    func testMenuBarIconStateProvidesAssetAndAccessibilityLabels() {
        XCTAssertEqual(MenuBarIconState.disconnected.imageName, "MenuBarIcon")
        XCTAssertEqual(MenuBarIconState.disconnected.accessibilityLabel, "ezvpn, disconnected")
        XCTAssertEqual(MenuBarIconState.standby.imageName, "MenuBarStandbyIcon")
        XCTAssertEqual(MenuBarIconState.standby.accessibilityLabel, "ezvpn, standby")
        XCTAssertEqual(MenuBarIconState.connected.imageName, "MenuBarConnectedIcon")
        XCTAssertEqual(MenuBarIconState.connected.accessibilityLabel, "ezvpn, connected")
    }

    func testMenuBarIconAssetsAreBundled() {
        for state in [MenuBarIconState.disconnected, .standby, .connected] {
            XCTAssertNotNil(NSImage(named: state.imageName), state.imageName)
        }
    }

    func testStandbyReasonCountsOnlyWhileReasserting() {
        let standby = runtimeInfo(standby: Self.overlap)
        XCTAssertEqual(
            TunnelContainer.standbyReason(status: .reasserting, runtimeInfo: standby),
            Self.overlap)
        // An in-place reconnect also reasserts, with no standby reported.
        XCTAssertNil(TunnelContainer.standbyReason(
            status: .reasserting, runtimeInfo: runtimeInfo(standby: nil)))
        XCTAssertNil(TunnelContainer.standbyReason(status: .reasserting, runtimeInfo: nil))
        // A report left over from standby means nothing once the status moved on.
        for status: NEVPNStatus in [.connected, .connecting, .disconnecting, .disconnected] {
            XCTAssertNil(
                TunnelContainer.standbyReason(status: status, runtimeInfo: standby), "\(status)")
        }
    }

    func testStandbyChangeIsOnAndOffNotTheReason() {
        let routing = runtimeInfo(standby: nil)
        let standby = runtimeInfo(standby: Self.overlap)
        let otherStandby = runtimeInfo(
            standby: "split-tunnel route 10.0.0.0/8 overlaps current network 10.1.0.0/16 on en0")

        XCTAssertTrue(TunnelContainer.standbyChanged(from: routing, to: standby))
        XCTAssertTrue(TunnelContainer.standbyChanged(from: standby, to: routing))
        XCTAssertTrue(TunnelContainer.standbyChanged(from: nil, to: standby))
        XCTAssertTrue(TunnelContainer.standbyChanged(from: standby, to: nil))
        XCTAssertFalse(TunnelContainer.standbyChanged(from: standby, to: otherStandby))
        XCTAssertFalse(TunnelContainer.standbyChanged(from: routing, to: nil))
        XCTAssertFalse(TunnelContainer.standbyChanged(from: nil, to: nil))
    }

    func testFailedRuntimeQueryKeepsLastReportOnlyWhileReasserting() {
        let standby = runtimeInfo(standby: Self.overlap)
        let routing = runtimeInfo(standby: nil)

        // A reply always wins.
        XCTAssertEqual(
            TunnelContainer.runtimeInfo(afterReply: routing, current: standby, status: .reasserting),
            routing)
        XCTAssertEqual(
            TunnelContainer.runtimeInfo(afterReply: standby, current: nil, status: .reasserting),
            standby)
        // No reply while reasserting (a session being replaced): keep standby.
        XCTAssertEqual(
            TunnelContainer.runtimeInfo(afterReply: nil, current: standby, status: .reasserting),
            standby)
        // No reply in any other state: nothing is known.
        XCTAssertNil(
            TunnelContainer.runtimeInfo(afterReply: nil, current: routing, status: .connected))
        XCTAssertNil(
            TunnelContainer.runtimeInfo(afterReply: nil, current: standby, status: .disconnected))
    }

    func testStandbyIndicatorIsYellowApartFromReconnectingOrange() {
        XCTAssertEqual(
            TunnelContainer.indicatorColor(status: .reasserting, standingBy: true), .yellow)
        XCTAssertEqual(
            TunnelContainer.indicatorColor(status: .reasserting, standingBy: false), .orange)
        XCTAssertEqual(
            TunnelContainer.indicatorColor(status: .connecting, standingBy: false), .orange)
        XCTAssertEqual(
            TunnelContainer.indicatorColor(status: .connected, standingBy: false), .green)
    }

    func testContainerIsNotOnStandbyWhileDown() throws {
        // A fresh container reads its status from an unsaved manager (not
        // reasserting), so it never reports standby.
        let container = try XCTUnwrap(TunnelContainer(manager: makeManager(
            configuration: [ProviderConfigKey.profileID: UUID().uuidString])))
        XCTAssertNotEqual(container.status, .reasserting)
        XCTAssertNil(container.standbyReason)
    }

    func testManagerErrorsHaveUserFacingDescriptions() {
        XCTAssertEqual(TunnelsManagerError.nameEmpty.errorDescription, "Name can't be empty.")
        XCTAssertEqual(
            TunnelsManagerError.nameDuplicate.errorDescription,
            "A profile with that name already exists."
        )
    }

    func testProfileIDRequiresValidUUID() {
        XCTAssertNil(TunnelContainer.profileID(of: makeManager(configuration: [:])))
        XCTAssertNil(
            TunnelContainer.profileID(
                of: makeManager(configuration: [ProviderConfigKey.profileID: "not-a-uuid"])
            )
        )

        let id = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        XCTAssertEqual(
            TunnelContainer.profileID(
                of: makeManager(configuration: [ProviderConfigKey.profileID: id.uuidString])
            ),
            id
        )

        let managerWithoutCredential = makeManager(
            configuration: [ProviderConfigKey.profileID: id.uuidString],
            passwordReference: nil
        )
        XCTAssertNil(TunnelContainer.profileID(of: managerWithoutCredential))
    }

    func testConnectOnDemandRuleFollowsTheProfile() throws {
        let profile = TunnelProfile(
            name: "Home", serverNodeID: "node", serverFingerprint: "SHA384:fp", authKeyID: "key-1",
            relayURLs: [], relayQuicAddrDiscovery: true, routes: [], routes6: [],
            dnsServers: [], dnsMatchDomains: [], connectOnDemand: true
        )
        let manager = makeManager(configuration: profile.providerConfiguration())

        // On: one connect rule for any network, not armed until a turn-on.
        TunnelContainer.configureOnDemand(manager, for: profile)
        let rule = try XCTUnwrap(manager.onDemandRules?.first as? NEOnDemandRuleConnect)
        XCTAssertEqual(manager.onDemandRules?.count, 1)
        XCTAssertEqual(rule.interfaceTypeMatch, .any)
        XCTAssertFalse(manager.isOnDemandEnabled)

        // Off: no rule, and an armed one is disarmed.
        manager.isOnDemandEnabled = true
        var off = profile
        off.connectOnDemand = false
        TunnelContainer.configureOnDemand(manager, for: off)
        XCTAssertNil(manager.onDemandRules)
        XCTAssertFalse(manager.isOnDemandEnabled)
    }

    func testAnArmedTunnelThatIsDownIsOnDemand() throws {
        let manager = makeManager(configuration: [ProviderConfigKey.profileID: UUID().uuidString])
        manager.isOnDemandEnabled = true
        let container = try XCTUnwrap(TunnelContainer(manager: manager))
        XCTAssertTrue(container.isOnDemandArmed)
        XCTAssertTrue(container.isDownOnDemand)
    }

    func testContainerInitializesFromManagerAndDecodesProfile() throws {
        let profile = TunnelProfile(
            id: UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!,
            name: "Configuration name is not authoritative",
            serverNodeID: "node-id",
            serverFingerprint: "SHA384:fp",
            authKeyID: "key-1",
            relayURLs: ["relay"],
            relayQuicAddrDiscovery: false,
            routes: ["10.0.0.0/8"],
            routes6: ["fd00::/8"],
            dnsServers: ["10.0.0.53"],
            dnsMatchDomains: ["corp.example"]
        )
        let manager = makeManager(
            name: "Localized Name",
            configuration: profile.providerConfiguration()
        )

        let container = try XCTUnwrap(TunnelContainer(manager: manager))

        XCTAssertEqual(container.id, profile.id)
        XCTAssertEqual(container.name, "Localized Name")
        XCTAssertTrue(container.manager === manager)
        XCTAssertEqual(container.profile?.id, profile.id)
        XCTAssertEqual(container.profile?.name, "Localized Name")
        XCTAssertEqual(container.profile?.serverNodeID, "node-id")
        XCTAssertEqual(container.profile?.serverFingerprint, "SHA384:fp")
        XCTAssertEqual(container.profile?.authKeyID, "key-1")
        XCTAssertEqual(container.profile?.dnsMatchDomains, ["corp.example"])
    }

    func testContainerFlagsProfileWithoutValidServerFingerprint() throws {
        let id = UUID()
        func container(fingerprint: String?) throws -> TunnelContainer {
            var conf: [String: Any] = [ProviderConfigKey.profileID: id.uuidString]
            conf[ProviderConfigKey.serverFingerprint] = fingerprint
            return try XCTUnwrap(TunnelContainer(manager: makeManager(configuration: conf)))
        }

        XCTAssertTrue(try container(fingerprint: nil).lacksServerFingerprint)
        XCTAssertTrue(try container(fingerprint: "SHA384:short").lacksServerFingerprint)
        XCTAssertFalse(try container(
            fingerprint: "SHA384:" + String(repeating: "aB3-_x9Z", count: 8)
        ).lacksServerFingerprint)
    }

    func testContainerRejectsManagerWithoutStableIdentity() {
        XCTAssertNil(TunnelContainer(manager: makeManager(configuration: [:])))
    }

    func testAuthKeyKeychainRoundTripAndUpdate() throws {
        let id = UUID()
        let storage = InMemoryKeychain()
        let client = storage.client
        defer { try? AuthKeyKeychain.delete(for: id, client: client) }

        let firstReference = try AuthKeyKeychain.store(
            "mldsa87-sec:first", for: id, client: client)
        XCTAssertFalse(firstReference.isEmpty)
        XCTAssertEqual(
            try AuthKeyKeychain.secret(forProfileID: id, client: client),
            "mldsa87-sec:first"
        )

        let updatedReference = try AuthKeyKeychain.store(
            "mldsa87-sec:updated", for: id, client: client)
        XCTAssertEqual(updatedReference, firstReference)
        XCTAssertEqual(
            try AuthKeyKeychain.secret(forProfileID: id, client: client),
            "mldsa87-sec:updated"
        )

        try AuthKeyKeychain.delete(for: id, client: client)
        XCTAssertThrowsError(
            try AuthKeyKeychain.secret(forProfileID: id, client: client))
    }

    func testRelayTokenCoexistsWithAuthKeyUnderSameProfile() throws {
        let id = UUID()
        let storage = InMemoryKeychain()
        let client = storage.client
        let relay = AuthKeyKeychain.relayService
        defer {
            try? AuthKeyKeychain.delete(for: id, client: client)
            try? AuthKeyKeychain.delete(for: id, service: relay, client: client)
        }

        _ = try AuthKeyKeychain.store("mldsa87-sec:key", for: id, client: client)
        _ = try AuthKeyKeychain.store(
            "relay-token", for: id, service: relay, client: client)

        // The two secrets are independent despite sharing the profile id.
        XCTAssertEqual(
            try AuthKeyKeychain.secret(forProfileID: id, client: client),
            "mldsa87-sec:key")
        XCTAssertEqual(
            try AuthKeyKeychain.secret(forProfileID: id, service: relay, client: client),
            "relay-token")

        // Deleting the relay secret leaves the auth key intact.
        try AuthKeyKeychain.delete(for: id, service: relay, client: client)
        XCTAssertThrowsError(
            try AuthKeyKeychain.secret(forProfileID: id, service: relay, client: client))
        XCTAssertEqual(
            try AuthKeyKeychain.secret(forProfileID: id, client: client),
            "mldsa87-sec:key")
    }

    func testAttachReplacesManagerButPreservesFallbackName() throws {
        let id = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
        let configuration = [ProviderConfigKey.profileID: id.uuidString]
        let original = makeManager(name: "Original", configuration: configuration)
        let replacement = makeManager(name: nil, configuration: configuration)
        let container = try XCTUnwrap(TunnelContainer(manager: original))

        container.attach(replacement)

        XCTAssertTrue(container.manager === replacement)
        XCTAssertEqual(container.name, "Original")
    }

    private static let overlap =
        "split-tunnel route 10.22.32.0/20 overlaps current network 10.22.32.0/20 on en0"

    private func runtimeInfo(standby: String?) -> TunnelRuntimeInfo {
        TunnelRuntimeInfo(
            assignedIP: "10.131.0.2", assignedIP6: nil, mtu: 1280,
            includedRoutes: standby == nil ? ["10.22.32.0/20"] : [], includedRoutes6: [],
            bypassRoutes: [], bypassRoutes6: [], dnsServers: [], dnsMatchDomains: [],
            standbyReason: standby)
    }

    private func makeManager(
        name: String? = nil,
        configuration: [String: Any],
        passwordReference: Data? = Data([0x01])
    ) -> NETunnelProviderManager {
        let proto = NETunnelProviderProtocol()
        proto.providerBundleIdentifier = "com.example.PacketTunnel"
        proto.serverAddress = "node"
        proto.providerConfiguration = configuration
        proto.passwordReference = passwordReference

        let manager = NETunnelProviderManager()
        manager.localizedDescription = name
        manager.protocolConfiguration = proto
        return manager
    }
}
