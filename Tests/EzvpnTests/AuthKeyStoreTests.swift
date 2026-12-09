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
        XCTAssertTrue(pair.publicKeyId.hasPrefix("mldsa87-id:"))
        // The public key ID is derived, never stored — so deriving it again
        // must give the same answer.
        XCTAssertEqual(
            AuthKey.check(secret: pair.secretKey), .valid(publicKeyId: pair.publicKeyId))
        // The core trims the secret first.
        XCTAssertEqual(
            AuthKey.check(secret: " \(pair.secretKey)\n"), .valid(publicKeyId: pair.publicKeyId))
    }

    func testCheckSaysWhyTheCoreRefusesASecret() throws {
        let pair = try XCTUnwrap(AuthKey.generate())
        // One character changed: the key's checksum no longer matches.
        let mistyped = pair.secretKey.dropLast() + (pair.secretKey.hasSuffix("A") ? "B" : "A")
        XCTAssertEqual(AuthKey.check(secret: String(mistyped)), .refused(.mistyped))

        XCTAssertEqual(AuthKey.check(secret: ""), .refused(.malformed))
        XCTAssertEqual(AuthKey.check(secret: "not-a-key"), .refused(.malformed))
        // A public key ID is not a secret key, and neither is one cut short.
        XCTAssertEqual(AuthKey.check(secret: pair.publicKeyId), .refused(.malformed))
        XCTAssertEqual(
            AuthKey.check(secret: String(pair.secretKey.dropLast())), .refused(.malformed))
    }

    func testAddSaysWhetherARefusedSecretWasMistyped() throws {
        let storage = InMemoryKeychain()
        let store = AuthKeyStore(client: storage.client)
        let pair = try XCTUnwrap(AuthKey.generate())
        let mistyped = pair.secretKey.dropLast() + (pair.secretKey.hasSuffix("A") ? "B" : "A")

        let error = try XCTUnwrap(failure(store.add(name: "Laptop", secret: String(mistyped))))
        XCTAssertEqual(error.message, AuthKey.Refusal.mistyped.message)
        XCTAssertFalse(error.message.contains(mistyped), "the error must not repeat the secret")
        // Something that is no key at all has no checksum to fail.
        let other = try XCTUnwrap(failure(store.add(name: "Laptop", secret: "not-a-secret")))
        XCTAssertEqual(other.message, AuthKey.Refusal.malformed.message)
        XCTAssertTrue(store.keys.isEmpty)
    }

    func testAddPersistsAndReloadsWithDerivedPublicKeyIds() throws {
        // The fake's client closures hold it unowned, so keep it alive here.
        let storage = InMemoryKeychain()
        let client = storage.client
        let store = AuthKeyStore(client: client)
        let pair = try XCTUnwrap(AuthKey.generate())

        let added = try unwrapSuccess(store.add(name: "  this  mac  ", secret: " \(pair.secretKey) "))
        XCTAssertEqual(added.name, "this  mac")
        XCTAssertEqual(added.secret, pair.secretKey)
        XCTAssertEqual(added.publicKeyId, pair.publicKeyId)

        // A second store over the same storage sees the key, public key ID
        // and all (it is re-derived on load, not persisted).
        let reloaded = AuthKeyStore(client: client)
        XCTAssertEqual(reloaded.keys.count, 1)
        XCTAssertEqual(reloaded.keys.first?.id, added.id)
        XCTAssertEqual(reloaded.keys.first?.publicKeyId, pair.publicKeyId)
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

        guard case .keychain = store.unread else {
            return XCTFail("a Keychain error should leave the list unread")
        }
        XCTAssertNotNil(failure(store.add(name: "Laptop", secret: pair.secretKey)))
        XCTAssertTrue(store.keys.isEmpty)
        // Its keys may be fine, so it is not one to reset either.
        XCTAssertNil(store.reset())
        XCTAssertFalse(store.readInFull)
        XCTAssertEqual(writes, 0)
    }

    /// A list read with a record the core refuses: that record is no key, so
    /// it is dropped and the pruned list is written back.
    func testARefusedRecordIsDroppedFromTheStoredList() throws {
        let storage = InMemoryKeychain()
        let client = storage.client
        let good = try XCTUnwrap(AuthKey.generate())
        let other = try XCTUnwrap(AuthKey.generate())
        let seeded = AuthKeyStore(client: client)
        let kept = try unwrapSuccess(seeded.add(name: "Kept", secret: good.secretKey))
        let dropped = try unwrapSuccess(seeded.add(name: "Dropped", secret: other.secretKey))

        // The second record is refused on the next read.
        let store = AuthKeyStore(client: client) { secret in
            secret == other.secretKey ? .refused(.mistyped) : AuthKey.check(secret: secret)
        }
        XCTAssertTrue(store.readInFull)
        XCTAssertEqual(store.keys.map(\.id), [kept.id])
        // It is gone from what is stored, not only from this view of it.
        XCTAssertEqual(AuthKeyStore(client: client).keys.map(\.id), [kept.id])
        XCTAssertNil(AuthKeyStore(client: client).key(id: dropped.id))
    }

    /// A check that failed says nothing about its record: the key stays
    /// stored, the ones that did check stay usable, and no write goes over
    /// the list until it is read in full.
    func testAFailedCheckLeavesTheStoredListAlone() throws {
        let storage = InMemoryKeychain()
        let client = storage.client
        let good = try XCTUnwrap(AuthKey.generate())
        let unchecked = try XCTUnwrap(AuthKey.generate())
        let seeded = AuthKeyStore(client: client)
        let kept = try unwrapSuccess(seeded.add(name: "Kept", secret: good.secretKey))
        let other = try unwrapSuccess(seeded.add(name: "Unchecked", secret: unchecked.secretKey))

        let store = AuthKeyStore(client: client) { secret in
            secret == unchecked.secretKey
                ? .failed("the key library failed") : AuthKey.check(secret: secret)
        }
        XCTAssertEqual(store.unread, .check("the key library failed"))
        XCTAssertEqual(store.keys.map(\.id), [kept.id])
        XCTAssertEqual(store.key(id: kept.id)?.secret, good.secretKey)

        // Every write is refused, with the reason, and nothing changes.
        let fresh = try XCTUnwrap(AuthKey.generate())
        let refused = try XCTUnwrap(failure(store.add(name: "New", secret: fresh.secretKey)))
        XCTAssertEqual(refused.message, AuthKeyStore.Unread.check("the key library failed").message)
        XCTAssertNotNil(store.rename(id: kept.id, to: "Renamed"))
        XCTAssertNotNil(store.delete(id: kept.id))
        XCTAssertEqual(store.keys.map(\.name), ["Kept"])
        XCTAssertNil(store.reset(), "only an undecodable list is reset")
        XCTAssertEqual(store.unread, .check("the key library failed"))

        // Both keys are still stored: the next read, whose checks work, has them.
        XCTAssertEqual(
            Set(AuthKeyStore(client: client).keys.map(\.id)), [kept.id, other.id])
    }

    /// A pasted key whose check failed is not added, and is not called invalid.
    func testAddDoesNotCallAKeyInvalidWhenItsCheckFailed() throws {
        let storage = InMemoryKeychain()
        let store = AuthKeyStore(client: storage.client) { _ in .failed("out of memory") }
        let pair = try XCTUnwrap(AuthKey.generate())

        let error = try XCTUnwrap(failure(store.add(name: "Laptop", secret: pair.secretKey)))
        XCTAssertEqual(error.message, "The key could not be checked: out of memory.")
        XCTAssertTrue(store.keys.isEmpty)
        XCTAssertTrue(AuthKeyStore(client: storage.client).keys.isEmpty)
    }

    /// What is stored is not a key list and never will be: it counts as
    /// unread, not as empty, until it is reset — the one write that goes over it.
    func testAnUndecodableListIsUnreadUntilItIsReset() throws {
        let storage = InMemoryKeychain()
        let client = storage.client
        _ = try AuthKeyKeychain.store(
            "not a key list",
            account: AuthKeyKeychain.keyListAccount,
            service: AuthKeyKeychain.keyListService,
            client: client)

        let store = AuthKeyStore(client: client)
        XCTAssertEqual(store.unread, .undecodable)
        let pair = try XCTUnwrap(AuthKey.generate())
        XCTAssertNotNil(failure(store.add(name: "Laptop", secret: pair.secretKey)))
        XCTAssertEqual(AuthKeyStore(client: client).unread, .undecodable)

        XCTAssertNil(store.reset())
        XCTAssertTrue(store.readInFull)
        let added = try unwrapSuccess(store.add(name: "Laptop", secret: pair.secretKey))
        XCTAssertEqual(AuthKeyStore(client: client).keys.map(\.id), [added.id])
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
