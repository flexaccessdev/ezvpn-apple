import Foundation
import XCTest
@testable import ezvpn

final class DaemonSecretForgetsTests: XCTestCase {
    func testKeepsTheDeletedProfilesUntilAStartHandsThemOver() throws {
        let suite = "ezvpn-tests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let forgets = DaemonSecretForgets(defaults: defaults)
        XCTAssertEqual(forgets.all, [])

        let first = UUID()
        let second = UUID()
        forgets.add(first)
        forgets.add(first)
        XCTAssertEqual(forgets.all, [first.uuidString])

        // A start hands over what was listed; one deleted meanwhile stays.
        let handedOver = forgets.all
        forgets.add(second)
        forgets.remove(handedOver)
        XCTAssertEqual(forgets.all, [second.uuidString])
        forgets.remove(forgets.all)
        XCTAssertNil(defaults.object(forKey: DaemonSecretForgets.defaultsKey))
    }
}
