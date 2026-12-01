import CryptoKit
public import Foundation

/// The client's link (design/core/lockbox.md, "Link and token"): `<origin>/lockbox#<token>.<base64url key>`.
/// Nothing after `#` reaches the server, so the page seals to the key the creator put in the link.
public enum LockboxLink {
    public static let path = "/lockbox"

    public enum Invalid: Error, Sendable, Equatable {
        /// Not an https origin (http only for loopback), or it carries a path, query, fragment or credentials.
        case origin
        /// Not `vhl_<uuid>_<52 lowercase Crockford base32>`.
        case token
        /// Not a 65-byte uncompressed P-256 point.
        case publicKey
    }

    /// The link the client opens.
    public static func url(origin: URL, token: String, publicKey: Data) throws(Invalid) -> URL {
        let base = try normalizedOrigin(origin)
        guard let url = URL(string: base + path + "#" + (try fragment(token: token, publicKey: publicKey)))
        else { throw .origin }
        return url
    }

    /// The fragment without `#`: `<token>.<base64url of the 65-byte key>`.
    public static func fragment(token: String, publicKey: Data) throws(Invalid) -> String {
        guard isToken(token) else { throw .token }
        guard LBX1.isPublicKey(publicKey) else { throw .publicKey }
        return token + "." + base64URL(publicKey)
    }

    /// SHA-256 of the 65-byte public key: the server's `opener.key_sha256` (send ``keySHA256Hex(_:)``).
    public static func keySHA256(_ publicKey: Data) -> Data { Data(SHA256.hash(data: publicKey)) }

    public static func keySHA256Hex(_ publicKey: Data) -> String {
        keySHA256(publicKey).map { String(format: "%02x", $0) }.joined()
    }

    /// base64url without padding.
    public static func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// `vhl_<hyphenated uuid>_<52 lowercase Crockford base32>`.
    public static func isToken(_ token: String) -> Bool {
        let b = Array(token.utf8)
        guard b.count == 4 + 36 + 1 + 52, b[0..<4].elementsEqual("vhl_".utf8), b[40] == UInt8(ascii: "_") else { return false }
        for (offset, c) in b[4..<40].enumerated() {
            if [8, 13, 18, 23].contains(offset) {
                guard c == UInt8(ascii: "-") else { return false }
            } else {
                guard isHex(c) else { return false }
            }
        }
        return b[41...].allSatisfy { crockford.contains($0) }
    }

    private static let crockford = Set("0123456789abcdefghjkmnpqrstvwxyz".utf8)

    private static func isHex(_ c: UInt8) -> Bool {
        (c >= 0x30 && c <= 0x39) || (c >= 0x61 && c <= 0x66) || (c >= 0x41 && c <= 0x46)
    }

    /// `scheme://host[:port]` with no trailing slash.
    private static func normalizedOrigin(_ origin: URL) throws(Invalid) -> String {
        guard let c = URLComponents(url: origin, resolvingAgainstBaseURL: false),
              let scheme = c.scheme?.lowercased(), let host = c.host, !host.isEmpty,
              c.user == nil, c.password == nil, c.query == nil, c.fragment == nil,
              c.path.isEmpty || c.path == "/"
        else { throw .origin }
        let loopback = ["localhost", "127.0.0.1", "::1", "[::1]"].contains(host.lowercased())
            || host.lowercased().hasSuffix(".localhost")
        guard scheme == "https" || (scheme == "http" && loopback) else { throw .origin }
        var text = origin.absoluteString
        while text.hasSuffix("/") { text.removeLast() }
        return text
    }
}
