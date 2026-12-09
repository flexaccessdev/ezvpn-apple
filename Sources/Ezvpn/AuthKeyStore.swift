import Combine
import Foundation
import Security
import TunnelCore

/// The app's shared, named client auth keys — the same model the desktop and
/// the flextunnel apps use: one list of keypairs that profiles reference by id,
/// so several profiles (or several servers) can authenticate with one device
/// identity instead of pasting the same secret into each.
///
/// The whole list persists as one JSON blob in the Keychain item
/// `AuthKeyKeychain.keyListService`: the names ride along with the secrets (they
/// aren't sensitive, but one storage home keeps the list atomic), and the
/// public key IDs are never stored — each is re-derived from its secret via the
/// FFI on load. A stored secret the core refuses is not a key and is dropped.
/// What says nothing about the keys is no reason to drop them — the Keychain
/// not handing the list over, a key's check failing — and neither is a list
/// that cannot be decoded: the list then counts as unread (`unread`), left as
/// stored, with every write refused.
///
/// The list is read once, when the app starts, and written whole, so one
/// running copy of the app is assumed, which is how macOS and iOS launch it.
/// A second copy forced open beside the first works from its own reading:
/// what it writes, or resets, replaces what the first has stored since.
///
/// The tunnel never reads this list; saving
/// a profile copies the selected key's secret into that profile's own Keychain
/// item, which is what the packet-tunnel provider resolves (see
/// `AuthKeyKeychain`).
@MainActor
final class AuthKeyStore: ObservableObject {
    /// One named keypair. `publicKeyId` ("mldsa87-id:…") is derived, not
    /// persisted.
    struct Key: Identifiable, Equatable {
        let id: String
        var name: String
        var secret: String
        var publicKeyId: String
    }

    /// A user-facing failure: the name rules, an invalid or duplicate secret,
    /// a secret whose check failed, a stored list that was not read in full,
    /// or a Keychain write that didn't land.
    struct ValidationError: Error {
        let message: String
    }

    /// Why `keys` is not the whole stored list. While one holds, every write
    /// is refused: it would replace the stored list with this view of it.
    enum Unread: Error, Equatable {
        /// The Keychain did not hand the list over (its reason). Reading
        /// again, at the next launch, may.
        case keychain(String)
        /// A stored key's check failed (the reason): that key is left out,
        /// and the ones that did check are listed. The next launch checks
        /// again.
        case check(String)
        /// What is stored is not a key list, and never will be: the only one
        /// `reset()` discards.
        case undecodable

        var message: String {
            switch self {
            case .keychain(let detail):
                return "Couldn't read the key list from the Keychain: \(detail) "
                    + "Keys can't be changed until it can be read."
            case .check(let reason):
                return "Couldn't read the whole key list: a stored key could not be "
                    + "checked (\(reason)). Keys can't be changed until it can be read."
            case .undecodable:
                return "The stored key list can't be decoded. "
                    + "Keys can't be changed until it is reset."
            }
        }
    }

    /// The persisted shape: everything but the derived public key ID.
    private struct StoredKey: Codable {
        var id: String
        var name: String
        var secret: String
    }

    @Published private(set) var keys: [Key] = []

    /// Why the stored list was not read in full, or nil when it was (an
    /// absent item counts: a fresh install has no keys). The list is read
    /// once, when the app starts.
    @Published private(set) var unread: Unread?

    /// Whether `keys` is the whole stored list. While it isn't, a key missing
    /// from it may still be stored.
    var readInFull: Bool { unread == nil }

    private let client: AuthKeyKeychainClient
    private let check: (String) -> AuthKey.Check

    init(
        client: AuthKeyKeychainClient = .current,
        check: @escaping (String) -> AuthKey.Check = AuthKey.check(secret:)
    ) {
        self.client = client
        self.check = check
        let stored: [StoredKey]
        switch Self.loadStored(client: client) {
        case .success(let records):
            stored = records
        case .failure(let reason):
            unread = reason
            return
        }
        // A record whose secret the core refuses is not a key — drop it
        // rather than carry one that can never connect. A check that failed
        // says nothing about its record, which may be a key: it is left out,
        // and the keys that did check stay usable.
        for record in stored {
            switch check(record.secret) {
            case .valid(let publicKeyId):
                keys.append(Key(
                    id: record.id, name: record.name, secret: record.secret,
                    publicKeyId: publicKeyId))
            case .refused:
                continue
            case .failed(let reason):
                unread = .check(reason)
            }
        }
        // Make the pruning stick, so a record that is no key doesn't sit in
        // the Keychain until the next add/rename/delete happens to rewrite
        // it (refused while the list is unread). Nothing to surface this
        // early — a failed write just leaves it there.
        if keys.count != stored.count { persist() }
    }

    /// Read the persisted list. Only an absent Keychain item means "no keys
    /// yet"; a Keychain failure or undecodable JSON must never pass as an
    /// empty list — the next write would then overwrite every stored key
    /// with nothing.
    private static func loadStored(
        client: AuthKeyKeychainClient
    ) -> Result<[StoredKey], Unread> {
        let json: String
        do {
            json = try AuthKeyKeychain.secret(
                account: AuthKeyKeychain.keyListAccount,
                service: AuthKeyKeychain.keyListService,
                client: client)
        } catch AuthKeyKeychainError.security(_, errSecItemNotFound) {
            return .success([])
        } catch AuthKeyKeychainError.invalidSecret {
            // An item that holds no text is no key list.
            return .failure(.undecodable)
        } catch {
            let detail = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
            return .failure(.keychain(detail))
        }
        guard
            let data = json.data(using: .utf8),
            let stored = try? JSONDecoder().decode([StoredKey].self, from: data)
        else {
            return .failure(.undecodable)
        }
        return .success(stored)
    }

