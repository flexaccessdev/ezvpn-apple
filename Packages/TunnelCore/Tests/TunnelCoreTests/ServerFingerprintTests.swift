import XCTest
@testable import TunnelCore

final class ServerFingerprintTests: XCTestCase {
    /// A real fingerprint's shape: `SHA384:` and 64 base64url characters.
    private let valid = "SHA384:" + String(repeating: "aB3-_x9Z", count: 8)

    func testAcceptsCanonicalFingerprint() {
        XCTAssertTrue(ServerFingerprint.isValid(valid))
    }

    func testTrimsSurroundingWhitespaceLikeTheCore() {
        XCTAssertTrue(ServerFingerprint.isValid("  \(valid)\n"))
    }

    func testRejectsWrongPrefix() {
        XCTAssertFalse(ServerFingerprint.isValid(""))
        XCTAssertFalse(ServerFingerprint.isValid(String(valid.dropFirst(7))))
        XCTAssertFalse(ServerFingerprint.isValid("sha384:" + valid.dropFirst(7)))
        XCTAssertFalse(ServerFingerprint.isValid("SHA256:" + valid.dropFirst(7)))
    }

    func testRejectsWrongLength() {
        XCTAssertFalse(ServerFingerprint.isValid(String(valid.dropLast())))
        XCTAssertFalse(ServerFingerprint.isValid(valid + "A"))
    }

    func testRejectsCharactersOutsideBase64URL() {
        // Standard base64's + and /, padding, and inner whitespace.
        for bad in ["+", "/", "=", " "] {
            XCTAssertFalse(ServerFingerprint.isValid(String(valid.dropLast()) + bad), bad)
        }
    }
}
