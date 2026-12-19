import Foundation
import XCTest
@testable import ezvpn

final class DaemonSecretForgetsTests: XCTestCase {
    func testKeepsADeletedProfileUntilItsCopiesAreGone() throws {
        let suite = "ezvpn-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        // What the System keychain holds: (profile id, service) pairs.
        var stored: Set<String> = []
        let forgets = DaemonSecretForgets(defaults: defaults) { id, service in
            stored.contains("\(id)/\(service)")
        }
        XCTAssertEqual(forgets.pending(), [])

        let first = UUID()
        let second = UUID()
        stored.insert("\(first.uuidString)/\(AuthKeyKeychain.service)")
        stored.insert("\(second.uuidString)/\(AuthKeyKeychain.service)")
        stored.insert("\(second.uuidString)/\(AuthKeyKeychain.relayService)")
        forgets.add(first)
        forgets.add(first)
        forgets.add(second)
        XCTAssertEqual(forgets.pending(), [first.uuidString, second.uuidString])

        // A start that changed nothing: both stay to be handed over again.
        XCTAssertEqual(forgets.pending(), [first.uuidString, second.uuidString])
        // The extension deleted the first; the second's relay token is left.
        stored.remove("\(first.uuidString)/\(AuthKeyKeychain.service)")
        stored.remove("\(second.uuidString)/\(AuthKeyKeychain.service)")
        XCTAssertEqual(forgets.pending(), [second.uuidString])
        stored.removeAll()
        XCTAssertEqual(forgets.pending(), [])
        XCTAssertNil(defaults.object(forKey: DaemonSecretForgets.defaultsKey))
    }
}