    /// Discard a stored list that cannot be decoded, so that keys can be kept
    /// again: the Keychain item outlives the app being deleted, and nothing
    /// else would ever clear it. Returns a user-facing error when the removal
    /// didn't land. Any other unread list is left alone: its keys may be fine.
    func reset() -> ValidationError? {
        guard unread == .undecodable else { return nil }
        do {
            try AuthKeyKeychain.delete(
                account: AuthKeyKeychain.keyListAccount,
                service: AuthKeyKeychain.keyListService,
                client: client)
        } catch {
            let detail = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
            return .init(
                message: "Couldn't remove the stored key list from the Keychain: \(detail)")
        }
        unread = nil
        return nil
    }

    func key(id: String) -> Key? {
        keys.first { $0.id == id }
    }

    /// Validate and add a key: the name follows the same rules as a profile
    /// name (trimmed, required, unique case-insensitively) and the secret must
    /// parse. The same keypair twice under two names is an accidental re-add,
    /// not a use case.
    @discardableResult
    func add(name rawName: String, secret rawSecret: String) -> Result<Key, ValidationError> {
        if let unread { return .failure(.init(message: unread.message)) }
        let name: String
        switch validated(name: rawName, excluding: nil) {
        case .success(let valid): name = valid
        case .failure(let error): return .failure(error)
        }
        let secret = rawSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        let publicKeyId: String
        switch check(secret) {
        case .valid(let derived): publicKeyId = derived
        case .refused(let refusal): return .failure(.init(message: refusal.message))
        case .failed(let reason):
            // Not called invalid: the check said nothing about the secret.
            return .failure(.init(message: "The key could not be checked: \(reason)."))
        }
        if let other = keys.first(where: { $0.publicKeyId == publicKeyId }) {
            return .failure(.init(message: "Key \"\(other.name)\" already holds this secret."))
        }
        let key = Key(id: UUID().uuidString, name: name, secret: secret, publicKeyId: publicKeyId)
        keys.append(key)
        // A failed write means the key would vanish on relaunch — roll the list
        // back so what's on screen is what's actually stored, and say so.
        if let error = persist() {
            keys.removeLast()
            return .failure(error)
        }
        return .success(key)
    }

    /// Rename `id`; returns a user-facing error when the new name is invalid.
    func rename(id: String, to newName: String) -> ValidationError? {
        if let unread { return .init(message: unread.message) }
        guard let index = keys.firstIndex(where: { $0.id == id }) else { return nil }
        switch validated(name: newName, excluding: id) {
        case .success(let name):
            let previous = keys[index].name
            keys[index].name = name
            if let error = persist() {
                keys[index].name = previous
                return error
            }
            return nil
        case .failure(let error):
            return error
        }
    }

    /// Delete `id`; returns a user-facing error when the removal couldn't be
    /// written back (the key stays listed then, since it's still stored).
    ///
    /// Profiles already saved with this key keep working: their own Keychain
    /// copy of the secret is what connects. Deleting here only removes the key
    /// from the list the editor picks from.
    func delete(id: String) -> ValidationError? {
        if let unread { return .init(message: unread.message) }
        guard let index = keys.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = keys.remove(at: index)
        if let error = persist() {
            keys.insert(removed, at: index)
            return error
        }
        return nil
    }

    /// Validate a name with the profile-name rules (trimmed, non-empty, unique
    /// ignoring case/diacritics/width), rejecting duplicates of any key but
    /// `own`.
    private func validated(
        name raw: String, excluding own: String?
    ) -> Result<String, ValidationError> {
        let others = keys.filter { $0.id != own }.map(\.name)
        switch validateTunnelName(raw, existing: others) {
        case .success(let name):
            return .success(name)
        case .failure(.empty):
            return .failure(.init(message: "Key name is required."))
        case .failure(.duplicate):
            return .failure(.init(message: "Another key is already named that."))
        }
    }

    /// Write the whole list back to the Keychain, returning a user-facing
    /// error when it didn't land — a silently dropped write would lose keys
    /// at the next launch.
    @discardableResult
    private func persist() -> ValidationError? {
        // Never write over a list that wasn't read in full: what's in memory
        // is a partial view of it, so a write would destroy stored keys.
        if let unread { return .init(message: unread.message) }
        let stored = keys.map { StoredKey(id: $0.id, name: $0.name, secret: $0.secret) }
        guard
            let data = try? JSONEncoder().encode(stored),
            let json = String(data: data, encoding: .utf8)
        else {
            return .init(message: "Couldn't encode the key list.")
        }
        do {
            _ = try AuthKeyKeychain.store(
                json,
                account: AuthKeyKeychain.keyListAccount,
                service: AuthKeyKeychain.keyListService,
                client: client)
            return nil
        } catch {
            let detail = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
            return .init(message: "Couldn't save the key list to the Keychain: \(detail)")
        }
    }
}
