import Darwin
import Foundation

/// Decides whether an episode's feed and media URLs may be published to the
/// public short-link endpoint. Private, credentialed, local, or tokenized
/// feeds must never be minted into a public redirect; callers fall back to
/// the generic `https://anycast.website` destination and QR payload instead.
public enum SharePrivacyFilter {

    /// The generic destination used whenever a public short link is not
    /// available (offline, failed resolution, or privacy-filtered feeds).
    public static let fallbackURL = URL(string: "https://anycast.website")!

    /// Hosts approved for a public share destination. A server-supplied short
    /// link outside these domains (or a raw feed URL echoed by mistake) is
    /// never used in the card footer or QR code.
    private static let approvedShareHosts: Set<String> = [
        "anycast-share.com",
        "anycast.website",
    ]

    /// True only when `url` is an absolute http(s) URL on an approved Anycast
    /// public share host without embedded credentials.
    public static func isApprovedPublicShareDestination(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.user == nil,
              url.password == nil,
              var host = url.host?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !host.isEmpty
        else { return false }
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty else { return false }
        if approvedShareHosts.contains(host) { return true }
        return approvedShareHosts.contains { host.hasSuffix("." + $0) }
    }

    /// String overload used by transport decoding and model validation.
    public static func isApprovedPublicShareDestination(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let url = URL(string: trimmed) else { return false }
        return isApprovedPublicShareDestination(url)
    }

    /// True only when both the feed URL and the enclosure URL are safe to
    /// submit to `POST /api/v2/shares`.
    public static func allowsPublicShare(rssFeedURL: String?, enclosureURL: String?) -> Bool {
        guard let rssFeedURL, let enclosureURL else { return false }
        return allowsPublicShare(rssFeedURL: rssFeedURL, enclosureURL: enclosureURL)
    }

    /// True only when both URLs pass `isPublicShareableURL(_:)`.
    public static func allowsPublicShare(rssFeedURL: String, enclosureURL: String) -> Bool {
        isPublicShareableURL(rssFeedURL) && isPublicShareableURL(enclosureURL)
    }

    /// Rejects missing/empty values, non-http(s) schemes, credentialed URLs,
    /// non-public hosts, and URLs carrying common private-feed token/auth
    /// query parameters. Benign query parameters remain allowed.
    public static func isPublicShareableURL(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty
        else { return false }

        // Credentials (user:password@host) must never be published.
        if components.user != nil || components.password != nil { return false }
        if let user = components.percentEncodedUser, !user.isEmpty { return false }
        if let password = components.percentEncodedPassword, !password.isEmpty { return false }
        if let url = URL(string: trimmed), url.user != nil || url.password != nil { return false }

        guard isPublicHost(host) else { return false }

        // Common private-feed token/auth query parameters, matched
        // case-insensitively on the parameter name.
        if let queryItems = components.queryItems {
            for item in queryItems where isPrivateTokenParameter(item.name) {
                return false
            }
        }
        return true
    }

    // MARK: - Host classification

    private static func isPublicHost(_ rawHost: String) -> Bool {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        while host.hasSuffix(".") {
            host.removeLast()
        }
        guard !host.isEmpty else { return false }

        if let octets = parseIPv4(host) {
            return isPublicIPv4(octets)
        }
        if host.contains(":") {
            guard let bytes = parseIPv6(host) else { return false }
            return isPublicIPv6(bytes)
        }
        // A dotted numeric host that failed IPv4 parsing is not a normal
        // public domain name.
        if host.allSatisfy({ $0.isNumber || $0 == "." }) { return false }

        if host == "localhost" || host.hasSuffix(".localhost") { return false }
        if host.hasSuffix(".local") || host.hasSuffix(".internal") { return false }
        // Single-label hostnames (intranet names) are never public.
        guard host.contains(".") else { return false }
        return true
    }

