import Foundation

/// Client auth keypair primitives, via the Rust FFI. A secret key
/// ("mldsa87-sec:…", an ML-DSA-87 key) authenticates the tunnel handshake; its
/// authorized-keys entry ("mldsa87-sha384:…", the public key's SHA-384) is not
/// a secret — it's what the user puts on the server's authorized_keys file, and
/// it's re-derived from the secret whenever needed rather than stored. The app's named key list lives in `AuthKeyStore`.
enum AuthKey {
    struct Keypair {
        let secretKey: String
        let authorizedKey: String
    }

    /// Room for what the FFI writes about a key: the generated document (the
    /// entry, the secret and a date) fits in 512 bytes and the entry alone in
    /// 128, so twice the larger leaves margin.
    private static let bufferSize = 1024

    /// Generate a fresh ML-DSA-87 keypair. Nil only if the FFI misbehaves (or the
    /// system RNG is unavailable).
    static func generate() -> Keypair? {
        // The FFI writes a truncated prefix of the document — secret material
        // included — when the buffer is too small, so zero it before it goes
        // out of scope rather than leaving a partial secret in memory.
        var buf = [CChar](repeating: 0, count: bufferSize)
        defer { for index in buf.indices { buf[index] = 0 } }
        guard ezvpn_generate_client_key(&buf, buf.count) == 1,
              let data = String(cString: buf).data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let secretKey = object["secret_key"] as? String,
              let authorizedKey = object["authorized_key"] as? String
        else { return nil }
        return Keypair(secretKey: secretKey, authorizedKey: authorizedKey)
    }

    /// The authorized-keys entry of `secret`, or nil when it isn't a valid
    /// secret key — which also makes this the validator for pasted keys.
    static func authorizedKey(forSecret secret: String) -> String? {
        guard !secret.isEmpty else { return nil }
        var buf = [CChar](repeating: 0, count: bufferSize)
        let ok = secret.withCString { ezvpn_client_authorized_key($0, &buf, buf.count) }
        guard ok == 1 else { return nil }
        return String(cString: buf)
    }
}
