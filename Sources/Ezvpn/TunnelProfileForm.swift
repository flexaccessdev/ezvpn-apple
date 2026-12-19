import Foundation
import Network
import TunnelCore

/// Editable text representation of a tunnel profile.
///
/// SwiftUI owns this value while the profile editor is on screen. Keeping the
/// parsing and validation here makes the form-to-model boundary deterministic
/// and testable without presenting a view or touching NetworkExtension.
struct TunnelProfileForm: Equatable {
    var name = ""
    var serverNodeID = ""
    /// The server key fingerprint (`SHA384:…`) the profile pins; required.
    var serverFingerprint = ""
    /// The picked entry of the shared auth-key list (`AuthKeyStore.Key.id`);
    /// empty until the user picks one. The secret itself never enters the form —
    /// the editor resolves it from the store when saving.
    var authKeyID = ""
    var relayURLs = ""
    var relayAuthToken = ""
    /// On by default, as in the core; only custom relays can turn it off.
    var relayQuicAddrDiscovery = true
    var routes = ""
    var routes6 = ""
    var dnsServers = ""
    var dnsMatchDomains = ""
    var connectOnDemand = false

    init() {}

    init(profile: TunnelProfile, relayAuthToken: String = "") {
        name = profile.name
        serverNodeID = profile.serverNodeID
        serverFingerprint = profile.serverFingerprint
        authKeyID = profile.authKeyID
        relayURLs = profile.relayURLs.joined(separator: ", ")
        self.relayAuthToken = relayAuthToken
        relayQuicAddrDiscovery = profile.relayQuicAddrDiscovery
        routes = profile.routes.joined(separator: ", ")
        routes6 = profile.routes6.joined(separator: ", ")
        dnsServers = profile.dnsServers.joined(separator: ", ")
        dnsMatchDomains = profile.dnsMatchDomains.joined(separator: ", ")
        connectOnDemand = profile.connectOnDemand
    }

    /// Whether the relay URLs field holds at least one URL, parsed as Save
    /// parses it (so a stray comma is not a relay).
    var hasCustomRelays: Bool {
        !Self.splitCSV(relayURLs).isEmpty
    }

    var hasRequiredFields: Bool {
        !Self.trimmed(name).isEmpty
            && !Self.trimmed(serverNodeID).isEmpty
            && !Self.trimmed(serverFingerprint).isEmpty
            && !Self.trimmed(authKeyID).isEmpty
    }

    /// Validate the editor fields and separate the non-secret profile from the
    /// relay token that will be written directly to the Keychain. The auth key
    /// is referenced by id here; the editor resolves its secret from
    /// `AuthKeyStore` and hands that to `TunnelsManager` separately.
    ///
    /// DNS fields are accepted only on iOS. macOS deliberately preserves the
    /// host's DNS configuration, so its caller passes `includesDNS: false`.
    func makeSubmission(id: UUID, includesDNS: Bool) throws -> TunnelProfileSubmission {
        guard hasRequiredFields else {
            throw TunnelProfileFormError.missingRequiredFields
        }
        // Checked here so a mistyped fingerprint is caught on save rather than
        // as a failed connect; the format is exact (see `ServerFingerprint`).
        guard ServerFingerprint.isValid(serverFingerprint) else {
            throw TunnelProfileFormError.invalidServerFingerprint
        }

        let dnsServerList = includesDNS ? Self.splitCSV(dnsServers) : []
        let dnsMatchDomainList = includesDNS
            ? Self.splitCSV(dnsMatchDomains).map(normalizedDNSMatchDomain)
            : []

        if let message = splitDNSValidationError(
            servers: dnsServerList,
            matchDomains: dnsMatchDomainList
        ) {
            throw TunnelProfileFormError.invalidDNS(message)
        }

        let relayURLList = Self.splitCSV(relayURLs)
        let relayToken = Self.trimmed(relayAuthToken)
        // The relay token is only valid with custom relays; reject it up front
        // rather than letting the core fail the connection later.
        if !relayToken.isEmpty, relayURLList.isEmpty {
            throw TunnelProfileFormError.relayTokenWithoutRelays
        }
        // The core sends the token only over TLS, or to a relay on the same
        // device: it refuses the session when any relay URL is neither.
        if !relayToken.isEmpty,
           let insecure = relayURLList.first(where: { !Self.takesRelayToken($0) }) {
            throw TunnelProfileFormError.relayTokenWithoutTLS(insecure)
        }
        // Likewise for QUIC address discovery: the default relays serve it, and
        // the core refuses the setting without custom relays.
        if !relayQuicAddrDiscovery, relayURLList.isEmpty {
            throw TunnelProfileFormError.quicAddrDiscoveryOffWithoutRelays
        }

        return TunnelProfileSubmission(
            profile: TunnelProfile(
                id: id,
                name: Self.trimmed(name),
                serverNodeID: Self.trimmed(serverNodeID),
                serverFingerprint: Self.trimmed(serverFingerprint),
                authKeyID: Self.trimmed(authKeyID),
                relayURLs: relayURLList,
                relayQuicAddrDiscovery: relayQuicAddrDiscovery,
                routes: Self.splitCSV(routes),
                routes6: Self.splitCSV(routes6),
                dnsServers: dnsServerList,
                dnsMatchDomains: dnsMatchDomainList,
                connectOnDemand: connectOnDemand
            ),
            // Kept out of the profile: the relay token is a secret and is
            // persisted in the Keychain, like the auth key. nil == no token.
            relayAuthToken: relayToken.isEmpty ? nil : relayToken
        )
    }

