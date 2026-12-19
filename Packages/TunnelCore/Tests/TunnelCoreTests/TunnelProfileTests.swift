import XCTest
@testable import TunnelCore

final class TunnelProfileTests: XCTestCase {
    private func sample(
        id: UUID = UUID(),
        name: String = "Home",
        authKeyID: String = "key-1",
        relayURLs: [String] = ["https://relay.example"],
        relayQuicAddrDiscovery: Bool = false,
        routes: [String] = ["10.0.0.0/8"],
        routes6: [String] = ["fd00::/64"],
        dnsServers: [String] = ["10.22.33.10"],
        dnsMatchDomains: [String] = ["local.example.com"],
        connectOnDemand: Bool = true
    ) -> TunnelProfile {
        TunnelProfile(
            id: id, name: name,
            serverNodeID: "node-abc",
            serverFingerprint: "SHA384:fp",
            authKeyID: authKeyID,
            relayURLs: relayURLs, relayQuicAddrDiscovery: relayQuicAddrDiscovery,
            routes: routes, routes6: routes6,
            dnsServers: dnsServers, dnsMatchDomains: dnsMatchDomains,
            connectOnDemand: connectOnDemand
        )
    }

    func testConnectOnDemandIsOffWhenAbsent() {
        var conf = sample(connectOnDemand: true).providerConfiguration()
        XCTAssertEqual(conf["connect_on_demand"] as? Bool, true)
        conf["connect_on_demand"] = nil
        XCTAssertEqual(TunnelProfile.from(providerConfiguration: conf, name: "Home")?.connectOnDemand, false)
    }

    func testProviderConfigurationUsesExtensionKeys() {
        let conf = sample().providerConfiguration()
        // These keys are what PacketTunnelProvider.startTunnel reads.
        XCTAssertEqual(conf["server_node_id"] as? String, "node-abc")
        XCTAssertEqual(conf["server_fingerprint"] as? String, "SHA384:fp")
        XCTAssertEqual(conf["auth_key_id"] as? String, "key-1")
        XCTAssertEqual(conf["relay_urls"] as? [String], ["https://relay.example"])
        XCTAssertEqual(conf["relay_quic_addr_discovery"] as? Bool, false)
        XCTAssertEqual(conf["routes"] as? [String], ["10.0.0.0/8"])
        XCTAssertEqual(conf["routes6"] as? [String], ["fd00::/64"])
        XCTAssertEqual(conf["dns_servers"] as? [String], ["10.22.33.10"])
        XCTAssertEqual(conf["dns_match_domains"] as? [String], ["local.example.com"])
        XCTAssertNotNil(conf["profile_id"] as? String)
        XCTAssertEqual(conf["name"] as? String, "Home")
    }

    func testRoundTripPreservesEverything() {
        let profile = sample()
        let decoded = TunnelProfile.from(
            providerConfiguration: profile.providerConfiguration(),
            name: profile.name
        )
        XCTAssertEqual(decoded, profile)
    }

    func testRoundTripPreservesProfileID() {
        let id = UUID()
        let profile = sample(id: id)
        let decoded = TunnelProfile.from(
            providerConfiguration: profile.providerConfiguration(), name: profile.name)
        XCTAssertEqual(decoded?.id, id)
    }

    func testDecodeUsesPassedNameNotDictName() {
        // localizedDescription is the source of truth for the name; a stale
        // name key in the dict must not win.
        var conf = sample(name: "Old").providerConfiguration()
        conf["name"] = "Stale"
        let decoded = TunnelProfile.from(providerConfiguration: conf, name: "Renamed")
        XCTAssertEqual(decoded?.name, "Renamed")
    }

    func testEmptyArraysRoundTrip() {
        let profile = sample(authKeyID: "", relayURLs: [], routes: [], routes6: [],
                             dnsServers: [], dnsMatchDomains: [])
        let decoded = TunnelProfile.from(
            providerConfiguration: profile.providerConfiguration(), name: profile.name)
        XCTAssertEqual(decoded?.relayURLs, [])
        XCTAssertEqual(decoded?.routes, [])
        XCTAssertEqual(decoded?.routes6, [])
        XCTAssertEqual(decoded?.dnsServers, [])
        XCTAssertEqual(decoded?.dnsMatchDomains, [])
    }

    func testMissingOptionalKeysDefaultToEmpty() {
        let conf: [String: Any] = ["profile_id": UUID().uuidString]
        let decoded = TunnelProfile.from(providerConfiguration: conf, name: "Bare")
        XCTAssertEqual(decoded?.serverNodeID, "")
        XCTAssertEqual(decoded?.serverFingerprint, "")
        XCTAssertEqual(decoded?.authKeyID, "")
        XCTAssertEqual(decoded?.relayURLs, [])
        XCTAssertEqual(decoded?.relayQuicAddrDiscovery, true)
        XCTAssertEqual(decoded?.routes, [])
        XCTAssertEqual(decoded?.routes6, [])
        XCTAssertEqual(decoded?.dnsServers, [])
        XCTAssertEqual(decoded?.dnsMatchDomains, [])
    }

    func testMissingProfileIDFailsDecode() {
        let conf: [String: Any] = ["server_node_id": "x"]
        XCTAssertNil(TunnelProfile.from(providerConfiguration: conf, name: "NoID"))
    }

    func testUnparseableProfileIDFailsDecode() {
        let conf: [String: Any] = ["profile_id": "not-a-uuid"]
        XCTAssertNil(TunnelProfile.from(providerConfiguration: conf, name: "BadID"))
    }
}
