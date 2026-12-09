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

    /// What the core makes of a secret.
    enum Check: Equatable {
        /// A secret key, with its public key ID.
        case valid(publicKeyId: String)
        /// Not a key.
        case refused(Refusal)
        /// The check itself failed (the reason), which says nothing about the
        /// secret: it may be a key.
        case failed(String)
    }

    /// Why the core refused a secret key.
    enum Refusal: Equatable {
        /// It has a secret key's shape and its checksum does not match.
        case mistyped
        /// It is not a secret key: another prefix, characters or length.
        case malformed

        var message: String {
            switch self {
            case .mistyped:
                return "The secret key's checksum does not match: "
                    + "check it for a mistyped character."
            case .malformed:
                return "Not a valid secret key (expected mldsa87-sec: "
                    + "and 48 more characters)."
            }
        }
    }

    /// What the core makes of `secret`, which it trims first: its public key
    /// ID, or which refusal it gets — that makes this the validator for
    /// pasted keys. The core's return value says which; nothing is read out
    /// of its message. A check that itself failed is `.failed`, never a
    /// refusal, so a stored key is not taken for something that is no key.
    static func check(secret: String) -> Check {
        var buf = [CChar](repeating: 0, count: bufferSize)
        let status = secret.withCString { ezvpn_client_public_key_id($0, &buf, buf.count) }
        let written = String(cString: buf)
        switch status {
        case 1: return .valid(publicKeyId: written)
        case EZVPN_SECRET_KEY_MISTYPED: return .refused(.mistyped)
        case EZVPN_SECRET_KEY_MALFORMED: return .refused(.malformed)
        default:
            let reason = written.trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
            return .failed(reason.isEmpty ? "unknown error" : reason)
        }
    }
}
