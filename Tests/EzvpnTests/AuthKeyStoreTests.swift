import Foundation
import Security
import XCTest
@testable import ezvpn

/// Covers the shared auth-key list: the FFI keypair primitives it is built on,
/// and the add/rename/delete rules plus the Keychain round trip.
@MainActor
final class AuthKeyStoreTests: XCTestCase {
    func testGenerateProducesADerivableKeypair() throws {
        let pair = try XCTUnwrap(AuthKey.generate(), "the FFI should generate a keypair")

        XCTAssertTrue(pair.secretKey.hasPrefix("mldsa87-sec:"))
        XCTAssertTrue(pair.authorizedKey.hasPrefix("mldsa87-sha384:"))
        // The authorized-keys entry is derived, never stored — so deriving it
        // again must give the same answer.
        XCTAssertEqual(AuthKey.authorizedKey(forSecret: pair.secretKey), pair.authorizedKey)
    }

    func testAuthorizedKeyRejectsAnythingThatIsNotASecretKey() {
        XCTAssertNil(AuthKey.authorizedKey(forSecret: ""))
        XCTAssertNil(AuthKey.authorizedKey(forSecret: "not-a-key"))
        // An authorized-keys entry is not a secret key.
        let pair = AuthKey.generate()
        XCTAssertNil(AuthKey.authorizedKey(forSecret: pair?.authorizedKey ?? "mldsa87-sha384:x"))
    }

    func testAddPersistsAndReloadsWithDerivedAuthorizedKeys() throws {
        // The fake's client closures hold it unowned, so keep it alive here.
        let storage = InMemoryKeychain()
        let client = storage.client
        let store = AuthKeyStore(client: client)
        let pair = try XCTUnwrap(AuthKey.generate())

        let added = try unwrapSuccess(store.add(name: "  this  mac  ", secret: " \(pair.secretKey) "))
        XCTAssertEqual(added.name, "this  mac")
        XCTAssertEqual(added.secret, pair.secretKey)
        XCTAssertEqual(added.authorizedKey, pair.authorizedKey)

        // A second store over the same storage sees the key, authorized-keys
        // entry and all (it is re-derived on load, not persisted).
        let reloaded = AuthKeyStore(client: client)
        XCTAssertEqual(reloaded.keys.count, 1)
        XCTAssertEqual(reloaded.keys.first?.id, added.id)
        XCTAssertEqual(reloaded.keys.first?.authorizedKey, pair.authorizedKey)
        XCTAssertEqual(reloaded.key(id: added.id)?.secret, pair.secretKey)
    }

    func testAddRejectsBadNamesAndSecrets() throws {
        let storage = InMemoryKeychain()
        let store = AuthKeyStore(client: storage.client)
        let pair = try XCTUnwrap(AuthKey.generate())
        let other = try XCTUnwrap(AuthKey.generate())

        XCTAssertNotNil(failure(store.add(name: "   ", secret: pair.secretKey)))
        XCTAssertNotNil(failure(store.add(name: "Laptop", secret: "not-a-secret")))
        _ = try unwrapSuccess(store.add(name: "Laptop", secret: pair.secretKey))
        // Same name (case-insensitively) and same keypair are both refused.
        XCTAssertNotNil(failure(store.add(name: "laptop", secret: other.secretKey)))
        XCTAssertNotNil(failure(store.add(name: "Phone", secret: pair.secretKey)))
        XCTAssertEqual(store.keys.count, 1)
    }

    func testRenameAndDelete() throws {
        let storage = InMemoryKeychain()
        let client = storage.client
        let store = AuthKeyStore(client: client)
        let first = try unwrapSuccess(
            store.add(name: "First", secret: try XCTUnwrap(AuthKey.generate()).secretKey))
        let second = try unwrapSuccess(
            store.add(name: "Second", secret: try XCTUnwrap(AuthKey.generate()).secretKey))

        XCTAssertNil(store.rename(id: first.id, to: "  Renamed  "))
        XCTAssertEqual(store.key(id: first.id)?.name, "Renamed")
        // A key can keep its own name; it cannot take another's.
        XCTAssertNil(store.rename(id: first.id, to: "Renamed"))
        XCTAssertNotNil(store.rename(id: first.id, to: "Second"))
        XCTAssertNotNil(store.rename(id: first.id, to: " "))
        XCTAssertEqual(store.key(id: first.id)?.name, "Renamed")

        XCTAssertNil(store.delete(id: second.id))
        XCTAssertEqual(store.keys.map(\.id), [first.id])
        XCTAssertEqual(AuthKeyStore(client: client).keys.map(\.id), [first.id])
    }

    func testAddRollsBackWhenTheKeychainWriteFails() throws {
        // A fresh install (reads find nothing) whose writes all fail.
        let store = AuthKeyStore(client: AuthKeyKeychainClient(
            add: { _ in (errSecIO, nil) },
            update: { _, _ in errSecIO },
            copyMatching: { _ in (errSecItemNotFound, nil) },
            delete: { _ in errSecItemNotFound }))
        let pair = try XCTUnwrap(AuthKey.generate())

        // The key would vanish on relaunch, so it must not be listed as added.
        XCTAssertNotNil(failure(store.add(name: "Laptop", secret: pair.secretKey)))
        XCTAssertTrue(store.keys.isEmpty)
    }

    func testAListThatCouldNotBeReadIsNeverWrittenOver() throws {
        // A read failure is not an empty list: the keys are still stored, so
        // every write must be refused rather than replace them with nothing.
        var writes = 0
        let store = AuthKeyStore(client: AuthKeyKeychainClient(
            add: { _ in writes += 1; return (errSecSuccess, Data()) },
            update: { _, _ in writes += 1; return errSecSuccess },
            copyMatching: { _ in (errSecInteractionNotAllowed, nil) },
            delete: { _ in writes += 1; return errSecSuccess }))
        let pair = try XCTUnwrap(AuthKey.generate())

        XCTAssertNotNil(failure(store.add(name: "Laptop", secret: pair.secretKey)))
        XCTAssertTrue(store.keys.isEmpty)
        XCTAssertEqual(writes, 0)
    }

    private func unwrapSuccess(
        _ result: Result<AuthKeyStore.Key, AuthKeyStore.ValidationError>,
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> AuthKeyStore.Key {
        switch result {
        case .success(let key):
            return key
        case .failure(let error):
            XCTFail("unexpected failure: \(error.message)", file: file, line: line)
            throw error
        }
    }

    private func failure(
        _ result: Result<AuthKeyStore.Key, AuthKeyStore.ValidationError>
    ) -> AuthKeyStore.ValidationError? {
        if case .failure(let error) = result { return error }
        return nil
    }
}
