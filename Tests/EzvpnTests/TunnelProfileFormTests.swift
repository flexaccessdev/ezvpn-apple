import TunnelCore
import XCTest
@testable import ezvpn

final class TunnelProfileFormTests: XCTestCase {
    /// A well-formed server key fingerprint: `SHA384:` and 64 base64url chars.
    private static let fingerprint = "SHA384:" + String(repeating: "aB3-_x9Z", count: 8)

    func testRequiredFieldsIgnoreSurroundingWhitespace() {
        var form = TunnelProfileForm()
        XCTAssertFalse(form.hasRequiredFields)

        form.name = "  Home  "
        form.serverNodeID = "\nnode-id\t"
        form.authKeyID = " key-1 "
        XCTAssertFalse(form.hasRequiredFields)

        form.serverFingerprint = " \(Self.fingerprint) "
        XCTAssertTrue(form.hasRequiredFields)

        form.authKeyID = " \n\t "
        XCTAssertFalse(form.hasRequiredFields)
    }

    func testMakeSubmissionTrimsScalarsAndSplitsLists() throws {
        let id = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        var form = TunnelProfileForm()
        form.name = "  Office \n"
        form.serverNodeID = " node-id "
        form.serverFingerprint = "\n\(Self.fingerprint) "
        form.authKeyID = " key-1 "
        form.relayURLs = " https://relay.one , ,\nhttps://relay.two "
        form.routes = " 10.0.0.0/8,192.168.0.0/16 "
        form.routes6 = " fd00::/8, "

        let submission = try form.makeSubmission(id: id, includesDNS: false)
        let profile = submission.profile

        XCTAssertEqual(profile.id, id)
        XCTAssertEqual(profile.name, "Office")
        XCTAssertEqual(profile.serverNodeID, "node-id")
        XCTAssertEqual(profile.serverFingerprint, Self.fingerprint)
        XCTAssertEqual(profile.authKeyID, "key-1")
        XCTAssertEqual(profile.relayURLs, ["https://relay.one", "https://relay.two"])
        XCTAssertEqual(profile.routes, ["10.0.0.0/8", "192.168.0.0/16"])
        XCTAssertEqual(profile.routes6, ["fd00::/8"])
        XCTAssertEqual(profile.dnsServers, [])
        XCTAssertEqual(profile.dnsMatchDomains, [])
    }

    func testMakeSubmissionCarriesRelayTokenWithCustomRelays() throws {
        var form = requiredForm()
        form.relayURLs = " https://relay.one "
        form.relayAuthToken = "  shared-secret  "

        let submission = try form.makeSubmission(id: UUID(), includesDNS: false)

        XCTAssertEqual(submission.profile.relayURLs, ["https://relay.one"])
        // The relay token is a secret kept out of the profile (Keychain-stored).
        XCTAssertEqual(submission.relayAuthToken, "shared-secret")
    }

    func testMakeSubmissionDropsBlankRelayToken() throws {
        var form = requiredForm()
        form.relayURLs = "https://relay.one"
        form.relayAuthToken = "   "

        let submission = try form.makeSubmission(id: UUID(), includesDNS: false)

        XCTAssertNil(submission.relayAuthToken)
    }

    func testMakeSubmissionRejectsRelayTokenWithoutRelays() {
        var form = requiredForm()
        form.relayAuthToken = "shared-secret"

        XCTAssertThrowsError(try form.makeSubmission(id: UUID(), includesDNS: false)) { error in
            XCTAssertEqual(error as? TunnelProfileFormError, .relayTokenWithoutRelays)
        }
    }

    func testMakeSubmissionAcceptsRelayTokenWithWssRelays() throws {
        var form = requiredForm()
        form.relayURLs = "wss://relay.one, HTTPS://relay.two"
        form.relayAuthToken = "shared-secret"

        let submission = try form.makeSubmission(id: UUID(), includesDNS: false)

        XCTAssertEqual(submission.relayAuthToken, "shared-secret")
    }

