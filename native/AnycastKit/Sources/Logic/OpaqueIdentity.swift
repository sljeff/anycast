import CryptoKit
import Foundation

/// Stable non-reversible identity used where UI automation and isolated
/// request traces need to correlate a URL without exposing the raw URL.
public enum OpaqueIdentity {
    /// Lowercase SHA-256 prefix of the UTF-8 input (default 8 hex chars).
    public static func digest(_ raw: String, length: Int = 8) -> String {
        precondition(length > 0 && length <= 64)
        let hash = SHA256.hash(data: Data(raw.utf8))
        let hex = hash.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(length))
    }

    /// Exact hosts whose static API routes may be named in isolated traces.
    private static let staticHosts: Set<String> = [
        "api.anycast.website",
        "anycast.website",
    ]

    /// Exact static API routes (no path parameters). Dynamic routes and any
    /// other host/path are reduced to the digest only.
    private static let staticRoutes: Set<String> = [
        "/api/categories",
        "/api/top-channels",
        "/api/search/channels",
        "/api/search/episodes",
        "/api/user",
        "/api/subtitles",
        "/api/subtitles/translate",
        "/api/subtitles/chat",
        "/api/v2/shares",
        "/api/v2/moments/sync",
        "/api/v2/me",
        "/api/v2/transcripts",
        "/api/v2/translations",
        "/api/v2/summaries",
        "/api/v2/subtitles/chat",
        "/api/v2/listening/sync",
        "/api/v2/listening/data",
        "/api/v2/feeds/preview",
        "/api/v2/feeds/sync",
        "/api/v2/discovery/categories",
        "/api/v2/discovery/charts",
        "/api/v2/discovery/search/podcasts",
        "/api/v2/discovery/search/episodes",
        "/api/v2/discovery/podcasts/alternatives",
        "/api/v2/discovery/resolve",
    ]

    /// Redacted route for isolated traces: only an exact known host with an
    /// exact static route keeps host+path (plus a digest of the full URL).
    /// Dynamic paths, unknown hosts and lookalike domains keep the digest
    /// only, never host, path or query.
    public static func redactedRoute(_ url: URL) -> String {
        let digest = digest(url.absoluteString, length: 12)
        guard let host = url.host?.lowercased(),
              staticHosts.contains(host),
              staticRoutes.contains(url.path)
        else {
            return "redacted [\(digest)]"
        }
        return "\(host)\(url.path) [\(digest)]"
    }
}
