import Foundation

/// The fingerprint of an ezvpn server's authentication key, which a profile
/// pins: the server must prove the key behind it on every connection before
/// the client sends it anything, its own key included.
public enum ServerFingerprint {
    public static let prefix = "SHA384:"

    /// Whether `text` is a key fingerprint as the core reads one
    /// (`flexaccess-keys`' `Fingerprint`, after the trim `parse_fingerprint`
    /// does): `SHA384:` and the 48-byte hash in unpadded base64url, which is
    /// exactly 64 characters of that alphabet with no bits left over. That is
    /// the only spelling of a fingerprint, so the check is exact rather than a
    /// loose pre-filter.
    public static func isValid(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix(prefix) else { return false }
        let encoded = trimmed.utf8.dropFirst(prefix.utf8.count)
        return encoded.count == 64 && encoded.allSatisfy { byte in
            (byte >= 0x30 && byte <= 0x39) // 0-9
                || (byte >= 0x41 && byte <= 0x5A) // A-Z
                || (byte >= 0x61 && byte <= 0x7A) // a-z
                || byte == 0x2D || byte == 0x5F // - _
        }
    }
}
