import Foundation
import Testing
import UIKit
import AnycastKit
@testable import Anycast

nonisolated final class FeedPoolWire: URLProtocol, @unchecked Sendable {
    nonisolated struct Recorded: Sendable {
        let method: String
        let url: URL
        let headers: [String: String]
        let body: Data
        let timeout: TimeInterval

        var token: String? {
            guard let value = headers["Authorization"], value.hasPrefix("Bearer ") else { return nil }
            return String(value.dropFirst("Bearer ".count))
        }
        var path: String { url.path }
        var queryItems: [URLQueryItem] {
            URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        }
    }

    nonisolated struct Outcome: @unchecked Sendable {
        var status: Int
        var body: Data
        var headers: [String: String]
        var failure: URLError.Code?
        var gate: DispatchSemaphore?
        var delay: TimeInterval?

        static func response(
            status: Int = 200,
            body: Data = Data("{}".utf8),
            headers: [String: String] = ["Content-Type": "application/json"]
        ) -> Outcome {
            Outcome(status: status, body: body, headers: headers, failure: nil, gate: nil, delay: nil)
        }
        static func text(_ status: Int = 200, _ text: String) -> Outcome {
            .response(status: status, body: Data(text.utf8))
        }
        static func failure(_ code: URLError.Code) -> Outcome {
            Outcome(status: 0, body: Data(), headers: [:], failure: code, gate: nil, delay: nil)
        }
        func gated(_ gate: DispatchSemaphore) -> Outcome {
            var copy = self; copy.gate = gate; return copy
        }
        func delayed(_ delay: TimeInterval) -> Outcome {
            var copy = self; copy.delay = delay; return copy
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var handler: (@Sendable (Recorded) -> Outcome)?
    nonisolated(unsafe) private static var recorded: [Recorded] = []
    nonisolated(unsafe) private static var active = 0
    nonisolated(unsafe) private static var maxActive = 0

    nonisolated static func reset(_ handler: @escaping @Sendable (Recorded) -> Outcome) {
        lock.lock()
        self.handler = handler
        recorded = []
        active = 0
        maxActive = 0
        lock.unlock()
    }
    nonisolated static func resetHandler(_ handler: @escaping @Sendable (Recorded) -> Outcome) {
        lock.lock(); self.handler = handler; lock.unlock()
    }
    nonisolated static func records() -> [Recorded] {
        lock.lock(); defer { lock.unlock() }; return recorded
    }
    nonisolated static func peakActive() -> Int {
        lock.lock(); defer { lock.unlock() }; return maxActive
    }
    nonisolated static func apiRecords() -> [Recorded] {
        records().filter { $0.path.hasPrefix("/api/v2/feeds/") }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var headers: [String: String] = [:]
        for (key, value) in request.allHTTPHeaderFields ?? [:] { headers[key] = value }
        let body: Data
        if let data = request.httpBody {
            body = data
        } else if let stream = request.httpBodyStream {
            stream.open(); defer { stream.close() }
            var data = Data()
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)
            defer { buffer.deallocate() }
            while stream.hasBytesAvailable {
                let read = stream.read(buffer, maxLength: 4096)
                if read <= 0 { break }
                data.append(buffer, count: read)
            }
            body = data
        } else {
            body = Data()
        }
        let record = Recorded(
            method: request.httpMethod ?? "GET",
            url: request.url!,
            headers: headers,
            body: body,
            timeout: request.timeoutInterval
        )
        Self.lock.lock()
        Self.recorded.append(record)
        Self.active += 1
        Self.maxActive = max(Self.maxActive, Self.active)
        let handler = Self.handler
        Self.lock.unlock()
        let outcome = handler?(record) ?? .text(500, "no handler")
        let client = self.client
        let url = request.url!
        DispatchQueue.global().async {
            outcome.gate?.wait()
            if let delay = outcome.delay {
                Thread.sleep(forTimeInterval: delay)
            }
            defer {
                Self.lock.lock()
                Self.active -= 1
                Self.lock.unlock()
            }
            if let failure = outcome.failure {
                client?.urlProtocol(self, didFailWithError: URLError(failure))
                return
            }
            let response = HTTPURLResponse(
                url: url, statusCode: outcome.status, httpVersion: "HTTP/1.1",
                headerFields: outcome.headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !outcome.body.isEmpty { client?.urlProtocol(self, didLoad: outcome.body) }
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}
}

nonisolated enum FeedPoolTestSupport {
    static let feedID = "feed-1"
    static let rssURL = "https://feeds.example.test/show.xml"

    static func channel(
        title: String = "  Parity Show  ",
        description: String = "<p>Channel <b>notes</b> &amp; info</p>",
        imageUrl: String = "https://cdn.example.test/show.jpg",
        author: String = "  Parity Author  "
    ) -> [String: Any] {
        [
            "title": title,
            "description": description,
            "image_url": imageUrl,
            "link": "https://example.test/show",
            "categories": ["Tech", "Science"],
            "author": author,
            "email": "show@example.test",
        ]
    }

    static func episode(
        guid: String? = "guid-1",
        enclosureUrl: String = "https://cdn.example.test/ep1.mp3",
        title: String = "Latest Episode",
        description: String = "Latest & top notes",
        durationMs: Int64? = 3_723_000,
        pubDateMs: Int64? = 1_765_022_400_000,
        imageUrl: String? = "https://cdn.example.test/show.jpg"
    ) -> [String: Any] {
        [
            "guid": guid.map { $0 as Any } ?? NSNull(),
            "enclosure_url": enclosureUrl,
            "title": title,
            "description": description,
            "duration_ms": durationMs.map { $0 as Any } ?? NSNull(),
            "pub_date_ms": pubDateMs.map { $0 as Any } ?? NSNull(),
            "image_url": imageUrl.map { $0 as Any } ?? NSNull(),
        ]
    }

    static func previewOK(
        url: String,
        feedId: String = feedID,
        channel: [String: Any] = channel(),
        newest: [String: Any]? = episode(),
        historyComplete: Bool = true,
        syncCursor: String = "cursor-preview"
    ) -> [String: Any] {
        [
            "url": url,
            "status": "ok",
            "feed_id": feedId,
            "identity_mode": "guid",
            "channel": channel,
            "newest_episode": newest.map { $0 as Any } ?? NSNull(),
            "history_complete": historyComplete,
            "sync_cursor": syncCursor,
        ]
    }

    static func episodes(titles: [(String, String)]) -> [[String: Any]] {
        titles.map { title, enclosure in
            episode(guid: "\(enclosure)-guid", enclosureUrl: enclosure, title: title)
        }
    }

    static func previewAnswer(url: String, status: String) -> [String: Any] {
        ["url": url, "status": status]
    }

    static func previewResponse(_ answers: [[String: Any]]) -> Data {
        try! JSONSerialization.data(withJSONObject: ["status": "ok", "feeds": answers])
    }

    static func episodesResponse(
        _ episodes: [[String: Any]],
        nextCursor: String? = nil,
        historyComplete: Bool = true
    ) -> Data {
        try! JSONSerialization.data(withJSONObject: [
            "status": "ok",
            "episodes": episodes,
            "next_cursor": nextCursor.map { $0 as Any } ?? NSNull(),
            "history_complete": historyComplete,
        ])
    }

    static func rssXML(title: String, episodes: [(String, String)]) -> Data {
        let items = episodes.map { (epTitle, enc) in
            """
            <item>
              <title>\(epTitle)</title>
              <description>Episode body</description>
              <guid>\(enc)-guid</guid>
              <pubDate>Tue, 14 Nov 2023 22:13:20 GMT</pubDate>
              <enclosure url="\(enc)" length="1" type="audio/mpeg"/>
            </item>
            """
        }.joined()
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
        <channel>
          <title>\(title)</title>
          <description>Feed description</description>
          <image><url>https://cdn.example.test/fallback.jpg</url></image>
          \(items)
        </channel>
        </rss>
        """
        return Data(xml.utf8)
    }

    static func makeDatabase() async throws -> (AppDatabase, URL) {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("feed-pool-\(UUID().uuidString).sqlite")
        let database = try await AppDatabase.openAt(url, localeIdentifier: "en_US")
        return (database, url)
    }

    static func makeFlags(enabled: Bool = true) -> (FeatureFlags, UserDefaults, String) {
        let suite = "feed-pool-flags-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let flags = FeatureFlags(defaults: defaults)
        flags.replace(["feed_pool_preview": enabled]) // replaced by caller if needed
        // FeatureFlags.replace takes a dictionary; reset properly below.
        defaults.set(["feed_pool_preview": enabled], forKey: FeatureFlags.storageKey)
        return (flags, defaults, suite)
    }

    @MainActor
    static func makeAPI(auth: AuthController) -> APIClient {
        _ = auth
        return APIClient(
            client: HTTPClient(protocolClasses: [FeedPoolWire.self]),
            tokenProvider: { "test-token" },
            pinnedTokenProvider: { _, _, _ in "test-token" },
            pinnedGenerationProvider: { 0 }
        )
    }
}


@MainActor
struct FeedPoolContextBox {
    let context: UIContext
    let directory: URL
    let defaults: UserDefaults
    let suite: String
    let auth: AuthController
    let flags: FeatureFlags

    func close() {
        defaults.removePersistentDomain(forName: suite)
        try? context.database.queue.close()
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor
extension FeedPoolTestSupport {
    static func makeContext(
        enabled: Bool = true, signedIn: Bool = true, apiOverride: APIClient? = nil
    ) async throws -> FeedPoolContextBox {
        let (database, dbURL) = try await makeDatabase()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("feed-pool-context-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let paths = ApplicationPaths(
            documents: directory, applicationSupport: directory,
            temporary: directory, caches: directory
        )
        let settings = AppSettings.defaults(localeIdentifier: "en_US")
        let auth = AuthController()
        if signedIn { auth.setCurrentUID("uid-a") }
        let (flags, defaults, suite) = makeFlags(enabled: enabled)
        let api = apiOverride ?? makeAPI(auth: auth)
        let rss = RSSFetcher(
            client: HTTPClient(protocolClasses: [FeedPoolWire.self]),
            userAgent: "test"
        )
        let cache = EpisodeCacheStore(
            meta: CacheMetaDatabase(queue: nil), directory: directory, maxObjects: { 10 }
        )
        let playback = PlaybackService(
            engine: AVPlayerEngine(),
            cache: cache,
            store: DatabasePlaybackStore(database: database),
            settings: settings,
            session: AudioSessionController(),
            nowPlaying: NowPlayingController(artworkProvider: NowPlayingArtworkProvider(
                coverMeta: CacheMetaDatabase(queue: nil),
                coverDirectory: directory,
                fetchImage: { _ in nil }
            ))
        )
        let subtitles = SubtitlePollController(api: api, subtitles: database.subtitleRepository())
        let feedSync = FeedSyncClient(
            database: database, api: api, auth: auth, fetcher: rss, featureFlags: flags
        )
        let context = UIContext(
            database: database,
            api: api,
            paths: paths,
            playback: playback,
            cacheStore: cache,
            sleepTimer: SleepTimerController(),
            subtitles: subtitles,
            translations: TranslationPollController(
                api: api,
                translations: database.translationRepository(),
                subtitles: database.subtitleRepository(),
                targetLanguage: { "en" },
                subtitleStatuses: { [:] }
            ),
            settingsBox: SettingsBox(settings),
            auth: auth,
            purchases: RevenueCatController(),
            feedSync: feedSync
        )
        _ = dbURL
        return FeedPoolContextBox(
            context: context, directory: directory,
            defaults: defaults, suite: suite, auth: auth, flags: flags
        )
    }
}

nonisolated final class FeedPoolLocked<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func set(_ newValue: T) { lock.withLock { value = newValue } }
    func update(_ transform: (T) -> T) { lock.withLock { value = transform(value) } }
}