    /// Whether `url` may carry the relay token, the core's rule: an https or
    /// wss relay URL, or an http or ws one on this device — a loopback IP
    /// address (127.0.0.0/8, ::1) or localhost, where the token never leaves
    /// the device. Schemes and localhost compare case-insensitively.
    private static func takesRelayToken(_ url: String) -> Bool {
        guard let components = URLComponents(string: url),
              let scheme = components.scheme?.lowercased() else { return false }
        switch scheme {
        case "https", "wss": return true
        case "http", "ws": return isOnThisDevice(components.host)
        default: return false
        }
    }

    private static func isOnThisDevice(_ host: String?) -> Bool {
        guard var host, !host.isEmpty else { return false }
        // An IPv6 host is written in brackets.
        if host.hasPrefix("["), host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        // By the address bytes: Network's isLoopback leaves out most of
        // 127.0.0.0/8, which the core counts as loopback.
        if let address = IPv4Address(host) {
            return address.rawValue.first == 127
        }
        if let address = IPv6Address(host) {
            return address.rawValue == Data(repeating: 0, count: 15) + [1]
        }
        let name = host.lowercased()
        return name == "localhost" || name == "localhost."
    }

    private static func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func splitCSV(_ value: String) -> [String] {
        value.split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

/// The editor's validated output keeps the secret separate from the profile
/// model that is serialized into Network Extension preferences.
struct TunnelProfileSubmission: Equatable {
    let profile: TunnelProfile
    /// Optional shared relay bearer token, kept separate from the profile
    /// because it is a secret (Keychain-stored). nil means no token.
    let relayAuthToken: String?
}

enum TunnelProfileFormError: LocalizedError, Equatable {
    case missingRequiredFields
    case invalidServerFingerprint
    case invalidDNS(String)
    case relayTokenWithoutRelays
    case relayTokenWithoutTLS(String)
    case quicAddrDiscoveryOffWithoutRelays

    var errorDescription: String? {
        switch self {
        case .missingRequiredFields:
            "Name, server node id, server key fingerprint, and auth key are required."
        case .invalidServerFingerprint:
            "That is not a server key fingerprint. Paste the one the server logs at "
                + "startup: SHA384: followed by 64 characters."
        case .invalidDNS(let message): message
        case .relayTokenWithoutRelays: "A relay token requires at least one relay URL."
        case .relayTokenWithoutTLS(let url):
            "A relay token is only sent over https:// or wss:// relay URLs, or http:// or ws:// ones "
                + "on this device (a loopback address or localhost), and \(url) is neither."
        case .quicAddrDiscoveryOffWithoutRelays:
            "QUIC address discovery can only be turned off with at least one relay URL."
        }
    }
}