    func testMakeSubmissionRejectsRelayTokenWithPlaintextRelay() {
        var form = requiredForm()
        form.relayURLs = "https://relay.one, http://relay.two"
        form.relayAuthToken = "shared-secret"

        XCTAssertThrowsError(try form.makeSubmission(id: UUID(), includesDNS: false)) { error in
            XCTAssertEqual(error as? TunnelProfileFormError, .relayTokenWithoutTLS("http://relay.two"))
        }
    }

    func testMakeSubmissionAcceptsRelayTokenWithRelaysOnThisDevice() throws {
        var form = requiredForm()
        form.relayURLs = "http://localhost:3340, HTTP://LocalHost./, ws://127.0.0.1:3340/, http://127.9.8.7/, "
            + "http://[::1]:3340/, http://[0:0:0:0:0:0:0:1]/, https://relay.one"
        form.relayAuthToken = "shared-secret"

        let submission = try form.makeSubmission(id: UUID(), includesDNS: false)

        XCTAssertEqual(submission.relayAuthToken, "shared-secret")
    }

    func testMakeSubmissionRejectsRelayTokenWithPlaintextRelayOffThisDevice() {
        for url in [
            "http://192.0.2.7:3340", "http://0.0.0.0:3340", "http://[::]:3340",
            "http://[::ffff:127.0.0.1]/", "http://[2001:db8::7]:3340",
            "http://localhost.example.com", "http://127.0.0.1.example.com", "htp://127.0.0.1:3340",
        ] {
            var form = requiredForm()
            form.relayURLs = "http://localhost:3340, \(url)"
            form.relayAuthToken = "shared-secret"

            XCTAssertThrowsError(try form.makeSubmission(id: UUID(), includesDNS: false), url) { error in
                XCTAssertEqual(error as? TunnelProfileFormError, .relayTokenWithoutTLS(url))
            }
        }
    }

    func testMakeSubmissionAllowsPlaintextRelayWithoutToken() throws {
        var form = requiredForm()
        form.relayURLs = "http://relay.one"

        let profile = try form.makeSubmission(id: UUID(), includesDNS: false).profile

        XCTAssertEqual(profile.relayURLs, ["http://relay.one"])
    }

    func testQuicAddrDiscoveryDefaultsOn() throws {
        let profile = try requiredForm().makeSubmission(id: UUID(), includesDNS: false).profile

        XCTAssertTrue(profile.relayQuicAddrDiscovery)
    }

    func testMakeSubmissionTurnsQuicAddrDiscoveryOffWithSingleRelay() throws {
        var form = requiredForm()
        form.relayURLs = "https://relay.one"
        form.relayQuicAddrDiscovery = false

        let profile = try form.makeSubmission(id: UUID(), includesDNS: false).profile

        XCTAssertEqual(profile.relayURLs, ["https://relay.one"])
        XCTAssertFalse(profile.relayQuicAddrDiscovery)
    }

    func testHasCustomRelaysParsesLikeSave() {
        var form = requiredForm()
        XCTAssertFalse(form.hasCustomRelays)
        form.relayURLs = " , ,\n "
        XCTAssertFalse(form.hasCustomRelays)
        form.relayURLs = ", https://relay.one"
        XCTAssertTrue(form.hasCustomRelays)
    }

    func testMakeSubmissionRejectsQuicAddrDiscoveryOffWithoutRelays() {
        var form = requiredForm()
        form.relayURLs = " , "
        form.relayQuicAddrDiscovery = false

        XCTAssertThrowsError(try form.makeSubmission(id: UUID(), includesDNS: false)) { error in
            XCTAssertEqual(error as? TunnelProfileFormError, .quicAddrDiscoveryOffWithoutRelays)
        }
    }

