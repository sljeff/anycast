import Foundation
import GoogleSignIn
import AnycastKit

/// URL scheme and Universal Link dispatch for both arrival paths (cold start
/// via connectionOptions, warm via openURLContexts / continue userActivity —
/// SceneDelegate drains all of them).
///
/// The classification and validation are pure and unit-tested; the side
/// effects (GIDSignIn handoff, share-handoff presentation, Channel/Player
/// deep links) live in `RootViewController`.
nonisolated struct URLRouter: Sendable {

    /// Largest shared player start offset accepted by the app, in seconds.
    static let maxStartSeconds = 86_400
    static let shareHost = "anycast.website"
    static let shortLinkHost = "anycast-share.com"
    static let shortLinkScheme = "anycast"

    enum Destination: Equatable, Sendable {
        /// `ShareMedia-<bundleid>` — media shared from the Share Extension.
        case shareHandoff
        /// Google sign-in return URL (reverse client ID scheme).
        case googleSignIn
        /// Channel share link (`anycast://channel` or `https://anycast.website/channel`).
        case channel(rssFeedURL: String)
        /// Episode/player share link with optional validated start seconds.
        case player(rssFeedURL: String, enclosureURL: String, startSeconds: Int?)
        /// Short share link (`https://anycast-share.com/<key>`) awaiting its
        /// single-hop redirect resolution.
        case shortLink(key: String)
        case unhandled
    }

    let bundleIdentifier: String

    init(bundleIdentifier: String = Bundle.main.bundleIdentifier ?? "") {
        self.bundleIdentifier = bundleIdentifier
    }

    func classify(_ url: URL) -> Destination {
        guard let scheme = url.scheme?.lowercased() else { return .unhandled }
        if scheme == "sharemedia-\(bundleIdentifier.lowercased())" {
            return .shareHandoff
        }
        if scheme.hasPrefix("com.googleusercontent.apps") {
            return .googleSignIn
        }
        if scheme == Self.shortLinkScheme {
            return Self.classifyCustomScheme(url)
        }
        if scheme == "https" {
            return Self.classifyHTTPS(url)
        }
        return .unhandled
    }

    /// Google sign-in callback (docs/migration/02 §2). Returns whether the
    /// URL was consumed by GIDSignIn.
    nonisolated static func handleGoogleSignIn(url: URL) -> Bool {
        GIDSignIn.sharedInstance.handle(url)
    }

    // MARK: - Classification helpers

    private static func classifyCustomScheme(_ url: URL) -> Destination {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              components.user == nil,
              components.password == nil,
              components.port == nil,
              let host = normalizedHost(components.host)
        else { return .unhandled }
        switch host {
        case "channel":
            return channelDestination(components)
        case "player":
            return playerDestination(components)
        default:
            return .unhandled
        }
    }

    private static func classifyHTTPS(_ url: URL) -> Destination {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              Self.isAllowedHTTPSPort(components.port),
              let host = normalizedHost(components.host)
        else { return .unhandled }
        if host == shareHost {
            switch normalizedPath(components) {
            case "/channel":
                return channelDestination(components)
            case "/player":
                return playerDestination(components)
            default:
                return .unhandled
            }
        }
        if host == shortLinkHost {
            return shortLinkDestination(components)
        }
        return .unhandled
    }

    private static func channelDestination(_ components: URLComponents) -> Destination {
        guard let rssFeedURL = validatedPublicFeedURL(queryValue("rssfeedurl", in: components)) else {
            return .unhandled
        }
        return .channel(rssFeedURL: rssFeedURL)
    }

    private static func playerDestination(_ components: URLComponents) -> Destination {
        guard let rssFeedURL = validatedPublicFeedURL(queryValue("rssfeedurl", in: components)),
              let enclosureURL = validatedPublicFeedURL(queryValue("enclosureurl", in: components))
        else { return .unhandled }
        return .player(
            rssFeedURL: rssFeedURL,
            enclosureURL: enclosureURL,
            startSeconds: parseStartSeconds(queryValue("t", in: components))
        )
    }

    private static func shortLinkDestination(_ components: URLComponents) -> Destination {
        let encodedPath = components.percentEncodedPath
        guard encodedPath.hasPrefix("/") else { return .unhandled }
        let key = String(encodedPath.dropFirst())
        guard !key.isEmpty,
              key.range(of: #"^[A-Za-z0-9_-]{1,128}$"#, options: .regularExpression) != nil
        else { return .unhandled }
        return .shortLink(key: key)
    }

    /// True when `url` is an Anycast website channel/player share page (even
    /// if its feed parameter is invalid). Search uses this to pull out the
    /// embedded public feed URL instead of treating the page as an RSS feed.
    static func isWebsiteSharePage(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: true),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              Self.isAllowedHTTPSPort(components.port),
              let host = normalizedHost(components.host),
              host == shareHost
        else { return false }
        let path = normalizedPath(components)
        return path == "/channel" || path == "/player"
    }

    /// The validated public RSS address embedded in an Anycast website share
    /// link (`/channel` or `/player`), or nil when the link is not a valid
    /// public share destination. Search only needs the feed URL, so a player
    /// link whose enclosure parameter is missing or invalid still previews
    /// its podcast.
    static func sharedFeedURL(from url: URL) -> String? {
        guard isWebsiteSharePage(url),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: true)
        else { return nil }
        return validatedPublicFeedURL(queryValue("rssfeedurl", in: components))
    }

    /// Redirect targets from Anycast short links must resolve strictly to an
    /// https Anycast website channel/player page on the default port; custom
    /// schemes, other hosts, and non-standard ports are always rejected.
    func validatedShareRedirect(_ target: URL) -> Destination? {
        guard let components = URLComponents(url: target, resolvingAgainstBaseURL: true),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              Self.isAllowedHTTPSPort(components.port),
              components.host?.lowercased() == Self.shareHost
        else { return nil }
        let destination: Destination
        switch components.percentEncodedPath {
        case "/channel":
            destination = Self.channelDestination(components)
        case "/player":
            destination = Self.playerDestination(components)
        default:
            return nil
        }
        switch destination {
        case .channel, .player:
            return destination
        default:
            return nil
        }
    }

    /// Resolve a short link's single redirect hop without following redirects.
    /// Only the first Location target is returned; callers must validate it
    /// with `validatedShareRedirect(_:)` before routing.
    nonisolated static func resolveShortLink(_ url: URL) async -> URL? {
        guard case .shortLink = URLRouter().classify(url) else { return nil }
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        configuration.httpShouldSetCookies = false
        configuration.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let capture = RedirectCapture()
        var request = URLRequest(
            url: url,
            cachePolicy: .reloadIgnoringLocalAndRemoteCacheData,
            timeoutInterval: 5
        )
        request.httpMethod = "GET"
        do {
            let (_, response) = try await session.data(for: request, delegate: capture)
            guard let http = response as? HTTPURLResponse,
                  (300..<400).contains(http.statusCode)
            else { return nil }
            return capture.redirectTarget
        } catch {
            return nil
        }
    }

    private static func validatedPublicFeedURL(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              SharePrivacyFilter.isPublicShareableURL(trimmed),
              !FeedSyncURLBoundary.requiresDirectFetch(trimmed)
        else { return nil }
        return trimmed
    }

    static func parseStartSeconds(_ raw: String?) -> Int? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let value = Int(trimmed), value >= 0 else { return nil }
        return min(value, maxStartSeconds)
    }

    /// Form-decode one query component (`+` → space, `%2B` → literal `+`)
    /// so ShareURL's Dart-style query encoding round-trips accurately.
    private static func queryValue(_ name: String, in components: URLComponents) -> String? {
        guard let encodedQuery = components.percentEncodedQuery, !encodedQuery.isEmpty else {
            return nil
        }
        for pair in encodedQuery.split(separator: "&", omittingEmptySubsequences: false) {
            let parts = pair.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let rawName = String(parts.first ?? "")
            guard let decodedName = formDecode(rawName),
                  decodedName.caseInsensitiveCompare(name) == .orderedSame
            else { continue }
            guard parts.count > 1 else { return nil }
            return formDecode(String(parts[1]))
        }
        return nil
    }

    private static func formDecode(_ raw: String) -> String? {
        raw.replacingOccurrences(of: "+", with: " ").removingPercentEncoding
    }

    private static func isAllowedHTTPSPort(_ port: Int?) -> Bool {
        port == nil || port == 443
    }

    private static func normalizedHost(_ raw: String?) -> String? {
        guard var host = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !host.isEmpty
        else { return nil }
        while host.hasSuffix(".") { host.removeLast() }
        return host.isEmpty ? nil : host
    }

    private static func normalizedPath(_ components: URLComponents) -> String {
        let path = components.path
        return path.isEmpty ? "/" : path
    }
}

/// Captures the first redirect target and stops URLSession from following it.
private nonisolated final class RedirectCapture: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var target: URL?

    var redirectTarget: URL? {
        lock.lock()
        defer { lock.unlock() }
        return target
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        lock.lock()
        if target == nil { target = request.url }
        lock.unlock()
        completionHandler(nil)
    }
}
