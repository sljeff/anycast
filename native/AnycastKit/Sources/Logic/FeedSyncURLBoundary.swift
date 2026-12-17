import Foundation
import Darwin

/// Isolated boundary classifier for the handful of subscription URLs that are
/// obviously unsuitable for the shared feed pool: non-http(s) schemes,
/// credentials in the URL, localhost, single-label/local hosts, and local,
/// link-local, private or CGNAT IP literals (including compressed IPv6 and
/// IPv4-mapped IPv6 forms, classified from parsed address bytes).
public enum FeedSyncURLBoundary {

    public static func requiresDirectFetch(_ rawURL: String) -> Bool {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let rawHost = components.host,
              !rawHost.isEmpty
        else { return true }

        if components.user != nil
            || components.password != nil
            || components.percentEncodedUser != nil
            || components.percentEncodedPassword != nil {
            return true
        }

        var host = rawHost.lowercased()
        while host.hasSuffix(".") {
            host.removeLast()
        }
        guard !host.isEmpty else { return true }

        if host == "localhost"
            || host.hasSuffix(".localhost")
            || host == "local"
            || host.hasSuffix(".local") {
            return true
        }

        var bareHost = host
        if bareHost.hasPrefix("[") && bareHost.hasSuffix("]") {
            bareHost = String(bareHost.dropFirst().dropLast())
        }
        if let zone = bareHost.firstIndex(of: "%") {
            bareHost = String(bareHost[..<zone])
        }
        if let octets = ipv4Bytes(bareHost), isLocalOrPrivateIPv4(octets) {
            return true
        }
        if let bytes = ipv6Bytes(bareHost), isLocalOrPrivateIPv6(bytes) {
            return true
        }
        if !bareHost.contains(".") && !bareHost.contains(":") {
            return true
        }
        return false
    }

    private static func ipv4Bytes(_ host: String) -> [UInt8]? {
        var address = in_addr()
        let parsed = host.withCString { inet_pton(AF_INET, $0, &address) }
        guard parsed == 1 else { return nil }
        return withUnsafeBytes(of: &address) { Array($0) }
    }

    private static func ipv6Bytes(_ host: String) -> [UInt8]? {
        var address = in6_addr()
        let parsed = host.withCString { inet_pton(AF_INET6, $0, &address) }
        guard parsed == 1 else { return nil }
        return withUnsafeBytes(of: &address) { Array($0) }
    }

    private static func isLocalOrPrivateIPv4(_ octets: [UInt8]) -> Bool {
        guard octets.count == 4 else { return false }
        switch (octets[0], octets[1]) {
        case (0, _), (10, _), (127, _):
            return true
        case (169, 254):
            return true
        case (172, 16...31):
            return true
        case (192, 168):
            return true
        case (100, 64...127):
            return true
        case (255, 255):
            return octets[2] == 255 && octets[3] == 255
        default:
            return false
        }
    }

    private static func isLocalOrPrivateIPv6(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 16 else { return false }
        let allZero = bytes.allSatisfy { $0 == 0 }
        if allZero { return true } // ::
        let loopback = bytes[0..<15].allSatisfy { $0 == 0 } && bytes[15] == 1
        if loopback { return true } // ::1
        // fc00::/7 unique local
        if (bytes[0] & 0xfe) == 0xfc { return true }
        // fe80::/10 link-local
        if bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80 { return true }
        // ::ffff:0:0/96 IPv4-mapped IPv6
        let mappedPrefix = bytes[0..<10].allSatisfy { $0 == 0 }
            && bytes[10] == 0xff && bytes[11] == 0xff
        if mappedPrefix {
            return isLocalOrPrivateIPv4(Array(bytes[12..<16]))
        }
        return false
    }
}
