import Foundation

/// macOS: the profiles deleted since the last connect, whose secrets the
/// system extension still keeps in the System keychain. The app cannot delete
/// those (they belong to the root daemon), so it hands this list to the
/// extension in the next connect's start options and the extension deletes
/// them (`TunnelStartOption.forgetProfileIDs`). Until a connect, the copies
/// stay; nothing reads them, since a deleted profile has no configuration to
/// start.
struct DaemonSecretForgets {
    static let defaultsKey = "ezvpn.daemon-secrets-to-forget"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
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

    /// Drop `handedOver` once a start carried them, keeping any added since.
    func remove(_ handedOver: [String]) {
        let left = all.filter { !handedOver.contains($0) }
        if left.isEmpty {
            defaults.removeObject(forKey: Self.defaultsKey)
        } else {
            defaults.set(left, forKey: Self.defaultsKey)
        }
    }
}
