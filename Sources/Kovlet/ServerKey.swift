import Foundation

/// Which server a saved sign-in belongs to. A port of `server_key` in the Rust
/// core (`crates/kovlet/src/client.rs`); keep the two in step.
///
/// Saved sign-ins (client ID, session, device key) are kept per server, so a
/// local kovletd and kovlet.com never share them. The default API URL keeps
/// its old, unsuffixed names, so nobody already signed in is signed out.
enum ServerKey {
    /// The core's `DEFAULT_API_URL`.
    static let defaultAPIURL = "https://api.kovlet.com"

    /// The server's `host:port` when `baseURL` is not the default API URL, else
    /// `nil` (also for no `baseURL`, which means the default).
    static func of(_ baseURL: String?) -> String? {
        guard let baseURL else { return nil }
        let key = hostPort(baseURL)
        return key == hostPort(defaultAPIURL) ? nil : key
    }

    /// `""` for the default API URL, else `"@<host:port>"`: the suffix for
    /// every default Keychain service derived from the base URL.
    static func suffix(_ baseURL: String?) -> String {
        of(baseURL).map { "@" + $0 } ?? ""
    }

    /// `host:port` of a URL, lowercased, with the scheme's default port filled in.
    static func hostPort(_ url: String) -> String {
        let url = Substring(url.trimmingCharacters(in: .whitespacesAndNewlines))
        let scheme: String
        let rest: Substring
        if let sep = url.range(of: "://") {
            scheme = asciiLowercased(url[..<sep.lowerBound])
            rest = url[sep.upperBound...]
        } else {
            scheme = ""
            rest = url
        }
        var authority = rest.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        if let at = authority.lastIndex(of: "@") {
            authority = authority[authority.index(after: at)...]
        }
        let host = asciiLowercased(authority)
        // A port follows the last ':' outside an IPv6 literal's brackets.
        if let colon = host.lastIndex(of: ":"), !host[colon...].contains("]") {
            return host
        }
        switch scheme {
        case "http", "ws": return host + ":80"
        case "https", "wss": return host + ":443"
        default: return host
        }
    }

    /// Like Rust's `to_ascii_lowercase`: only A–Z change.
    private static func asciiLowercased(_ s: Substring) -> String {
        String(String.UnicodeScalarView(s.unicodeScalars.map { ("A"..."Z").contains($0) ? Unicode.Scalar($0.value + 32)! : $0 }))
    }
}