    func testMakeSubmissionNormalizesAndValidatesDNS() throws {
        var form = requiredForm()
        form.dnsServers = " 10.0.0.53, fd00::53 "
        form.dnsMatchDomains = " .Corp.Example. , DEV.EXAMPLE "

        let profile = try form.makeSubmission(id: UUID(), includesDNS: true).profile

        XCTAssertEqual(profile.dnsServers, ["10.0.0.53", "fd00::53"])
        XCTAssertEqual(profile.dnsMatchDomains, ["corp.example", "dev.example"])
    }

    func testMakeSubmissionRejectsInvalidDNS() {
        var form = requiredForm()
        form.dnsServers = "resolver.example"

        XCTAssertThrowsError(try form.makeSubmission(id: UUID(), includesDNS: true)) { error in
            XCTAssertEqual(
                error as? TunnelProfileFormError,
                .invalidDNS("DNS server is not an IP address: resolver.example")
            )
            XCTAssertEqual(
                (error as? LocalizedError)?.errorDescription,
                "DNS server is not an IP address: resolver.example"
            )
        }
    }

    func testMakeSubmissionRejectsMissingRequiredFields() {
        var form = requiredForm()
        form.authKeyID = "   "

        XCTAssertThrowsError(try form.makeSubmission(id: UUID(), includesDNS: true)) { error in
            XCTAssertEqual(error as? TunnelProfileFormError, .missingRequiredFields)
        }
    }

    func testMacOSConversionDropsDNSFields() throws {
        var form = requiredForm()
        form.dnsServers = "not-an-ip"
        form.dnsMatchDomains = "invalid/domain"

        let profile = try form.makeSubmission(id: UUID(), includesDNS: false).profile

        XCTAssertTrue(profile.dnsServers.isEmpty)
        XCTAssertTrue(profile.dnsMatchDomains.isEmpty)
    }

    func testProfileInitializationProducesEditableCSV() {
        let profile = TunnelProfile(
            name: "Home",
            serverNodeID: "node",
            serverFingerprint: Self.fingerprint,
            authKeyID: "key-1",
            relayURLs: ["relay-1", "relay-2"],
            relayQuicAddrDiscovery: false,
            routes: ["10.0.0.0/8"],
            routes6: ["fd00::/8"],
            dnsServers: ["10.0.0.53"],
            dnsMatchDomains: ["corp.example"],
            connectOnDemand: true
        )

        let form = TunnelProfileForm(profile: profile)
        XCTAssertTrue(form.connectOnDemand)

        XCTAssertEqual(form.name, "Home")
        XCTAssertEqual(form.serverNodeID, "node")
        XCTAssertEqual(form.serverFingerprint, Self.fingerprint)
        XCTAssertEqual(form.authKeyID, "key-1")
        XCTAssertEqual(form.relayURLs, "relay-1, relay-2")
        XCTAssertFalse(form.relayQuicAddrDiscovery)
        XCTAssertEqual(form.routes, "10.0.0.0/8")
        XCTAssertEqual(form.routes6, "fd00::/8")
        XCTAssertEqual(form.dnsServers, "10.0.0.53")
        XCTAssertEqual(form.dnsMatchDomains, "corp.example")
    }

    func testMakeSubmissionRejectsMalformedFingerprint() {
        var form = requiredForm()
        for bad in ["SHA384:short", String(Self.fingerprint.dropFirst(7)),
                    String(Self.fingerprint.dropLast()) + "+"] {
            form.serverFingerprint = bad
            XCTAssertThrowsError(try form.makeSubmission(id: UUID(), includesDNS: false)) {
                XCTAssertEqual($0 as? TunnelProfileFormError, .invalidServerFingerprint)
            }
        }
    }

    private func requiredForm() -> TunnelProfileForm {
        var form = TunnelProfileForm()
        form.name = "Home"
        form.serverNodeID = "node"
        form.serverFingerprint = Self.fingerprint
        form.authKeyID = "key-1"
        return form
    }
}