    private static func parseIPv4(_ host: String) -> [UInt8]? {
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [UInt8] = []
        octets.reserveCapacity(4)
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy(\.isNumber),
                  let value = Int(part), (0...255).contains(value)
            else { return nil }
            octets.append(UInt8(value))
        }
        return octets
    }

    private static func isPublicIPv4(_ octets: [UInt8]) -> Bool {
        guard octets.count == 4 else { return false }
        let a = octets[0], b = octets[1], c = octets[2]
        if a == 0 { return false }             // 0.0.0.0/8 unspecified
        if a == 10 { return false }            // 10.0.0.0/8 private
        if a == 127 { return false }           // loopback
        if a == 100 && (64...127).contains(b) { return false } // CGNAT 100.64/10
        if a == 169 && b == 254 { return false } // link-local
        if a == 172 && (16...31).contains(b) { return false } // 172.16/12
        if a == 192 && b == 0 && c == 0 { return false }      // 192.0.0/24
        if a == 192 && b == 0 && c == 2 { return false }      // TEST-NET-1
        if a == 192 && b == 168 { return false }              // 192.168/16
        if a == 198 && (b == 18 || b == 19) { return false }  // benchmark
        if a == 198 && b == 51 && c == 100 { return false }   // TEST-NET-2
        if a == 203 && b == 0 && c == 113 { return false }    // TEST-NET-3
        if a >= 224 { return false }           // multicast/reserved/broadcast
        return true
    }

    private static func parseIPv6(_ host: String) -> [UInt8]? {
        // Zone identifiers are local-only and never public.
        guard !host.contains("%") else { return nil }
        var address = in6_addr()
        let result = host.withCString { pointer in
            inet_pton(AF_INET6, pointer, &address)
        }
        guard result == 1 else { return nil }
        return withUnsafeBytes(of: &address) { Array($0) }
    }

    private static func isPublicIPv6(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return false }
        // :: unspecified
        if bytes.allSatisfy({ $0 == 0 }) { return false }
        // ::1 loopback
        if bytes[0..<15].allSatisfy({ $0 == 0 }) && bytes[15] == 1 { return false }
        // IPv4-mapped (::ffff:a.b.c.d) and IPv4-compatible (::a.b.c.d).
        // Both classify the embedded IPv4 address using the same non-public
        // range checks as the dotted-quad parser.
        if bytes[0..<10].allSatisfy({ $0 == 0 })
            && bytes[10] == 0xff && bytes[11] == 0xff {
            return isPublicIPv4(Array(bytes[12..<16]))
        }
        if bytes[0..<12].allSatisfy({ $0 == 0 }) {
            return isPublicIPv4(Array(bytes[12..<16]))
        }
        // Unique local fc00::/7
        if (bytes[0] & 0xfe) == 0xfc { return false }
        // Link-local fe80::/10
        if bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80 { return false }
        // Deprecated site-local fec0::/10
        if bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0xc0 { return false }
        // Multicast ff00::/8
        if bytes[0] == 0xff { return false }
        // Documentation 2001:db8::/32
        if bytes[0] == 0x20 && bytes[1] == 0x01 && bytes[2] == 0x0d && bytes[3] == 0xb8 {
            return false
        }
        return true
    }

    // MARK: - Private-feed query parameters

    private static let tokenParameterNames: Set<String> = [
        "token", "access_token", "auth", "auth_token", "authorization",
        "key", "api_key", "apikey", "access_key", "feed_key", "feedkey",
        "sig", "signature", "secret", "api_secret",
        "pass", "password", "passwd", "pwd",
        "credential", "credentials", "session", "session_id", "session_token",
        "jwt", "private", "member", "subscriber", "feed_token", "feedtoken",
    ]

    private static let tokenParameterSuffixes: [String] = [
        "_token", "_key", "_secret", "_password", "_passwd", "_pwd",
        "_sig", "_signature", "_credential", "_credentials", "_apikey",
    ]

    private static func isPrivateTokenParameter(_ rawName: String) -> Bool {
        let candidates = [
            caseFoldedDelimiterNormalizedName(rawName),
            canonicalParameterName(rawName),
        ]
        for normalized in candidates where !normalized.isEmpty {
            if tokenParameterNames.contains(normalized) { return true }
            if normalized.hasPrefix("auth_") { return true }
            if normalized.hasPrefix("private_") { return true }
            if normalized.hasPrefix("member_") || normalized.hasPrefix("subscriber_") { return true }
            if tokenParameterSuffixes.contains(where: { normalized.hasSuffix($0) }) { return true }
        }
        return false
    }

    /// Case-folds while treating separators as underscores, without splitting
    /// camel-case humps. This preserves the original behavior for arbitrary
    /// mixed casing such as `ToKeN`, `AuTh`, `SeCrEt`, or `ApI_kEy`, which the
    /// camel-case splitter alone would otherwise fragment into new words.
    private static func caseFoldedDelimiterNormalizedName(_ rawName: String) -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        var output = ""
        output.reserveCapacity(trimmed.count)
        for character in trimmed {
            if character.isLetter || character.isNumber {
                output.append(character.lowercased())
            } else if !output.isEmpty, !output.hasSuffix("_") {
                output.append("_")
            }
        }
        while output.hasPrefix("_") { output.removeFirst() }
        while output.hasSuffix("_") { output.removeLast() }
        return output
    }

    /// Canonicalizes query parameter names so `accessToken`, `Access-Token`,
    /// `access_token`, and `ACCESS_TOKEN` all match the same private-feed
    /// token rule while benign names keep their distinct normalized form.
    private static func canonicalParameterName(_ rawName: String) -> String {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let characters = Array(trimmed)
        var output = ""
        output.reserveCapacity(characters.count + 2)
        for index in characters.indices {
            let character = characters[index]
            if character.isLetter || character.isNumber {
                if character.isUppercase {
                    let previous = index > 0 ? characters[index - 1] : nil
                    let next = index + 1 < characters.count ? characters[index + 1] : nil
                    let previousIsLowerOrDigit = previous.map {
                        $0.isLowercase || $0.isNumber
                    } ?? false
                    let previousIsUpper = previous?.isUppercase ?? false
                    let nextIsLower = next?.isLowercase ?? false
                    if index > 0,
                       (previousIsLowerOrDigit || (previousIsUpper && nextIsLower)),
                       !output.hasSuffix("_") {
                        output.append("_")
                    }
                }
                output.append(character.lowercased())
            } else {
                if !output.isEmpty, !output.hasSuffix("_") {
                    output.append("_")
                }
            }
        }
        while output.hasPrefix("_") { output.removeFirst() }
        while output.hasSuffix("_") { output.removeLast() }
        return output
    }
}
