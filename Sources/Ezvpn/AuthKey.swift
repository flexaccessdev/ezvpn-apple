import Foundation

/// Client auth keypair primitives, via the Rust FFI. A secret key
/// ("mldsa87-sec:…", an ML-DSA-87 key) authenticates the tunnel handshake; its
/// public key ID ("mldsa87-id:…", the public key's SHA-384 and a checksum) is not a
/// secret — it's what the user adds to the server's authorized-clients file,
/// and it's re-derived from the secret whenever needed rather than stored. The
/// app's named key list lives in `AuthKeyStore`.
enum AuthKey {
    struct Keypair {
        let secretKey: String
        let publicKeyId: String
    }

    /// Room for what the FFI writes about a key: the generated document (the
    /// public key ID, the secret and a date) fits in 512 bytes and the public
    /// key ID alone in 128, so twice the larger leaves margin.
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
              let publicKeyId = object["public_key_id"] as? String
        else { return nil }
        return Keypair(secretKey: secretKey, publicKeyId: publicKeyId)
    }

    /// Why a secret is not a key, in the core's words (a mistyped character
    /// fails the key's checksum, say), which never repeat the secret. `reason`
    /// is nil for an empty secret, which the core is not asked about.
    struct Refusal: Error, Equatable {
        let reason: String?
    }

    /// The public key ID of `secret`, or why it isn't a valid secret key —
    /// which also makes this the validator for pasted keys.
    static func derivePublicKeyId(forSecret secret: String) -> Result<String, Refusal> {
        guard !secret.isEmpty else { return .failure(Refusal(reason: nil)) }
        var buf = [CChar](repeating: 0, count: bufferSize)
        let ok = secret.withCString { ezvpn_client_public_key_id($0, &buf, buf.count) }
        // Success writes the ID here, failure the reason.
        let text = String(cString: buf)
        guard ok == 1 else { return .failure(Refusal(reason: text.isEmpty ? nil : text)) }
        return .success(text)
    }

    /// The public key ID of `secret`, or nil when it isn't a valid secret key.
    static func publicKeyId(forSecret secret: String) -> String? {
        try? derivePublicKeyId(forSecret: secret).get()
    }
}
