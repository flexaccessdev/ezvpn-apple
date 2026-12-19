import Foundation
import Security

/// macOS: the deleted profiles whose secrets the system extension still keeps
/// in the System keychain. The app cannot delete those (they belong to the
/// root daemon), so every connect hands this list to the extension in its
/// start options and the extension deletes them
/// (`TunnelStartOption.forgetProfileIDs`). An id stays listed until the app
/// sees both of its copies gone, so a start that never reached the extension,
/// or a delete that failed there, is retried at the next connect. Until then
/// the copies stay; nothing reads them, since a deleted profile has no
/// configuration to start.
struct DaemonSecretForgets {
    static let defaultsKey = "ezvpn.daemon-secrets-to-forget"

    private let defaults: UserDefaults
    private let isStored: (_ profileID: String, _ service: String) -> Bool

    init(
        defaults: UserDefaults = .standard,
        isStored: @escaping (_ profileID: String, _ service: String) -> Bool = Self.inSystemKeychain
    ) {
        self.defaults = defaults
        self.isStored = isStored
    }

    var all: [String] {
        defaults.stringArray(forKey: Self.defaultsKey) ?? []
    }

    func add(_ profileID: UUID) {
        let id = profileID.uuidString
        var ids = all
        guard !ids.contains(id) else { return }
        ids.append(id)
        defaults.set(ids, forKey: Self.defaultsKey)
    }

    /// The ids still to hand over: those whose copies are all gone leave the
    /// list.
    func pending() -> [String] {
        let left = all.filter { id in
            [AuthKeyKeychain.service, AuthKeyKeychain.relayService]
                .contains { isStored(id, $0) }
        }
        if left.isEmpty {
            defaults.removeObject(forKey: Self.defaultsKey)
        } else {
            defaults.set(left, forKey: Self.defaultsKey)
        }
        return left
    }

    /// Whether the System keychain still holds the item. Without
    /// kSecUseDataProtectionKeychain the lookup goes to the file-based
    /// keychains, the System keychain among them; it reads the item's
    /// attributes only, which a user process may without a prompt. Any answer
    /// but "not found" counts as still there, so the id is kept.
    static func inSystemKeychain(_ profileID: String, _ service: String) -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: profileID,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecReturnAttributes as String: true,
        ]
        return SecItemCopyMatching(query as CFDictionary, nil) != errSecItemNotFound
    }
}
