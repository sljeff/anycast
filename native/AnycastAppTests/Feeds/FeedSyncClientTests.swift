import Foundation
import Testing
import UIKit
@testable import AnycastKit

nonisolated struct TokenProviderError: Error, Sendable {}
@testable import Anycast

/// Wire fixtures for the approved `/api/v2/feeds/sync` contract.
nonisolated enum FeedSyncFixtures {
    static let rssXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
        <channel>
          <title>Feed Show</title>
          <description>Feed description</description>
          <link>https://feeds.example.test</link>
          <image><url>https://feeds.example.test/cover.jpg</url></image>
          <item>
            <title>New Episode</title>
            <description>Episode description</description>
            <guid>episode-guid-1</guid>
            <pubDate>Tue, 14 Nov 2023 22:13:20 GMT</pubDate>
            <enclosure url="https://feeds.example.test/ep1.mp3" length="1" type="audio/mpeg"/>
            <itunes:duration>10:00</itunes:duration>
          </item>
        </channel>
        </rss>
        """

    static var channel: [String: Any] {
        [
            "title": "Show",
            "description": "Desc",
            "image_url": "https://img.example/c.jpg",
            "link": "https://feeds.example.test",
            "categories": ["News"],
            "author": "A",
            "email": "E",
        ]
    }

    static func channelWithTitle(_ title: String) -> [String: Any] {
        var value = channel
        value["title"] = title
        return value
    }

    static func episode(
        guid: String,
        enclosureURL: String,
        title: String = "Ep",
        description: String = "D",
        durationMs: Int64 = 1_000,
        pubDateMs: Int64 = 1_700_000_000_000,
        firstSeenMs: Int64 = 1_700_000_000_000,
        imageUrl: String? = nil
    ) -> [String: Any] {
        [
            "id": 1,
            "guid": guid,
            "enclosure_url": enclosureURL,
            "title": title,
            "description": description,
            "duration_ms": durationMs,
            "pub_date_ms": pubDateMs,
            "first_seen_ms": firstSeenMs,
            "image_url": imageUrl ?? NSNull(),
        ]
    }

    static func unchanged(_ url: String) -> [String: Any] {
        ["url": url, "status": "unchanged"]
    }

    static func updated(
        _ url: String,
        feedId: String = "feed-1",
        identityMode: String = "guid",
        channel: [String: Any] = FeedSyncFixtures.channel,
        episodes: [[String: Any]] = [],
        cursor: String? = "cursor-new",
        hasMore: Bool = false
    ) -> [String: Any] {
        [
            "url": url,
            "status": "updated",
            "feed_id": feedId,
            "identity_mode": identityMode,
            "channel": channel,
            "episodes": episodes,
            "sync_cursor": cursor ?? NSNull(),
            "has_more": hasMore,
        ]
    }

    static func deferred(_ url: String, reason: String? = nil) -> [String: Any] {
        var dict: [String: Any] = ["url": url, "status": "deferred"]
        if let reason { dict["reason"] = reason }
        return dict
    }

    static func pending(_ url: String) -> [String: Any] {
        ["url": url, "status": "pending"]
    }

    static func directOnly(_ url: String, reason: String? = nil) -> [String: Any] {
        var dict: [String: Any] = ["url": url, "status": "direct_only"]
        if let reason { dict["reason"] = reason }
        return dict
    }

    static func invalid(_ url: String) -> [String: Any] {
        ["url": url, "status": "invalid"]
    }

    static func okData(
        hasMore: Bool = false,
        feeds: [[String: Any]]
    ) -> Data {
        try! JSONSerialization.data(withJSONObject: [
            "status": "ok",
            "has_more": hasMore,
            "feeds": feeds,
        ])
    }

    static func okResponse(
        hasMore: Bool = false,
        feeds: [[String: Any]]
    ) -> FeedSyncClientTests.WireProtocol.Outcome {
        .response(status: 200, body: okData(hasMore: hasMore, feeds: feeds))
    }

    static func rssOutcome() -> FeedSyncClientTests.WireProtocol.Outcome {
        .response(
            status: 200,
            body: Data(rssXML.utf8),
            headers: ["Content-Type": "application/xml"]
        )
    }

    static func requestFeedURLs(_ record: FeedSyncClientTests.WireProtocol.Recorded) -> [String] {
        guard let object = try? JSONSerialization.jsonObject(with: record.body) as? [String: Any],
              let feeds = object["feeds"] as? [[String: Any]]
        else { return [] }
        return feeds.compactMap { $0["url"] as? String }
    }

    static func requestFeed(_ record: FeedSyncClientTests.WireProtocol.Recorded, url: String) -> [String: Any]? {
        guard let object = try? JSONSerialization.jsonObject(with: record.body) as? [String: Any],
              let feeds = object["feeds"] as? [[String: Any]]
        else { return nil }
        return feeds.first { ($0["url"] as? String) == url }
    }
}

@Suite(.serialized)
@MainActor
struct FeedSyncClientTests {

    // MARK: - Scripted HTTP transport

    nonisolated final class WireProtocol: URLProtocol, @unchecked Sendable {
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
            var isFeedSyncAPI: Bool {
                url.host == "api.anycast.website" && url.path == "/api/v2/feeds/sync"
            }
        }

        nonisolated struct Outcome: @unchecked Sendable {
            var status: Int
            var body: Data
            var headers: [String: String]
            var failure: URLError.Code?
            var gate: DispatchSemaphore?

            static func response(
                status: Int = 200,
                body: Data = Data("{}".utf8),
                headers: [String: String] = ["Content-Type": "application/json"]
            ) -> Outcome {
                Outcome(status: status, body: body, headers: headers, failure: nil, gate: nil)
            }

            static func text(
                status: Int = 200,
                _ body: String,
                headers: [String: String] = ["Content-Type": "application/json"]
            ) -> Outcome {
                .response(status: status, body: Data(body.utf8), headers: headers)
            }

            static func failure(_ code: URLError.Code) -> Outcome {
                Outcome(status: 0, body: Data(), headers: [:], failure: code, gate: nil)
            }

            func gated(_ gate: DispatchSemaphore) -> Outcome {
                var copy = self
                copy.gate = gate
                return copy
            }
        }

        private static let lock = NSLock()
        nonisolated(unsafe) private static var handler: (@Sendable (Recorded) -> Outcome)?
        nonisolated(unsafe) private static var recorded: [Recorded] = []

        nonisolated static func reset(_ handler: @escaping @Sendable (Recorded) -> Outcome) {
            lock.lock()
            self.handler = handler
            recorded = []
            lock.unlock()
        }

        nonisolated static func resetHandler(_ handler: @escaping @Sendable (Recorded) -> Outcome) {
            lock.lock()
            self.handler = handler
            lock.unlock()
        }

        nonisolated static func records() -> [Recorded] {
            lock.lock()
            defer { lock.unlock() }
            return recorded
        }

        nonisolated static func apiRecords() -> [Recorded] {
            records().filter(\.isFeedSyncAPI)
        }

        nonisolated static func rssRecords() -> [Recorded] {
            records().filter { !$0.isFeedSyncAPI }
        }

        nonisolated static func body(of request: URLRequest) -> Data {
            if let data = request.httpBody { return data }
            guard let stream = request.httpBodyStream else { return Data() }
            stream.open()
            defer { stream.close() }
            var data = Data()
            let bufferSize = 4096
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
            defer { buffer.deallocate() }
            while stream.hasBytesAvailable {
                let read = stream.read(buffer, maxLength: bufferSize)
                if read <= 0 { break }
                data.append(buffer, count: read)
            }
            return data
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            var headers: [String: String] = [:]
            for (key, value) in request.allHTTPHeaderFields ?? [:] {
                headers[key] = value
            }
            let record = Recorded(
                method: request.httpMethod ?? "GET",
                url: request.url!,
                headers: headers,
                body: Self.body(of: request),
                timeout: request.timeoutInterval
            )
            Self.lock.lock()
            Self.recorded.append(record)
            let handler = Self.handler
            Self.lock.unlock()

            let outcome = handler?(record) ?? .text(status: 500, "no handler")
            let client = self.client
            let url = request.url!
            DispatchQueue.global().async {
                outcome.gate?.wait()
                if let failure = outcome.failure {
                    client?.urlProtocol(self, didFailWithError: URLError(failure))
                    return
                }
                let response = HTTPURLResponse(
                    url: url, statusCode: outcome.status, httpVersion: "HTTP/1.1",
                    headerFields: outcome.headers
                )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                if !outcome.body.isEmpty {
                    client?.urlProtocol(self, didLoad: outcome.body)
                }
                client?.urlProtocolDidFinishLoading(self)
            }
        }

        override func stopLoading() {}
    }

    // MARK: - Helpers

    nonisolated final class Locked<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ value: T) { self.value = value }
        func get() -> T {
            lock.lock(); defer { lock.unlock() }; return value
        }
        func set(_ newValue: T) {
            lock.lock(); value = newValue; lock.unlock()
        }
        func update(_ transform: (T) -> T) {
            lock.lock(); value = transform(value); lock.unlock()
        }
    }

    nonisolated final class TokenRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [Bool] = []

        func record(force: Bool) -> String {
            lock.lock()
            entries.append(force)
            lock.unlock()
            return force ? "token-refreshed" : "token-initial"
        }

        func calls() -> [Bool] {
            lock.lock()
            defer { lock.unlock() }
            return entries
        }
    }

    @MainActor
    final class ManualClock {
        var now: Date
        init(now: Date = Date(timeIntervalSince1970: 1_700_000_000)) { self.now = now }
        func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
    }

    private struct Context {
        let database: AppDatabase
        let directory: URL
        let auth: AuthController
        let clock: ManualClock
        let tokens: TokenRecorder
        let foreground: Locked<Bool>
        let client: FeedSyncClient
        let authRequired: Locked<Int>
    }

    private func makeContext(
        subscriptions: [SubscriptionRow],
        seedSyncStates: Bool = true,
        signedIn: Bool = true,
        foreground: Bool = true,
        maxPagesPerRound: Int = 96,
        maxRoundDuration: TimeInterval = 60,
        availabilityCooldownSeconds: TimeInterval = 300,
        handler: @escaping @Sendable (WireProtocol.Recorded) -> WireProtocol.Outcome,
        pinnedProvider: APIClient.PinnedTokenProvider? = nil,
        startDate: Date = Date(timeIntervalSince1970: 1_700_000_000)
    ) async throws -> Context {
        WireProtocol.reset(handler)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("anycast-feed-client-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try await AppDatabase.openAt(
            directory.appendingPathComponent("anycast.db"), localeIdentifier: "en_US"
        )
        try await database.subscriptionRepository().addMany(subscriptions)
        if seedSyncStates {
            for subscription in subscriptions {
                guard let url = subscription.rssFeedUrl else { continue }
                try await database.feedSyncStateRepository().upsert(FeedSyncStateRow(
                    rssFeedUrl: url, feedId: "feed-old", syncCursor: "cursor-old", syncedAt: 1
                ))
            }
        }
        let auth = AuthController()
        if signedIn { auth.setCurrentUID("uid-a") }
        let authRequired = Locked(0)
        auth.onAuthRequired = { authRequired.update { $0 + 1 } }

        let clock = ManualClock(now: startDate)
        let tokens = TokenRecorder()
        let foregroundState = Locked(foreground)
        let provider: APIClient.PinnedTokenProvider = pinnedProvider ?? { _, _, force in
            tokens.record(force: force)
        }
        let api = APIClient(
            client: HTTPClient(protocolClasses: [WireProtocol.self]),
            tokenProvider: { nil },
            pinnedTokenProvider: provider,
            pinnedGenerationProvider: { 0 }
        )
        let client = FeedSyncClient(
            database: database,
            api: api,
            auth: auth,
            fetcher: RSSFetcher(
                client: HTTPClient(protocolClasses: [WireProtocol.self]),
                userAgent: "test"
            ),
            appVersion: "2.0.0",
            now: { clock.now },
            foregroundProvider: { foregroundState.get() },
            maxPagesPerRound: maxPagesPerRound,
            maxRoundDuration: maxRoundDuration,
            availabilityCooldownSeconds: availabilityCooldownSeconds
        )
        return Context(
            database: database, directory: directory, auth: auth,
            clock: clock, tokens: tokens, foreground: foregroundState,
            client: client, authRequired: authRequired
        )
    }

    private func cleanup(_ context: Context) {
        try? context.database.queue.close()
        try? FileManager.default.removeItem(at: context.directory)
    }

    private func waitUntil(
        timeout: TimeInterval = 4,
        _ condition: @escaping @MainActor () async throws -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(try await condition())
    }

    private func cursor(_ context: Context, _ url: String) async throws -> String? {
        try await context.database.feedSyncStateRepository().get(rssFeedURL: url)?.syncCursor
    }

    // MARK: - Request shape and empty subscriptions

    @Test("Request shape matches the contract")
    func requestShapeMatchesContract() async throws {
        let a = "https://a.example/feed.xml"
        let b = "https://b.example/feed.xml"
        let context = try await makeContext(
            subscriptions: [
                SubscriptionRow(
                    rssFeedUrl: a, title: "A", lastUpdated: 1_700_000_000_000
                ),
                SubscriptionRow(rssFeedUrl: b, title: "B", lastUpdated: nil),
            ],
            seedSyncStates: false,
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                let feeds = FeedSyncFixtures.requestFeedURLs(record).map(FeedSyncFixtures.unchanged)
                return FeedSyncFixtures.okResponse(feeds: feeds)
            }
        )
        defer { cleanup(context) }
        try await context.database.feedSyncStateRepository().upsert(FeedSyncStateRow(
            rssFeedUrl: a, feedId: "feed-a", syncCursor: "cursor-old", syncedAt: 1
        ))

        let outcome = await context.client.performSync()
        #expect(outcome.responseReceived)
        #expect(!outcome.usedDirectFetch)
        #expect(context.authRequired.get() == 0)

        let apiRecords = WireProtocol.apiRecords()
        #expect(apiRecords.count == 1)
        #expect(WireProtocol.rssRecords().isEmpty)
        let request = try #require(apiRecords.first)
        #expect(request.method == "POST")
        #expect(request.url.absoluteString == "https://api.anycast.website/api/v2/feeds/sync")
        #expect(request.token == "token-initial")
        #expect(request.headers["Content-Type"] == "application/json")
        #expect(request.timeout == 10)
        let object = try #require(
            JSONSerialization.jsonObject(with: request.body) as? [String: Any]
        )
        #expect(object["app_version"] as? String == "2.0.0")
        let feeds = try #require(object["feeds"] as? [[String: Any]])
        #expect(feeds.count == 2)
        #expect(feeds[0]["url"] as? String == a)
        #expect(feeds[0]["sync_cursor"] as? String == "cursor-old")
        #expect((feeds[0]["since_pub_date_ms"] as? NSNumber)?.int64Value == 1_700_000_000_000)
        #expect(feeds[1]["url"] as? String == b)
        #expect(feeds[1]["sync_cursor"] is NSNull)
        #expect(feeds[1]["since_pub_date_ms"] is NSNull)
    }

    @Test("Empty subscription list makes no sync request signed in or out")
    func emptySubscriptionsMakeNoSyncRequest() async throws {
        let context = try await makeContext(
            subscriptions: [],
            seedSyncStates: false,
            handler: { record in
                Issue.record("unexpected request for empty subscriptions: \(record.url.path)")
                return .text(status: 500, "unexpected")
            }
        )
        defer { cleanup(context) }

        let outcome = await context.client.performSync()
        #expect(!outcome.responseReceived)
        #expect(!outcome.usedDirectFetch)
        #expect(WireProtocol.apiRecords().isEmpty)
        #expect(WireProtocol.rssRecords().isEmpty)

        context.auth.setCurrentUID(nil)
        let signedOut = await context.client.performSync()
        #expect(!signedOut.responseReceived)
        #expect(WireProtocol.apiRecords().isEmpty, "empty subscription list makes no request signed out")
    }

    @Test("Local libraries over 500 feeds are sliced into sequential requests")
    func subscriptionsOver500AreSliced() async throws {
        let subscriptions = (0..<501).map { index in
            SubscriptionRow(
                rssFeedUrl: "https://feed-\(index).example/rss.xml",
                title: "Show \(index)"
            )
        }
        let context = try await makeContext(
            subscriptions: subscriptions,
            seedSyncStates: false,
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                let feeds = FeedSyncFixtures.requestFeedURLs(record).map(FeedSyncFixtures.unchanged)
                return FeedSyncFixtures.okResponse(feeds: feeds)
            }
        )
        defer { cleanup(context) }
        let outcome = await context.client.performSync()
        #expect(outcome.responseReceived)
        #expect(!outcome.usedDirectFetch)
        let records = WireProtocol.apiRecords()
        #expect(records.count == 2)
        #expect(FeedSyncFixtures.requestFeedURLs(records[0]).count == 500)
        #expect(FeedSyncFixtures.requestFeedURLs(records[1]).count == 1)
    }

    // MARK: - Updated / identity mode

    @Test("identity_mode enclosure keeps two episodes sharing the same GUID")
    func enclosureModeKeepsDuplicateGuidEpisodes() async throws {
        let feedURL = "https://enclosure-mode.example/feed.xml"
        let context = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: feedURL, title: "Old Show")],
            seedSyncStates: false,
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                return FeedSyncFixtures.okResponse(feeds: [
                    FeedSyncFixtures.updated(
                        feedURL,
                        identityMode: "enclosure",
                        episodes: [
                            FeedSyncFixtures.episode(
                                guid: "same-guid",
                                enclosureURL: "https://enclosure-mode.example/one.mp3"
                            ),
                            FeedSyncFixtures.episode(
                                guid: "same-guid",
                                enclosureURL: "https://enclosure-mode.example/two.mp3"
                            ),
                        ],
                        cursor: "cursor-enclosure"
                    ),
                ])
            }
        )
        defer { cleanup(context) }
        let outcome = await context.client.performSync()
        #expect(outcome.changed)
        let rows = try await context.database.feedRepository().listAll()
        #expect(rows.count == 2)
        #expect(Set(rows.compactMap(\.guid)) == ["same-guid"])
        #expect(try await cursor(context, feedURL) == "cursor-enclosure")
    }

    // MARK: - has_more paging and anti-loop

    @Test("has_more resends only updated-with-more and page_budget sources, committing each page")
    func hasMorePartialPageContinuation() async throws {
        let a = "https://a.example/feed.xml"
        let b = "https://b.example/feed.xml"
        let c = "https://c.example/feed.xml"
        let d = "https://d.example/feed.xml"
        let observedCursors = Locked<[String: String?]>( [:])
        let commits = Locked(0)
        let context = try await makeContext(
            subscriptions: [
                SubscriptionRow(rssFeedUrl: a, title: "A"),
                SubscriptionRow(rssFeedUrl: b, title: "B"),
                SubscriptionRow(rssFeedUrl: c, title: "C"),
                SubscriptionRow(rssFeedUrl: d, title: "D"),
            ],
            foreground: false,
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                let urls = FeedSyncFixtures.requestFeedURLs(record)
                if urls == [a, b, c, d] {
                    return FeedSyncFixtures.okResponse(hasMore: true, feeds: [
                        FeedSyncFixtures.updated(a, episodes: [], cursor: "cursor-page-1", hasMore: true),
                        FeedSyncFixtures.deferred(b, reason: "page_budget"),
                        FeedSyncFixtures.pending(c),
                        FeedSyncFixtures.deferred(d, reason: "capacity"),
                    ])
                }
                if urls == [a, b] {
                    return FeedSyncFixtures.okResponse(hasMore: false, feeds: [
                        FeedSyncFixtures.updated(
                            a,
                            episodes: [
                                FeedSyncFixtures.episode(
                                    guid: "a-guid",
                                    enclosureURL: "https://a.example/ep.mp3"
                                ),
                            ],
                            cursor: "cursor-page-2",
                            hasMore: false
                        ),
                        FeedSyncFixtures.unchanged(b),
                    ])
                }
                Issue.record("unexpected page request: \(urls)")
                return .text(status: 500, "unexpected request")
            }
        )
        defer { cleanup(context) }
        context.client.onPageCommitted = { changed, subscriptionsChanged in
            commits.update { $0 + (changed && subscriptionsChanged ? 1 : 0) }
        }
        context.client.beforePageRequestHookForTesting = { pageIndex, _ in
            if pageIndex == 1 {
                let state = try? await context.database.feedSyncStateRepository().listAll()
                var map: [String: String?] = [:]
                for row in state ?? [] { map[row.rssFeedUrl] = row.syncCursor }
                observedCursors.set(map)
            }
        }

        let outcome = await context.client.performSync()
        #expect(outcome.responseReceived)
        #expect(!outcome.usedDirectFetch)
        #expect(WireProtocol.apiRecords().count == 2)
        #expect(observedCursors.get()[a] == "cursor-page-1")
        #expect(observedCursors.get()[b] == "cursor-old")
        #expect(commits.get() == 2)
        #expect(try await cursor(context, a) == "cursor-page-2")
        #expect(try await cursor(context, b) == "cursor-old")
        #expect(try await cursor(context, c) == "cursor-old")
        #expect(try await cursor(context, d) == "cursor-old")
        #expect(WireProtocol.rssRecords().isEmpty)
        let page2 = try #require(WireProtocol.apiRecords().last)
        let requestA = try #require(FeedSyncFixtures.requestFeed(page2, url: a))
        #expect(requestA["sync_cursor"] as? String == "cursor-page-1")
        let requestB = try #require(FeedSyncFixtures.requestFeed(page2, url: b))
        #expect(requestB["sync_cursor"] as? String == "cursor-old")
    }

    @Test("No-progress page_budget pages halve the subset and stop at a single source")
    func noProgressBinaryHalving() async throws {
        let urls = (0..<4).map { "https://defer-\($0).example/feed.xml" }
        let context = try await makeContext(
            subscriptions: urls.map { SubscriptionRow(rssFeedUrl: $0, title: $0) },
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                let requested = FeedSyncFixtures.requestFeedURLs(record)
                return FeedSyncFixtures.okResponse(
                    hasMore: true,
                    feeds: requested.map { FeedSyncFixtures.deferred($0, reason: "page_budget") }
                )
            }
        )
        defer { cleanup(context) }
        let outcome = await context.client.performSync()
        #expect(outcome.responseReceived)
        #expect(!outcome.usedDirectFetch)
        let records = WireProtocol.apiRecords()
        #expect(records.map { FeedSyncFixtures.requestFeedURLs($0).count } == [4, 2, 1, 1, 2, 1, 1])
        #expect(FeedSyncFixtures.requestFeedURLs(records[1]) == Array(urls.prefix(2)))
        #expect(FeedSyncFixtures.requestFeedURLs(records[2]) == [urls[0]])
        #expect(FeedSyncFixtures.requestFeedURLs(records[4]) == Array(urls.suffix(2)),
                "the right half must stay queued and be processed after the left half")
        for url in urls {
            #expect(try await cursor(context, url) == "cursor-old")
        }
        #expect(WireProtocol.rssRecords().isEmpty)
    }

    @Test("Single source with no cursor progress and has_more stops after one page")
    func singleSourceNoProgressStops() async throws {
        let feedURL = "https://single-no-progress.example/feed.xml"
        let context = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: feedURL, title: "Show")],
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                return FeedSyncFixtures.okResponse(hasMore: true, feeds: [
                    FeedSyncFixtures.updated(feedURL, episodes: [], cursor: "cursor-old", hasMore: true),
                ])
            }
        )
        defer { cleanup(context) }
        let outcome = await context.client.performSync()
        #expect(outcome.responseReceived)
        #expect(WireProtocol.apiRecords().count == 1)
        #expect(WireProtocol.rssRecords().isEmpty)
        #expect(try await cursor(context, feedURL) == "cursor-old")
    }

    @Test("Page count and elapsed-time guards stop has_more loops while preserving committed cursors")
    func pageAndTimeGuards() async throws {
        let feedURL = "https://guard.example/feed.xml"
        let pageCounter = Locked(0)
        let pageContext = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: feedURL, title: "Show")],
            maxPagesPerRound: 3,
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                let count = pageCounter.get() + 1
                pageCounter.set(count)
                return FeedSyncFixtures.okResponse(hasMore: true, feeds: [
                    FeedSyncFixtures.updated(
                        feedURL, episodes: [], cursor: "cursor-p\(count)", hasMore: true
                    ),
                ])
            }
        )
        defer { cleanup(pageContext) }
        let pageOutcome = await pageContext.client.performSync()
        #expect(pageOutcome.responseReceived)
        #expect(WireProtocol.apiRecords().count == 3)
        #expect(try await cursor(pageContext, feedURL) == "cursor-p3")
        #expect(WireProtocol.rssRecords().isEmpty)

        WireProtocol.reset { record in
            guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
            return FeedSyncFixtures.okResponse(hasMore: true, feeds: [
                FeedSyncFixtures.updated(feedURL, episodes: [], cursor: "cursor-time", hasMore: true),
            ])
        }
        let timeContext = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: feedURL, title: "Show")],
            maxRoundDuration: 5,
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                return FeedSyncFixtures.okResponse(hasMore: true, feeds: [
                    FeedSyncFixtures.updated(feedURL, episodes: [], cursor: "cursor-time", hasMore: true),
                ])
            }
        )
        defer { cleanup(timeContext) }
        timeContext.client.beforePageRequestHookForTesting = { _, _ in
            timeContext.clock.advance(10)
        }
        _ = await timeContext.client.performSync()
        #expect(WireProtocol.apiRecords().count == 1)
        #expect(try await cursor(timeContext, feedURL) == "cursor-time")
        #expect(WireProtocol.rssRecords().isEmpty)
    }

    @Test("Auth switch before page 2 stops paging without full direct fallback")
    func authSwitchBeforePage2StopsPaging() async throws {
        let a = "https://a.example/feed.xml"
        let b = "https://b.example/feed.xml"
        let authContext = try await makeContext(
            subscriptions: [
                SubscriptionRow(rssFeedUrl: a, title: "A"),
                SubscriptionRow(rssFeedUrl: b, title: "B"),
            ],
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                return FeedSyncFixtures.okResponse(hasMore: true, feeds: [
                    FeedSyncFixtures.updated(a, episodes: [], cursor: "cursor-a1", hasMore: true),
                    FeedSyncFixtures.deferred(b, reason: "page_budget"),
                ])
            }
        )
        defer { cleanup(authContext) }
        let observedPages = Locked<[Int]>([])
        authContext.client.beforePageRequestHookForTesting = { pageIndex, _ in
            observedPages.update { $0 + [pageIndex] }
            if pageIndex == 1 { authContext.auth.setCurrentUID("uid-b") }
        }
        let authOutcome = await authContext.client.performSync()
        #expect(observedPages.get() == [0, 1])
        #expect(WireProtocol.apiRecords().count == 1)
        #expect(try await cursor(authContext, a) == "cursor-a1")
        #expect(try await cursor(authContext, b) == "cursor-old")
        #expect(WireProtocol.rssRecords().isEmpty)
        _ = authOutcome
    }

    @Test("Task cancellation before page 2 stops paging without cancelling the test task")
    func taskCancellationBeforePage2StopsPaging() async throws {
        let a = "https://a.example/feed.xml"
        let b = "https://b.example/feed.xml"
        let cancelContext = try await makeContext(
            subscriptions: [
                SubscriptionRow(rssFeedUrl: a, title: "A"),
                SubscriptionRow(rssFeedUrl: b, title: "B"),
            ],
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                return FeedSyncFixtures.okResponse(hasMore: true, feeds: [
                    FeedSyncFixtures.updated(a, episodes: [], cursor: "cursor-a1", hasMore: true),
                    FeedSyncFixtures.deferred(b, reason: "page_budget"),
                ])
            }
        )
        defer { cleanup(cancelContext) }
        let observedPages = Locked<[Int]>([])
        let cancelIssued = Locked(false)
        cancelContext.client.beforePageRequestHookForTesting = { pageIndex, _ in
            observedPages.update { $0 + [pageIndex] }
            if pageIndex == 1 {
                cancelIssued.set(true)
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        // Cancellation runs in an isolated child task, never in the Swift
        // Testing task itself (which would mark the test cancelled/skipped).
        let cancelTask = Task { @MainActor in
            await cancelContext.client.performSync()
        }
        _ = await cancelTask.result
        #expect(!Task.isCancelled, "the outer test task must not be cancelled")
        #expect(cancelIssued.get())
        #expect(observedPages.get() == [0, 1], "the pageIndex == 1 hook must run")
        #expect(WireProtocol.apiRecords().count == 1)
        #expect(try await cursor(cancelContext, a) == "cursor-a1")
        #expect(try await cursor(cancelContext, b) == "cursor-old")
        #expect(WireProtocol.rssRecords().isEmpty)
    }

    @Test("Second page timeout stops paging with the page 1 cursor and no direct fallback")
    func secondPageTimeoutStopsPaging() async throws {
        let a = "https://a.example/feed.xml"
        let timeoutCalls = Locked(0)
        let timeoutContext = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: a, title: "A")],
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                let count = timeoutCalls.get() + 1
                timeoutCalls.set(count)
                if count == 1 {
                    return FeedSyncFixtures.okResponse(hasMore: true, feeds: [
                        FeedSyncFixtures.updated(a, episodes: [], cursor: "cursor-a1", hasMore: true),
                    ])
                }
                return .failure(.timedOut)
            }
        )
        defer { cleanup(timeoutContext) }
        let timeoutOutcome = await timeoutContext.client.performSync()
        #expect(timeoutCalls.get() == 2)
        #expect(timeoutOutcome.responseReceived)
        #expect(!timeoutOutcome.usedDirectFetch)
        #expect(WireProtocol.apiRecords().count == 2)
        #expect(WireProtocol.rssRecords().isEmpty)
        #expect(try await cursor(timeoutContext, a) == "cursor-a1")
    }

    // MARK: - Pending short rechecks

    @Test("Pending answers trigger bounded 2s/5s/15s foreground rechecks and never direct fetch")
    func pendingShortRechecks() async throws {
        let feedURL = "https://pending.example/feed.xml"
        let context = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: feedURL, title: "Show")],
            seedSyncStates: false,
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                let urls = FeedSyncFixtures.requestFeedURLs(record)
                return FeedSyncFixtures.okResponse(
                    feeds: urls.map { FeedSyncFixtures.pending($0) }
                )
            }
        )
        defer { cleanup(context) }
        let delays = Locked<[TimeInterval]>([])
        context.client.pendingRecheckSleep = { delay in
            delays.update { $0 + [delay] }
        }
        let outcome = await context.client.performSync()
        #expect(outcome.responseReceived)
        #expect(!outcome.usedDirectFetch)
        try await waitUntil { WireProtocol.apiRecords().count >= 4 }
        #expect(delays.get() == [2, 5, 15])
        #expect(WireProtocol.apiRecords().count == 4)
        for record in WireProtocol.apiRecords() {
            #expect(FeedSyncFixtures.requestFeedURLs(record) == [feedURL])
        }
        #expect(WireProtocol.rssRecords().isEmpty, "pending must never use RSSFetcher")
    }

    @Test("Pending recheck stops as soon as the source becomes updated")
    func pendingRecheckResolvesToUpdated() async throws {
        let feedURL = "https://pending-resolve.example/feed.xml"
        let apiCalls = Locked(0)
        let context = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: feedURL, title: "Show")],
            seedSyncStates: false,
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                let count = apiCalls.get() + 1
                apiCalls.set(count)
                let urls = FeedSyncFixtures.requestFeedURLs(record)
                if count == 1 {
                    return FeedSyncFixtures.okResponse(feeds: urls.map(FeedSyncFixtures.pending))
                }
                return FeedSyncFixtures.okResponse(feeds: [
                    FeedSyncFixtures.updated(
                        feedURL,
                        episodes: [
                            FeedSyncFixtures.episode(
                                guid: "pending-guid",
                                enclosureURL: "https://pending-resolve.example/ep.mp3"
                            ),
                        ],
                        cursor: "cursor-pending"
                    ),
                ])
            }
        )
        defer { cleanup(context) }
        let delays = Locked<[TimeInterval]>([])
        context.client.pendingRecheckSleep = { delay in
            delays.update { $0 + [delay] }
        }
        _ = await context.client.performSync()
        try await waitUntil { WireProtocol.apiRecords().count >= 2 }
        try await waitUntil {
            try await self.cursor(context, feedURL) == "cursor-pending"
        }
        try await Task.sleep(for: .milliseconds(80))
        #expect(delays.get() == [2])
        #expect(WireProtocol.apiRecords().count == 2)
        #expect(try await context.database.feedRepository().count() == 1)
        #expect(WireProtocol.rssRecords().isEmpty)
    }

    @Test("Pending rechecks are skipped in the background and cancelled by logout or a new refresh")
    func pendingRecheckForegroundAndCancellation() async throws {
        // Background: no schedule.
        let feedURL = "https://pending-bg.example/feed.xml"
        let bgContext = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: feedURL, title: "Show")],
            seedSyncStates: false,
            foreground: false,
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                let urls = FeedSyncFixtures.requestFeedURLs(record)
                return FeedSyncFixtures.okResponse(feeds: urls.map(FeedSyncFixtures.pending))
            }
        )
        defer { cleanup(bgContext) }
        let bgDelays = Locked<[TimeInterval]>([])
        bgContext.client.pendingRecheckSleep = { delay in bgDelays.update { $0 + [delay] } }
        _ = await bgContext.client.performSync()
        try await Task.sleep(for: .milliseconds(80))
        #expect(bgDelays.get().isEmpty)
        #expect(WireProtocol.apiRecords().count == 1)
        #expect(WireProtocol.rssRecords().isEmpty)

        // Logout cancels a sleeping recheck.
        WireProtocol.reset { record in
            guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
            let urls = FeedSyncFixtures.requestFeedURLs(record)
            return FeedSyncFixtures.okResponse(feeds: urls.map(FeedSyncFixtures.pending))
        }
        let logoutContext = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: feedURL, title: "Show")],
            seedSyncStates: false,
            foreground: true,
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                let urls = FeedSyncFixtures.requestFeedURLs(record)
                return FeedSyncFixtures.okResponse(feeds: urls.map(FeedSyncFixtures.pending))
            }
        )
        defer { cleanup(logoutContext) }
        let logoutStarted = Locked(0)
        logoutContext.client.pendingRecheckSleep = { _ in
            logoutStarted.update { $0 + 1 }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        _ = await logoutContext.client.performSync()
        try await waitUntil { logoutStarted.get() == 1 }
        logoutContext.auth.setCurrentUID(nil)
        try await Task.sleep(nanoseconds: 250_000_000)
        #expect(WireProtocol.apiRecords().count == 1)
        #expect(WireProtocol.rssRecords().isEmpty)

        // A new refresh cancels the pending recheck.
        WireProtocol.reset { record in
            guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
            let urls = FeedSyncFixtures.requestFeedURLs(record)
            return FeedSyncFixtures.okResponse(feeds: urls.map(FeedSyncFixtures.pending))
        }
        let refreshContext = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: feedURL, title: "Show")],
            seedSyncStates: false,
            foreground: true,
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                let urls = FeedSyncFixtures.requestFeedURLs(record)
                return FeedSyncFixtures.okResponse(feeds: urls.map(FeedSyncFixtures.pending))
            }
        )
        defer { cleanup(refreshContext) }
        let refreshStarted = Locked(0)
        let refreshRound = Locked(0)
        refreshContext.client.pendingRecheckSleep = { _ in
            refreshStarted.update { $0 + 1 }
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        refreshContext.client.onPageCommitted = nil
        // Make the second full round resolve cleanly so it schedules no new
        // pending timer of its own.
        WireProtocol.resetHandler { record in
            guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
            let round = refreshRound.get() + 1
            refreshRound.set(round)
            if round == 1 {
                let urls = FeedSyncFixtures.requestFeedURLs(record)
                return FeedSyncFixtures.okResponse(feeds: urls.map(FeedSyncFixtures.pending))
            }
            return FeedSyncFixtures.okResponse(feeds: [FeedSyncFixtures.unchanged(feedURL)])
        }
        _ = await refreshContext.client.performSync()
        try await waitUntil { refreshStarted.get() == 1 }
        _ = await refreshContext.client.performSync()
        try await Task.sleep(nanoseconds: 250_000_000)
        #expect(WireProtocol.apiRecords().count == 2, "only the two full rounds ran")
        #expect(WireProtocol.rssRecords().isEmpty)
    }

    // MARK: - Direct-only and local boundary discipline

    @Test("public direct_only never fetches RSS; it preserves local cache and marks retryable")
    func directOnlyPublicNeverDirectFetches() async throws {
        let a = "https://direct-a.example/feed.xml"
        let b = "https://direct-b.example/feed.xml"
        let localEpisode = FeedEpisodeRow(
            title: "Saved Episode",
            enclosureUrl: "https://direct-a.example/saved.mp3",
            rssFeedUrl: a
        )
        let context = try await makeContext(
            subscriptions: [
                SubscriptionRow(rssFeedUrl: a, title: "A"),
                SubscriptionRow(rssFeedUrl: b, title: "B"),
            ],
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                return FeedSyncFixtures.okResponse(feeds: [
                    FeedSyncFixtures.directOnly(a, reason: "blocked_upstream"),
                    FeedSyncFixtures.unchanged(b),
                ])
            }
        )
        defer { cleanup(context) }
        try await context.database.feedRepository().insertMany([localEpisode])
        let outcome = await context.client.performSync()
        #expect(outcome.responseReceived)
        #expect(!outcome.usedDirectFetch)
        #expect(outcome.failed)
        #expect(outcome.retryable)
        #expect(WireProtocol.apiRecords().count == 1)
        #expect(WireProtocol.rssRecords().isEmpty)
        #expect(try await context.database.feedRepository().listAll().map(\.title) == ["Saved Episode"])
        #expect(try await context.database.subscriptionRepository().get(byRSSFeedURL: a)?.title == "A")
        #expect(try await cursor(context, a) == "cursor-old")
        #expect(try await cursor(context, b) == "cursor-old")
    }

    @Test("Signed-out anonymous sync succeeds with no cache, no Authorization and zero direct RSS")
    func signedOutAnonymousSyncColdSuccess() async throws {
        let a = "https://signed-out-cold.example/feed.xml"
        let context = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: a, title: "A")],
            seedSyncStates: false,
            signedIn: false,
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                #expect(record.headers["Authorization"] == nil)
                #expect(record.token == nil)
                let feed = FeedSyncFixtures.requestFeed(record, url: a)
                #expect(feed?["sync_cursor"] is NSNull)
                return FeedSyncFixtures.okResponse(feeds: [
                    FeedSyncFixtures.updated(
                        a,
                        channel: FeedSyncFixtures.channelWithTitle("Anonymous Show"),
                        episodes: [
                            FeedSyncFixtures.episode(
                                guid: "anon-guid",
                                enclosureURL: "https://signed-out-cold.example/ep.mp3",
                                title: "Anonymous Episode"
                            ),
                        ],
                        cursor: "cursor-anon"
                    ),
                ])
            }
        )
        defer { cleanup(context) }
        let outcome = await context.client.performSync()
        #expect(outcome.responseReceived)
        #expect(!outcome.failed)
        #expect(!outcome.retryable)
        #expect(!outcome.usedDirectFetch)
        #expect(WireProtocol.rssRecords().isEmpty)
        let records = WireProtocol.apiRecords()
        #expect(records.count == 1)
        #expect(records.first?.token == nil)
        #expect(records.first?.headers["Authorization"] == nil)
        #expect(try await context.database.feedRepository().listAll().map(\.title) == ["Anonymous Episode"])
        #expect(try await context.database.subscriptionRepository().get(byRSSFeedURL: a)?.title == "Anonymous Show")
        #expect(try await cursor(context, a) == "cursor-anon")
    }

    @Test("Signed-out anonymous sync sends existing cursor and preserves cached local rows")
    func signedOutAnonymousSyncExistingCursor() async throws {
        let a = "https://signed-out-cursor.example/feed.xml"
        let context = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: a, title: "A")],
            seedSyncStates: true,
            signedIn: false,
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                #expect(record.headers["Authorization"] == nil)
                let feed = FeedSyncFixtures.requestFeed(record, url: a)
                #expect(feed?["sync_cursor"] as? String == "cursor-old")
                return FeedSyncFixtures.okResponse(feeds: [
                    FeedSyncFixtures.updated(
                        a,
                        episodes: [
                            FeedSyncFixtures.episode(
                                guid: "anon-refresh",
                                enclosureURL: "https://signed-out-cursor.example/new.mp3",
                                title: "New Episode"
                            ),
                        ],
                        cursor: "cursor-new"
                    ),
                ])
            }
        )
        defer { cleanup(context) }
        try await context.database.feedRepository().insertMany([
            FeedEpisodeRow(
                title: "Cached Episode",
                enclosureUrl: "https://signed-out-cursor.example/local.mp3",
                rssFeedUrl: a
            ),
        ])
        let outcome = await context.client.performSync()
        #expect(outcome.responseReceived)
        #expect(!outcome.failed)
        #expect(!outcome.usedDirectFetch)
        #expect(WireProtocol.apiRecords().map(\.token) == [nil])
        #expect(WireProtocol.rssRecords().isEmpty)
        #expect(try await cursor(context, a) == "cursor-new")
        let titles = Set(try await context.database.feedRepository().listAll().compactMap(\.title))
        #expect(titles.contains("Cached Episode"))
        #expect(titles.contains("New Episode"))
    }

    @Test("Signed-out anonymous sync pages with has_more without Authorization or RSS")
    func signedOutAnonymousSyncPaging() async throws {
        let a = "https://signed-out-paging.example/feed.xml"
        let context = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: a, title: "A")],
            seedSyncStates: false,
            signedIn: false,
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                #expect(record.headers["Authorization"] == nil)
                let cursor = FeedSyncFixtures.requestFeed(record, url: a)?["sync_cursor"]
                if cursor is NSNull {
                    return FeedSyncFixtures.okResponse(hasMore: true, feeds: [
                        FeedSyncFixtures.updated(
                            a,
                            episodes: [
                                FeedSyncFixtures.episode(
                                    guid: "page-1",
                                    enclosureURL: "https://signed-out-paging.example/1.mp3",
                                    title: "Page 1"
                                ),
                            ],
                            cursor: "cursor-1",
                            hasMore: true
                        ),
                    ])
                }
                #expect(cursor as? String == "cursor-1")
                return FeedSyncFixtures.okResponse(feeds: [
                    FeedSyncFixtures.updated(
                        a,
                        episodes: [
                            FeedSyncFixtures.episode(
                                guid: "page-2",
                                enclosureURL: "https://signed-out-paging.example/2.mp3",
                                title: "Page 2"
                            ),
                        ],
                        cursor: "cursor-2"
                    ),
                ])
            }
        )
        defer { cleanup(context) }
        let outcome = await context.client.performSync()
        #expect(outcome.responseReceived)
        #expect(!outcome.failed)
        #expect(!outcome.usedDirectFetch)
        let records = WireProtocol.apiRecords()
        #expect(records.count == 2)
        #expect(records.allSatisfy { $0.token == nil && $0.headers["Authorization"] == nil })
        #expect(WireProtocol.rssRecords().isEmpty)
        let titles = Set(try await context.database.feedRepository().listAll().compactMap(\.title))
        #expect(titles == ["Page 1", "Page 2"])
        #expect(try await cursor(context, a) == "cursor-2")
    }

    @Test("Signed-out anonymous sync failure keeps cache and retries without Authorization or RSS")
    func signedOutAnonymousSyncFailureAndRetry() async throws {
        let a = "https://signed-out-fail.example/feed.xml"
        let calls = Locked(0)
        let context = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: a, title: "A")],
            seedSyncStates: true,
            signedIn: false,
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                #expect(record.headers["Authorization"] == nil)
                let call = calls.get() + 1
                calls.set(call)
                if call == 1 { return .text(status: 503, "backend down") }
                return FeedSyncFixtures.okResponse(feeds: [
                    FeedSyncFixtures.updated(
                        a,
                        episodes: [
                            FeedSyncFixtures.episode(
                                guid: "retry-guid",
                                enclosureURL: "https://signed-out-fail.example/retry.mp3",
                                title: "After Retry"
                            ),
                        ],
                        cursor: "cursor-retry"
                    ),
                ])
            }
        )
        defer { cleanup(context) }
        try await context.database.feedRepository().insertMany([
            FeedEpisodeRow(
                title: "Cached Failure Episode",
                enclosureUrl: "https://signed-out-fail.example/local.mp3",
                rssFeedUrl: a
            ),
        ])
        let failed = await context.client.performSync()
        #expect(failed.failed)
        #expect(failed.retryable)
        #expect(!failed.usedDirectFetch)
        #expect(WireProtocol.rssRecords().isEmpty)
        #expect(try await context.database.feedRepository().listAll().map(\.title) == ["Cached Failure Episode"])
        #expect(try await cursor(context, a) == "cursor-old")

        let retried = await context.client.performSync()
        #expect(retried.responseReceived)
        #expect(!retried.failed)
        #expect(!retried.retryable)
        #expect(!retried.usedDirectFetch)
        #expect(WireProtocol.apiRecords().allSatisfy { $0.token == nil })
        #expect(WireProtocol.rssRecords().isEmpty)
        #expect(try await cursor(context, a) == "cursor-retry")
        let titles = Set(try await context.database.feedRepository().listAll().compactMap(\.title))
        #expect(titles.contains("Cached Failure Episode"))
        #expect(titles.contains("After Retry"))
    }

    @Test("Signing in during an anonymous sync round cancels writes and cursors")
    func signedOutAnonymousSwitchCancelsInFlightRound() async throws {
        let a = "https://signed-out-switch.example/feed.xml"
        let gate = DispatchSemaphore(value: 0)
        let context = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: a, title: "A")],
            seedSyncStates: false,
            signedIn: false,
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                #expect(record.headers["Authorization"] == nil)
                return FeedSyncFixtures.okResponse(feeds: [
                    FeedSyncFixtures.updated(
                        a,
                        episodes: [
                            FeedSyncFixtures.episode(
                                guid: "stale-anon",
                                enclosureURL: "https://signed-out-switch.example/stale.mp3",
                                title: "Stale"
                            ),
                        ],
                        cursor: "cursor-stale"
                    ),
                ]).gated(gate)
            }
        )
        defer { cleanup(context) }
        let task = Task { await context.client.performSync() }
        try await waitUntil { WireProtocol.apiRecords().count >= 1 }
        context.auth.setCurrentUID("uid-b")
        gate.signal()
        let outcome = await task.value
        #expect(!outcome.responseReceived)
        #expect(!outcome.changed)
        #expect(try await context.database.feedRepository().count() == 0)
        #expect(try await cursor(context, a) == nil)
        #expect(WireProtocol.rssRecords().isEmpty)
    }

    @Test("Signed-out local/private boundary sources still use the local direct reader")
    func signedOutBoundaryStillDirectFetches() async throws {
        let localURL = "http://localhost:8080/feed.xml"
        let context = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: localURL, title: "Local")],
            signedIn: false,
            handler: { record in
                if record.isFeedSyncAPI { return .text(status: 500, "no API") }
                return FeedSyncFixtures.rssOutcome()
            }
        )
        defer { cleanup(context) }
        let outcome = await context.client.performSync()
        #expect(outcome.usedDirectFetch)
        #expect(!outcome.responseReceived)
        #expect(!outcome.failed, "a successful local boundary fetch is not a backend error")
        #expect(WireProtocol.apiRecords().isEmpty)
        #expect(WireProtocol.rssRecords().map(\.url.absoluteString) == [localURL])
        #expect(try await context.database.feedRepository().count() == 1)
        #expect(try await cursor(context, localURL) == nil)
    }

    @Test("Backend failure preserves local cache and exposes a retryable outcome; retry recovers")
    func backendFailurePreservesLocalCacheAndRecovers() async throws {
        let a = "https://backend-down.example/feed.xml"
        let failures = Locked(0)
        let context = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: a, title: "A")],
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                let call = failures.get() + 1
                failures.set(call)
                if call == 1 { return .failure(.notConnectedToInternet) }
                return FeedSyncFixtures.okResponse(feeds: [
                    FeedSyncFixtures.updated(
                        a,
                        episodes: [
                            FeedSyncFixtures.episode(
                                guid: "new-after-retry",
                                enclosureURL: "https://backend-down.example/new.mp3",
                                title: "New After Retry"
                            ),
                        ],
                        cursor: "cursor-new"
                    ),
                ])
            }
        )
        defer { cleanup(context) }
        try await context.database.feedRepository().insertMany([
            FeedEpisodeRow(
                title: "Local Cache",
                enclosureUrl: "https://backend-down.example/local.mp3",
                rssFeedUrl: a
            ),
        ])
        let failed = await context.client.performSync()
        #expect(failed.failed)
        #expect(failed.retryable)
        #expect(!failed.usedDirectFetch)
        #expect(WireProtocol.rssRecords().isEmpty)
        #expect(try await context.database.feedRepository().listAll().map(\.title) == ["Local Cache"])
        #expect(try await cursor(context, a) == "cursor-old")

        let recovered = await context.client.performSync()
        #expect(recovered.responseReceived)
        #expect(!recovered.failed)
        #expect(!recovered.retryable)
        #expect(WireProtocol.rssRecords().isEmpty)
        let titles = Set(try await context.database.feedRepository().listAll().compactMap(\.title))
        #expect(titles.contains("Local Cache"))
        #expect(titles.contains("New After Retry"))
    }

    @Test("Local boundary URLs bypass the sync body and direct fetch independently")
    func localBoundaryIsolation() async throws {
        let publicURL = "https://public.example/feed.xml"
        let localURL = "http://localhost:8080/feed.xml"
        let credentialsURL = "https://user:pass@private.example/feed.xml"
        let context = try await makeContext(
            subscriptions: [
                SubscriptionRow(rssFeedUrl: publicURL, title: "Public"),
                SubscriptionRow(rssFeedUrl: localURL, title: "Local"),
                SubscriptionRow(rssFeedUrl: credentialsURL, title: "Credentials"),
            ],
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                return FeedSyncFixtures.okResponse(feeds: [
                    FeedSyncFixtures.unchanged(publicURL),
                ])
            }
        )
        defer { cleanup(context) }
        let outcome = await context.client.performSync()
        #expect(outcome.responseReceived)
        #expect(outcome.usedDirectFetch)
        let api = try #require(WireProtocol.apiRecords().first)
        #expect(FeedSyncFixtures.requestFeedURLs(api) == [publicURL])
        let rssURLs = Set(WireProtocol.rssRecords().map(\.url.absoluteString))
        #expect(rssURLs == [localURL, credentialsURL])
        #expect(try await cursor(context, publicURL) == "cursor-old")
        #expect(try await cursor(context, localURL) == nil)
        #expect(try await cursor(context, credentialsURL) == nil)
    }

    // MARK: - 401, 409, 429, decode, DB write failure

    @Test("Second 401 never triggers direct fetch, even across repeated rounds")
    func second401NeverDirectFetches() async throws {
        let a = "https://unauthorized.example/feed.xml"
        let context = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: a, title: "A")],
            handler: { record in
                if record.isFeedSyncAPI {
                    return .text(
                        status: 401,
                        #"{"error":{"code":"UNAUTHORIZED","message":"Authentication required"}}"#
                    )
                }
                return FeedSyncFixtures.rssOutcome()
            }
        )
        defer { cleanup(context) }
        for _ in 0..<3 {
            let outcome = await context.client.performSync()
            #expect(!outcome.usedDirectFetch)
            #expect(!outcome.responseReceived)
            #expect(context.authRequired.get() == 0)
            #expect(try await cursor(context, a) == "cursor-old")
            #expect(try await context.database.feedRepository().count() == 0)
            #expect(WireProtocol.rssRecords().isEmpty)
        }
        #expect(WireProtocol.apiRecords().count == 6, "one silent refresh retry per round")
        #expect(context.tokens.calls().filter { $0 }.count == 3)
    }

    @Test("Account deletion, decode errors, malformed pages and local DB write failures never direct fetch")
    func nonFallbackFailuresNeverDirectFetch() async throws {
        let a = "https://no-fallback.example/feed.xml"
        let cases: [(String, @Sendable (WireProtocol.Recorded) -> WireProtocol.Outcome, Bool)] = [
            (
                "account deleting",
                { record in
                    guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                    return .text(
                        status: 409,
                        #"{"error":{"code":"ACCOUNT_DELETING","message":"Account deletion is in progress"}}"#
                    )
                },
                false
            ),
            (
                "decode error",
                { record in
                    guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                    return .text(status: 200, "not json")
                },
                false
            ),
            (
                "malformed omitted feed",
                { record in
                    guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                    return FeedSyncFixtures.okResponse(feeds: [])
                },
                false
            ),
            (
                "malformed updated episodes",
                { record in
                    guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                    let data = Data("""
                        {"status":"ok","has_more":false,
                         "feeds":[{"url":"\(a)","status":"updated","feed_id":"f",
                          "identity_mode":"guid",
                          "channel":{"title":"S","description":"D","image_url":"","link":"",
                                     "categories":[],"author":"","email":""},
                          "sync_cursor":"c","has_more":false}]}
                        """.utf8)
                    return .response(status: 200, body: data)
                },
                false
            ),
        ]
        for (label, handler, expectedResponse) in cases {
            let context = try await makeContext(
                subscriptions: [SubscriptionRow(rssFeedUrl: a, title: "A")],
                handler: handler
            )
            defer { cleanup(context) }
            let outcome = await context.client.performSync()
            #expect(!outcome.usedDirectFetch, "\(label)")
            #expect(outcome.responseReceived == expectedResponse, "\(label)")
            #expect(try await cursor(context, a) == "cursor-old", "\(label): cursor preserved")
            #expect(try await context.database.feedRepository().count() == 0, "\(label)")
            #expect(WireProtocol.rssRecords().isEmpty, "\(label)")
        }

        // Local DB write failure during the page transaction.
        let dbContext = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: a, title: "A")],
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                return FeedSyncFixtures.okResponse(feeds: [
                    FeedSyncFixtures.updated(
                        a,
                        episodes: [
                            FeedSyncFixtures.episode(
                                guid: "db-fail",
                                enclosureURL: "https://no-fallback.example/fail.mp3"
                            ),
                        ],
                        cursor: "cursor-new"
                    ),
                ])
            }
        )
        defer { cleanup(dbContext) }
        try await dbContext.database.queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_episode_insert
                BEFORE INSERT ON feedEpisode
                BEGIN
                  SELECT RAISE(ABORT, 'forced local write failure');
                END
            """)
        }
        let dbOutcome = await dbContext.client.performSync()
        #expect(!dbOutcome.usedDirectFetch)
        #expect(!dbOutcome.changed)
        #expect(try await cursor(dbContext, a) == "cursor-old")
        #expect(try await dbContext.database.feedRepository().count() == 0)
        #expect(WireProtocol.rssRecords().isEmpty)
    }

    @Test("429 Retry-After is respected without direct fallback")
    func retryAfterRespectedWithoutDirect() async throws {
        let a = "https://rate-limited.example/feed.xml"
        let apiCalls = Locked(0)
        let context = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: a, title: "A")],
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                let count = apiCalls.get() + 1
                apiCalls.set(count)
                if count == 1 {
                    return .text(
                        status: 429,
                        #"{"error":{"code":"RATE_LIMITED","message":"Too many feed sync requests"}}"#,
                        headers: ["Content-Type": "application/json", "Retry-After": "120"]
                    )
                }
                return FeedSyncFixtures.okResponse(feeds: [FeedSyncFixtures.unchanged(a)])
            }
        )
        defer { cleanup(context) }
        let first = await context.client.performSync()
        #expect(!first.usedDirectFetch)
        #expect(!first.responseReceived)
        #expect(WireProtocol.apiRecords().count == 1)
        #expect(try await cursor(context, a) == "cursor-old")

        let second = await context.client.performSync()
        #expect(!second.usedDirectFetch)
        #expect(WireProtocol.apiRecords().count == 1, "Retry-After delays the next request")
        #expect(WireProtocol.rssRecords().isEmpty)

        context.clock.advance(121)
        let third = await context.client.performSync()
        #expect(third.responseReceived)
        #expect(!third.usedDirectFetch)
        #expect(WireProtocol.apiRecords().count == 2)
        #expect(WireProtocol.rssRecords().isEmpty)
    }

    @Test("Confirmed repeated transport failures open a bounded breaker without any direct RSS fallback")
    func availabilityCircuitBreaker() async throws {
        let a = "https://breaker.example/feed.xml"
        let apiCalls = Locked(0)
        let handler: @Sendable (WireProtocol.Recorded) -> WireProtocol.Outcome = { record in
            guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
            let count = apiCalls.get() + 1
            apiCalls.set(count)
            if count <= 3 {
                return .failure(.notConnectedToInternet)
            }
            return FeedSyncFixtures.okResponse(feeds: [FeedSyncFixtures.unchanged(a)])
        }
        let context = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: a, title: "A")],
            handler: handler
        )
        defer { cleanup(context) }

        let first = await context.client.performSync()
        #expect(!first.usedDirectFetch)
        #expect(WireProtocol.apiRecords().count == 1)
        #expect(WireProtocol.rssRecords().isEmpty)
        #expect(try await cursor(context, a) == "cursor-old")

        let second = await context.client.performSync()
        #expect(!second.usedDirectFetch)
        #expect(WireProtocol.apiRecords().count == 2)
        #expect(WireProtocol.rssRecords().isEmpty)
        #expect(try await cursor(context, a) == "cursor-old")

        let third = await context.client.performSync()
        #expect(!third.usedDirectFetch)
        #expect(third.failed)
        #expect(third.retryable)
        #expect(WireProtocol.apiRecords().count == 3)
        #expect(WireProtocol.rssRecords().isEmpty)
        #expect(try await cursor(context, a) == "cursor-old")
        #expect(try await context.database.feedRepository().count() == 0)

        // Circuit open: next round skips API, marks retryable, and never
        // silently direct-fetches the public source.
        let open = await context.client.performSync()
        #expect(!open.usedDirectFetch)
        #expect(open.failed)
        #expect(open.retryable)
        #expect(WireProtocol.apiRecords().count == 3)
        #expect(WireProtocol.rssRecords().isEmpty)

        // Cooldown expiry: the API is retried; success closes the circuit.
        context.clock.advance(301)
        let halfOpen = await context.client.performSync()
        #expect(halfOpen.responseReceived)
        #expect(!halfOpen.failed)
        #expect(!halfOpen.usedDirectFetch)
        #expect(WireProtocol.apiRecords().count == 4)
        #expect(WireProtocol.rssRecords().isEmpty)
    }

    // MARK: - Subscription generation & auth pin

    @Test("Unsubscribe and same-URL resubscribe with nil cursor and reused id skips stale server merge")
    func resubscribeDuringInFlightSyncSkipsStaleMerge() async throws {
        let a = "https://resubscribe-sync.example/feed.xml"
        let gate = DispatchSemaphore(value: 0)
        let context = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: a, title: "Original")],
            seedSyncStates: false,
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                return FeedSyncFixtures.okResponse(feeds: [
                    FeedSyncFixtures.updated(
                        a,
                        episodes: [
                            FeedSyncFixtures.episode(
                                guid: "stale-guid",
                                enclosureURL: "https://resubscribe-sync.example/stale.mp3"
                            ),
                        ],
                        cursor: "stale-cursor"
                    ),
                ]).gated(gate)
            }
        )
        defer { cleanup(context) }
        let task = Task { await context.client.performSync() }
        try await waitUntil { WireProtocol.apiRecords().count >= 1 }

        let oldSub = try #require(try await context.database.subscriptionRepository().get(byRSSFeedURL: a))
        #expect(oldSub.id == 1)
        try await context.database.subscriptionRepository().remove(oldSub)
        try await context.database.subscriptionRepository().addMany([
            SubscriptionRow(rssFeedUrl: a, title: "Replacement"),
        ])
        let newSub = try #require(try await context.database.subscriptionRepository().get(byRSSFeedURL: a))
        #expect(newSub.id == 1, "SQLite reuses the row id after deleting the only subscription")
        #expect(try await cursor(context, a) == nil)
        gate.signal()
        let outcome = await task.value
        #expect(!outcome.usedDirectFetch)
        #expect(WireProtocol.rssRecords().isEmpty)
        let stored = try await context.database.subscriptionRepository().listAll()
        #expect(stored.first { $0.rssFeedUrl == a }?.id == newSub.id)
        #expect(stored.first { $0.rssFeedUrl == a }?.title == "Replacement")
        #expect(try await context.database.feedRepository().count() == 0,
                "stale server episode must not be written")
        #expect(try await cursor(context, a) == nil,
                "stale server cursor must not be written")
    }

    @Test("Unsubscribe and same-URL resubscribe with nil cursor and reused id skips stale local boundary save")
    func resubscribeDuringDirectFetchSkipsStaleSave() async throws {
        let a = "http://localhost:8080/resubscribe-direct/feed.xml"
        let gate = DispatchSemaphore(value: 0)
        let context = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: a, title: "Original")],
            seedSyncStates: false,
            handler: { record in
                if record.isFeedSyncAPI {
                    Issue.record("local boundary address must skip the sync API")
                    return .text(status: 500, "unexpected")
                }
                return FeedSyncFixtures.rssOutcome().gated(gate)
            }
        )
        defer { cleanup(context) }
        let task = Task { await context.client.performSync() }
        try await waitUntil { WireProtocol.rssRecords().count >= 1 }

        let oldSub = try #require(try await context.database.subscriptionRepository().get(byRSSFeedURL: a))
        #expect(oldSub.id == 1)
        try await context.database.subscriptionRepository().remove(oldSub)
        try await context.database.subscriptionRepository().addMany([
            SubscriptionRow(rssFeedUrl: a, title: "Replacement"),
        ])
        let newSub = try #require(try await context.database.subscriptionRepository().get(byRSSFeedURL: a))
        #expect(newSub.id == 1, "SQLite reuses the row id after deleting the only subscription")
        #expect(try await cursor(context, a) == nil)
        gate.signal()
        _ = await task.value
        let stored = try await context.database.subscriptionRepository().listAll()
        #expect(stored.first { $0.rssFeedUrl == a }?.id == newSub.id)
        #expect(stored.first { $0.rssFeedUrl == a }?.title == "Replacement")
        #expect(try await context.database.feedRepository().count() == 0,
                "stale direct episode must not be written")
        #expect(try await cursor(context, a) == nil)
    }

    @Test("Account switch during identity read prevents merges and cursors from applying")
    func authSwitchDuringIdentityReadAbortsWrites() async throws {
        let feedURL = "https://switch-identity.example/feed.xml"
        let context = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: feedURL, title: "Show")],
            seedSyncStates: false,
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                return FeedSyncFixtures.okResponse(feeds: [
                    FeedSyncFixtures.updated(
                        feedURL,
                        episodes: [
                            FeedSyncFixtures.episode(
                                guid: "switch-guid",
                                enclosureURL: "https://switch-identity.example/ep.mp3"
                            ),
                        ],
                        cursor: "cursor-new"
                    ),
                ])
            }
        )
        defer { cleanup(context) }
        context.client.afterIdentityReadHookForTesting = {
            context.auth.setCurrentUID("uid-b")
        }
        let outcome = await context.client.performSync()
        #expect(!outcome.responseReceived)
        #expect(!outcome.usedDirectFetch)
        #expect(try await context.database.feedRepository().count() == 0)
        #expect(try await context.database.feedSyncStateRepository().listAll().isEmpty)
        #expect(WireProtocol.apiRecords().count == 1)
        #expect(WireProtocol.rssRecords().isEmpty)
    }

    // MARK: - Queue splitting, 413 and pending follow-up

    @Test("Split page_budget halves are both enqueued and both commit")
    func splitPageBudgetHalvesBothCommit() async throws {
        let a = "https://split-a.example/feed.xml"
        let b = "https://split-b.example/feed.xml"
        let context = try await makeContext(
            subscriptions: [
                SubscriptionRow(rssFeedUrl: a, title: "A"),
                SubscriptionRow(rssFeedUrl: b, title: "B"),
            ],
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                let urls = FeedSyncFixtures.requestFeedURLs(record)
                if urls == [a, b] {
                    return FeedSyncFixtures.okResponse(hasMore: true, feeds: [
                        FeedSyncFixtures.deferred(a, reason: "page_budget"),
                        FeedSyncFixtures.deferred(b, reason: "page_budget"),
                    ])
                }
                if urls == [a] {
                    return FeedSyncFixtures.okResponse(feeds: [
                        FeedSyncFixtures.updated(
                            a,
                            channel: FeedSyncFixtures.channelWithTitle( "Show A"),
                            episodes: [
                                FeedSyncFixtures.episode(
                                    guid: "a-guid",
                                    enclosureURL: "https://split-a.example/ep.mp3"
                                ),
                            ],
                            cursor: "cursor-a"
                        ),
                    ])
                }
                if urls == [b] {
                    return FeedSyncFixtures.okResponse(feeds: [
                        FeedSyncFixtures.updated(
                            b,
                            channel: FeedSyncFixtures.channelWithTitle( "Show B"),
                            episodes: [
                                FeedSyncFixtures.episode(
                                    guid: "b-guid",
                                    enclosureURL: "https://split-b.example/ep.mp3"
                                ),
                            ],
                            cursor: "cursor-b"
                        ),
                    ])
                }
                Issue.record("unexpected request: \(urls)")
                return .text(status: 500, "unexpected")
            }
        )
        defer { cleanup(context) }
        let outcome = await context.client.performSync()
        #expect(outcome.responseReceived)
        #expect(!outcome.usedDirectFetch)
        let records = WireProtocol.apiRecords()
        #expect(records.map(FeedSyncFixtures.requestFeedURLs) == [[a, b], [a], [b]])
        #expect(try await cursor(context, a) == "cursor-a")
        #expect(try await cursor(context, b) == "cursor-b")
        let episodes = try await context.database.feedRepository().listAll()
        #expect(Set(episodes.compactMap(\.guid)) == ["a-guid", "b-guid"])
        #expect(WireProtocol.rssRecords().isEmpty)
    }

    @Test("Single non-progressing source terminates without blocking the queued peer")
    func singleNoProgressDoesNotBlockQueuedPeer() async throws {
        let a = "https://stuck-a.example/feed.xml"
        let b = "https://stuck-b.example/feed.xml"
        let context = try await makeContext(
            subscriptions: [
                SubscriptionRow(rssFeedUrl: a, title: "A"),
                SubscriptionRow(rssFeedUrl: b, title: "B"),
            ],
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                let urls = FeedSyncFixtures.requestFeedURLs(record)
                if urls == [a, b] {
                    return FeedSyncFixtures.okResponse(hasMore: true, feeds: [
                        FeedSyncFixtures.deferred(a, reason: "page_budget"),
                        FeedSyncFixtures.deferred(b, reason: "page_budget"),
                    ])
                }
                if urls == [a] {
                    return FeedSyncFixtures.okResponse(hasMore: true, feeds: [
                        FeedSyncFixtures.deferred(a, reason: "page_budget"),
                    ])
                }
                if urls == [b] {
                    return FeedSyncFixtures.okResponse(feeds: [
                        FeedSyncFixtures.updated(
                            b,
                            channel: FeedSyncFixtures.channelWithTitle( "Show B"),
                            episodes: [
                                FeedSyncFixtures.episode(
                                    guid: "b-ok",
                                    enclosureURL: "https://stuck-b.example/ep.mp3"
                                ),
                            ],
                            cursor: "cursor-b"
                        ),
                    ])
                }
                Issue.record("unexpected request: \(urls)")
                return .text(status: 500, "unexpected")
            }
        )
        defer { cleanup(context) }
        let outcome = await context.client.performSync()
        #expect(outcome.responseReceived)
        #expect(!outcome.usedDirectFetch)
        #expect(WireProtocol.apiRecords().count == 3)
        #expect(try await cursor(context, a) == "cursor-old")
        #expect(try await cursor(context, b) == "cursor-b")
        #expect(try await context.database.feedRepository().count() == 1)
        #expect(WireProtocol.rssRecords().isEmpty)
    }

    @Test("Unsubscribe mid-round with has_more=true is dropped instead of spinning")
    func unsubscribeDuringHasMoreStopsLoopImmediately() async throws {
        let a = "https://unsub-hasmore.example/feed.xml"
        let gate = DispatchSemaphore(value: 0)
        let context = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: a, title: "A")],
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                return FeedSyncFixtures.okResponse(hasMore: true, feeds: [
                    FeedSyncFixtures.updated(
                        a,
                        episodes: [
                            FeedSyncFixtures.episode(
                                guid: "stale",
                                enclosureURL: "https://unsub-hasmore.example/stale.mp3"
                            ),
                        ],
                        cursor: "cursor-stale",
                        hasMore: true
                    ),
                ]).gated(gate)
            }
        )
        defer { cleanup(context) }
        let task = Task { await context.client.performSync() }
        try await waitUntil { WireProtocol.apiRecords().count >= 1 }
        let oldSub = try #require(try await context.database.subscriptionRepository().get(byRSSFeedURL: a))
        try await context.database.subscriptionRepository().remove(oldSub)
        gate.signal()
        let outcome = await task.value
        #expect(!outcome.usedDirectFetch)
        #expect(WireProtocol.apiRecords().count == 1, "stale has_more source must not be re-requested")
        #expect(try await context.database.feedRepository().count() == 0)
        #expect(try await context.database.feedSyncStateRepository().listAll().isEmpty)
        #expect(try await context.database.subscriptionRepository().listAll().isEmpty)
        #expect(WireProtocol.rssRecords().isEmpty)
    }

    @Test("413 splits multi-source batches, and a single-source 413 terminates only that source")
    func payloadTooLargeSplitsAndSingleTerminates() async throws {
        let urls = (0..<3).map { "https://payload-\($0).example/feed.xml" }
        let context = try await makeContext(
            subscriptions: urls.enumerated().map { index, url in
                SubscriptionRow(rssFeedUrl: url, title: "Show \(index)")
            },
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                let requested = FeedSyncFixtures.requestFeedURLs(record)
                if requested.count > 1 {
                    return .text(
                        status: 413,
                        #"{"error":{"code":"PAYLOAD_TOO_LARGE","message":"too large"}}"#
                    )
                }
                guard let url = requested.first else { return .text(status: 500, "empty") }
                return FeedSyncFixtures.okResponse(feeds: [
                    FeedSyncFixtures.updated(
                        url,
                        channel: FeedSyncFixtures.channelWithTitle( "Channel \(url)"),
                        episodes: [
                            FeedSyncFixtures.episode(
                                guid: "g-\(url)",
                                enclosureURL: "\(url)/episode.mp3"
                            ),
                        ],
                        cursor: "cursor-\(url)"
                    ),
                ])
            }
        )
        defer { cleanup(context) }
        let outcome = await context.client.performSync()
        #expect(!outcome.usedDirectFetch)
        let records = WireProtocol.apiRecords()
        #expect(records.map { FeedSyncFixtures.requestFeedURLs($0).count } == [3, 1, 2, 1, 1])
        for url in urls {
            #expect(try await cursor(context, url) == "cursor-\(url)")
        }
        #expect(try await context.database.feedRepository().count() == 3)
        #expect(WireProtocol.rssRecords().isEmpty)

        // Single source 413 terminates that source; the queued peer succeeds.
        let a = "https://payload-single-a.example/feed.xml"
        let b = "https://payload-single-b.example/feed.xml"
        let singleContext = try await makeContext(
            subscriptions: [
                SubscriptionRow(rssFeedUrl: a, title: "A"),
                SubscriptionRow(rssFeedUrl: b, title: "B"),
            ],
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                let requested = FeedSyncFixtures.requestFeedURLs(record)
                if requested == [a] || requested.count > 1 {
                    return .text(
                        status: 413,
                        #"{"error":{"code":"PAYLOAD_TOO_LARGE","message":"too large"}}"#
                    )
                }
                return FeedSyncFixtures.okResponse(feeds: [
                    FeedSyncFixtures.updated(
                        b,
                        channel: FeedSyncFixtures.channelWithTitle( "Show B"),
                        episodes: [
                            FeedSyncFixtures.episode(
                                guid: "b-guid",
                                enclosureURL: "https://payload-single-b.example/ep.mp3"
                            ),
                        ],
                        cursor: "cursor-b"
                    ),
                ])
            }
        )
        defer { cleanup(singleContext) }
        let singleOutcome = await singleContext.client.performSync()
        #expect(!singleOutcome.usedDirectFetch)
        #expect(WireProtocol.apiRecords().map { FeedSyncFixtures.requestFeedURLs($0).count } == [2, 1, 1])
        #expect(try await cursor(singleContext, a) == "cursor-old")
        #expect(try await cursor(singleContext, b) == "cursor-b")
        #expect(try await singleContext.database.feedRepository().count() == 1)
        #expect(WireProtocol.rssRecords().isEmpty)
    }

    @Test("Manual refresh cancels old pending sleep but still schedules the new round's pending recheck")
    func manualRefreshSchedulesNewPendingRecheck() async throws {
        let a = "https://pending-manual.example/feed.xml"
        let apiCalls = Locked(0)
        let context = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: a, title: "A")],
            seedSyncStates: false,
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                let count = apiCalls.get() + 1
                apiCalls.set(count)
                let urls = FeedSyncFixtures.requestFeedURLs(record)
                if count <= 2 {
                    return FeedSyncFixtures.okResponse(feeds: urls.map(FeedSyncFixtures.pending))
                }
                return FeedSyncFixtures.okResponse(feeds: [
                    FeedSyncFixtures.updated(
                        a,
                        episodes: [
                            FeedSyncFixtures.episode(
                                guid: "manual-guid",
                                enclosureURL: "https://pending-manual.example/ep.mp3"
                            ),
                        ],
                        cursor: "manual-cursor"
                    ),
                ])
            }
        )
        defer { cleanup(context) }
        let sleepCalls = Locked(0)
        context.client.pendingRecheckSleep = { _ in
            let count = sleepCalls.get() + 1
            sleepCalls.set(count)
            if count == 1 {
                try await Task.sleep(nanoseconds: 100_000_000)
            }
        }
        _ = await context.client.performSync()
        try await waitUntil { sleepCalls.get() >= 1 }
        _ = await context.client.performSync()
        try await waitUntil { WireProtocol.apiRecords().count >= 3 }
        try await waitUntil { try await self.cursor(context, a) == "manual-cursor" }
        try await Task.sleep(for: .milliseconds(80))
        #expect(WireProtocol.apiRecords().count == 3)
        #expect(sleepCalls.get() >= 2)
        #expect(try await context.database.feedRepository().count() == 1)
        #expect(WireProtocol.rssRecords().isEmpty)
    }

    @Test("Pending recheck follows updated has_more and page_budget continuations in its bounded queue")
    func pendingRecheckFollowsContinuations() async throws {
        let a = "https://pending-cont-a.example/feed.xml"
        let b = "https://pending-cont-b.example/feed.xml"
        let apiCalls = Locked(0)
        let context = try await makeContext(
            subscriptions: [
                SubscriptionRow(rssFeedUrl: a, title: "A"),
                SubscriptionRow(rssFeedUrl: b, title: "B"),
            ],
            seedSyncStates: false,
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                let count = apiCalls.get() + 1
                apiCalls.set(count)
                if count == 1 {
                    return FeedSyncFixtures.okResponse(feeds: [
                        FeedSyncFixtures.pending(a),
                        FeedSyncFixtures.pending(b),
                    ])
                }
                if count == 2 {
                    return FeedSyncFixtures.okResponse(hasMore: true, feeds: [
                        FeedSyncFixtures.updated(
                            a,
                            channel: FeedSyncFixtures.channelWithTitle( "Show A"),
                            episodes: [],
                            cursor: "cursor-a1",
                            hasMore: true
                        ),
                        FeedSyncFixtures.deferred(b, reason: "page_budget"),
                    ])
                }
                if count == 3 {
                    return FeedSyncFixtures.okResponse(feeds: [
                        FeedSyncFixtures.updated(
                            a,
                            channel: FeedSyncFixtures.channelWithTitle( "Show A"),
                            episodes: [
                                FeedSyncFixtures.episode(
                                    guid: "a-guid",
                                    enclosureURL: "https://pending-cont-a.example/ep.mp3"
                                ),
                            ],
                            cursor: "cursor-a2"
                        ),
                        FeedSyncFixtures.updated(
                            b,
                            channel: FeedSyncFixtures.channelWithTitle( "Show B"),
                            episodes: [
                                FeedSyncFixtures.episode(
                                    guid: "b-guid",
                                    enclosureURL: "https://pending-cont-b.example/ep.mp3"
                                ),
                            ],
                            cursor: "cursor-b2"
                        ),
                    ])
                }
                Issue.record("unexpected request #\(count)")
                return .text(status: 500, "unexpected")
            }
        )
        defer { cleanup(context) }
        let delays = Locked<[TimeInterval]>([])
        context.client.pendingRecheckSleep = { delay in
            delays.update { $0 + [delay] }
        }
        _ = await context.client.performSync()
        try await waitUntil { WireProtocol.apiRecords().count >= 3 }
        try await waitUntil {
            let cursorA = try await self.cursor(context, a)
            let cursorB = try await self.cursor(context, b)
            return cursorA == "cursor-a2" && cursorB == "cursor-b2"
        }
        try await Task.sleep(for: .milliseconds(80))
        #expect(WireProtocol.apiRecords().count == 3)
        #expect(delays.get() == [2])
        let third = try #require(WireProtocol.apiRecords().last)
        #expect(FeedSyncFixtures.requestFeedURLs(third) == [a, b])
        let feedA = try #require(FeedSyncFixtures.requestFeed(third, url: a))
        #expect(feedA["sync_cursor"] as? String == "cursor-a1")
        let feedB = try #require(FeedSyncFixtures.requestFeed(third, url: b))
        #expect(feedB["sync_cursor"] is NSNull)
        #expect(try await context.database.feedRepository().count() == 2)
        #expect(WireProtocol.rssRecords().isEmpty)
    }

    @Test("Pending rechecks are sliced to at most 500 feeds per request")
    func pendingRecheckSlicing() async throws {
        let urls = (0..<501).map { "https://pending-slice-\($0).example/feed.xml" }
        let apiCalls = Locked(0)
        let context = try await makeContext(
            subscriptions: urls.enumerated().map { index, url in
                SubscriptionRow(rssFeedUrl: url, title: "Show \(index)")
            },
            seedSyncStates: false,
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                let count = apiCalls.get() + 1
                apiCalls.set(count)
                let requested = FeedSyncFixtures.requestFeedURLs(record)
                if count <= 2 {
                    return FeedSyncFixtures.okResponse(feeds: requested.map(FeedSyncFixtures.pending))
                }
                return FeedSyncFixtures.okResponse(feeds: requested.map(FeedSyncFixtures.unchanged))
            }
        )
        defer { cleanup(context) }
        context.client.pendingRecheckSleep = { _ in }
        _ = await context.client.performSync()
        try await waitUntil { WireProtocol.apiRecords().count >= 4 }
        try await Task.sleep(for: .milliseconds(80))
        let counts = WireProtocol.apiRecords().map { FeedSyncFixtures.requestFeedURLs($0).count }
        #expect(counts == [500, 1, 500, 1])
        #expect(WireProtocol.apiRecords().count == 4)
        #expect(WireProtocol.rssRecords().isEmpty)
    }

    @Test("Stopped rounds suppress accumulated pending rechecks")
    func stoppedRoundsSuppressPendingRechecks() async throws {
        for (label, failure) in [
            ("429", WireProtocol.Outcome.text(
                status: 429,
                #"{"error":{"code":"RATE_LIMITED","message":"Too many requests"}}"#,
                headers: ["Content-Type": "application/json", "Retry-After": "120"]
            )),
            ("401", WireProtocol.Outcome.text(
                status: 401,
                #"{"error":{"code":"UNAUTHORIZED","message":"Authentication required"}}"#
            )),
            ("409", WireProtocol.Outcome.text(
                status: 409,
                #"{"error":{"code":"ACCOUNT_DELETING","message":"Account deletion is in progress"}}"#
            )),
        ] {
            let p = "https://pending-stop-\(label)-p.example/feed.xml"
            let q = "https://pending-stop-\(label)-q.example/feed.xml"
            let apiCalls = Locked(0)
            let context = try await makeContext(
                subscriptions: [
                    SubscriptionRow(rssFeedUrl: p, title: "P"),
                    SubscriptionRow(rssFeedUrl: q, title: "Q"),
                ],
                seedSyncStates: false,
                handler: { record in
                    guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                    let count = apiCalls.get() + 1
                    apiCalls.set(count)
                    if count == 1 {
                        return FeedSyncFixtures.okResponse(hasMore: true, feeds: [
                            FeedSyncFixtures.pending(p),
                            FeedSyncFixtures.deferred(q, reason: "page_budget"),
                        ])
                    }
                    return failure
                }
            )
            defer { cleanup(context) }
            let delays = Locked<[TimeInterval]>([])
            context.client.pendingRecheckSleep = { delay in
                delays.update { $0 + [delay] }
            }
            let outcome = await context.client.performSync()
            try await Task.sleep(for: .milliseconds(60))
            #expect(outcome.responseReceived, "\(label): page 1 succeeded")
            #expect(!outcome.usedDirectFetch, "\(label): no fallback direct")
            let expectedRecords = label == "401" ? 3 : 2
            #expect(WireProtocol.apiRecords().count == expectedRecords, "\(label)")
            #expect(delays.get().isEmpty, "\(label): accumulated pending not rescheduled")
            #expect(WireProtocol.rssRecords().isEmpty, "\(label)")
        }
    }

    @Test("Pending recheck transport failures do not count toward the main breaker")
    func pendingRecheckFailureDoesNotOpenBreaker() async throws {
        let a = "https://pending-failure.example/feed.xml"
        let calls = Locked(0)
        let context = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: a, title: "A")],
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                let count = calls.get() + 1
                calls.set(count)
                if count == 1 {
                    return FeedSyncFixtures.okResponse(feeds: [FeedSyncFixtures.pending(a)])
                }
                if count == 2 {
                    return .failure(.notConnectedToInternet)
                }
                return FeedSyncFixtures.okResponse(feeds: [FeedSyncFixtures.unchanged(a)])
            }
        )
        defer { cleanup(context) }
        context.client.pendingRecheckSleep = { _ in }
        _ = await context.client.performSync()
        try await waitUntil { calls.get() >= 2 }
        try await Task.sleep(for: .milliseconds(60))
        #expect(WireProtocol.rssRecords().isEmpty)

        let next = await context.client.performSync()
        #expect(next.responseReceived)
        #expect(!next.usedDirectFetch)
        #expect(calls.get() == 3, "breaker closed: the next round still calls the API")
        #expect(WireProtocol.rssRecords().isEmpty)
        #expect(try await cursor(context, a) == "cursor-old")
    }

    @Test("Pending recheck receiving 429 plus Retry-After issues no further requests during the window")
    func pendingRecheckRetryAfterStopsRetries() async throws {
        let a = "https://pending-retry-after.example/feed.xml"
        let calls = Locked(0)
        let context = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: a, title: "A")],
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                let count = calls.get() + 1
                calls.set(count)
                if count == 1 {
                    return FeedSyncFixtures.okResponse(feeds: [FeedSyncFixtures.pending(a)])
                }
                return .text(
                    status: 429,
                    #"{"error":{"code":"RATE_LIMITED","message":"Too many requests"}}"#,
                    headers: ["Content-Type": "application/json", "Retry-After": "120"]
                )
            }
        )
        defer { cleanup(context) }
        let delays = Locked<[TimeInterval]>([])
        context.client.pendingRecheckSleep = { delay in
            delays.update { $0 + [delay] }
        }
        _ = await context.client.performSync()
        try await waitUntil { calls.get() >= 2 }
        try await Task.sleep(for: .milliseconds(80))
        #expect(calls.get() == 2)
        #expect(delays.get() == [2])
        #expect(WireProtocol.rssRecords().isEmpty)
        #expect(try await cursor(context, a) == "cursor-old")

        // Still inside the Retry-After window: another full round makes no API request.
        _ = await context.client.performSync()
        #expect(calls.get() == 2)
        #expect(WireProtocol.rssRecords().isEmpty)
    }

    @Test("Huge Retry-After values clamp safely without overflow or direct fallback")
    func hugeRetryAfterClampsSafely() async throws {
        let a = "https://huge-retry.example/feed.xml"
        let apiCalls = Locked(0)
        let context = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: a, title: "A")],
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                let count = apiCalls.get() + 1
                apiCalls.set(count)
                if count == 1 {
                    return .text(
                        status: 429,
                        #"{"error":{"code":"RATE_LIMITED","message":"Too many requests"}}"#,
                        headers: ["Content-Type": "application/json", "Retry-After": "9223372036854775807"]
                    )
                }
                return FeedSyncFixtures.okResponse(feeds: [FeedSyncFixtures.unchanged(a)])
            }
        )
        defer { cleanup(context) }
        let first = await context.client.performSync()
        #expect(!first.usedDirectFetch)
        #expect(!first.responseReceived)
        #expect(WireProtocol.apiRecords().count == 1)
        #expect(APIClient.decodeV2Error(
            status: 429, body: Data(), retryAfterHeader: "9223372036854775807"
        ).retryAfterSeconds == 86_400)

        let second = await context.client.performSync()
        #expect(!second.usedDirectFetch)
        #expect(WireProtocol.apiRecords().count == 1, "clamped Retry-After is still respected")
        #expect(WireProtocol.rssRecords().isEmpty)

        context.clock.advance(86_401)
        let third = await context.client.performSync()
        #expect(third.responseReceived)
        #expect(!third.usedDirectFetch)
        #expect(WireProtocol.apiRecords().count == 2)
        #expect(WireProtocol.rssRecords().isEmpty)
    }

    // MARK: - Cancellation, background & circuit breaker classification

    @Test("Background and task cancellation invalidate in-flight local boundary saves")
    func backgroundAndCancellationPreventDirectWrites() async throws {
        let a = "http://localhost:8080/background-direct/feed.xml"

        // Background invalidates the round before the direct transaction commits.
        let backgroundContext = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: a, title: "A")],
            handler: { record in
                if record.isFeedSyncAPI {
                    Issue.record("local boundary address must skip the sync API")
                    return .text(status: 500, "unexpected")
                }
                return FeedSyncFixtures.rssOutcome()
            }
        )
        defer { cleanup(backgroundContext) }
        backgroundContext.client.afterDirectSavePrecheckHookForTesting = {
            backgroundContext.client.handleApplicationDidEnterBackground()
        }
        let backgroundOutcome = await backgroundContext.client.performSync()
        #expect(!backgroundOutcome.changed)
        #expect(try await backgroundContext.database.feedRepository().count() == 0)
        #expect(try await cursor(backgroundContext, a) == "cursor-old")
        #expect(try await backgroundContext.database.subscriptionRepository().get(byRSSFeedURL: a)?.title == "A")

        // Cancelling the task during the direct HTTP fetch stops before save.
        let gate = DispatchSemaphore(value: 0)
        let cancelContext = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: a, title: "A")],
            signedIn: false,
            handler: { record in
                if record.isFeedSyncAPI { return .text(status: 500, "no api") }
                return FeedSyncFixtures.rssOutcome().gated(gate)
            }
        )
        defer { cleanup(cancelContext) }
        let task = Task { await cancelContext.client.performSync() }
        try await waitUntil { WireProtocol.rssRecords().count >= 1 }
        task.cancel()
        gate.signal()
        _ = await task.value
        #expect(try await cancelContext.database.feedRepository().count() == 0)
        #expect(try await cursor(cancelContext, a) == "cursor-old")
        #expect(try await cancelContext.database.subscriptionRepository().get(byRSSFeedURL: a)?.title == "A")
    }

    @Test("Pending recheck receiving public direct_only never fetches RSS and keeps cursor")
    func pendingRecheckPublicDirectOnlyNeverDirectFetches() async throws {
        let a = "https://new-refresh-direct.example/feed.xml"
        let apiCalls = Locked(0)
        let context = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: a, title: "A")],
            handler: { record in
                if record.isFeedSyncAPI {
                    let count = apiCalls.get() + 1
                    apiCalls.set(count)
                    if count == 1 {
                        return FeedSyncFixtures.okResponse(feeds: [FeedSyncFixtures.pending(a)])
                    }
                    if count == 2 {
                        return FeedSyncFixtures.okResponse(feeds: [
                            FeedSyncFixtures.directOnly(a, reason: "blocked_upstream"),
                        ])
                    }
                    return FeedSyncFixtures.okResponse(feeds: [FeedSyncFixtures.unchanged(a)])
                }
                return FeedSyncFixtures.rssOutcome()
            }
        )
        defer { cleanup(context) }
        context.client.pendingRecheckSleep = { _ in }
        _ = await context.client.performSync()
        try await waitUntil { WireProtocol.apiRecords().count >= 2 }
        try await Task.sleep(for: .milliseconds(100))
        #expect(WireProtocol.rssRecords().isEmpty)
        #expect(try await context.database.feedRepository().count() == 0)
        #expect(try await cursor(context, a) == "cursor-old")
        let second = await context.client.performSync()
        #expect(second.responseReceived)
        #expect(WireProtocol.rssRecords().isEmpty)
        #expect(try await context.database.subscriptionRepository().get(byRSSFeedURL: a)?.title == "A")
    }

    @Test("Token errors and cancelled transport never open the availability breaker")
    func tokenAndCancellationErrorsDoNotOpenCircuit() async throws {
        // Three token-provider failures followed by a normal round.
        let a = "https://token-error.example/feed.xml"
        let tokenFailing = Locked(true)
        let apiCount = Locked(0)
        let tokenContext = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: a, title: "A")],
            seedSyncStates: false,
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                apiCount.update { $0 + 1 }
                return FeedSyncFixtures.okResponse(feeds: [FeedSyncFixtures.unchanged(a)])
            },
            pinnedProvider: { _, _, _ in
                if tokenFailing.get() { throw URLError(.timedOut) }
                return "token-ok"
            }
        )
        defer { cleanup(tokenContext) }
        for _ in 0..<3 {
            let outcome = await tokenContext.client.performSync()
            #expect(!outcome.usedDirectFetch)
            #expect(outcome.responseReceived, "missing token falls back to anonymous public sync")
            #expect(!outcome.failed)
        }
        #expect(apiCount.get() == 3)
        #expect(WireProtocol.rssRecords().isEmpty)
        #expect(WireProtocol.apiRecords().allSatisfy { $0.token == nil && $0.headers["Authorization"] == nil })
        tokenFailing.set(false)
        let tokenRecovered = await tokenContext.client.performSync()
        #expect(tokenRecovered.responseReceived)
        #expect(!tokenRecovered.usedDirectFetch)
        #expect(apiCount.get() == 4)
        #expect(WireProtocol.apiRecords().last?.token == "token-ok")
        #expect(WireProtocol.rssRecords().isEmpty)

        // Three cancelled transport failures followed by a normal round.
        let b = "https://cancelled-transport.example/feed.xml"
        let calls = Locked(0)
        let cancelContext = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: b, title: "B")],
            handler: { record in
                guard record.isFeedSyncAPI else { return FeedSyncFixtures.rssOutcome() }
                let count = calls.get() + 1
                calls.set(count)
                if count <= 3 { return .failure(.cancelled) }
                return FeedSyncFixtures.okResponse(feeds: [FeedSyncFixtures.unchanged(b)])
            }
        )
        defer { cleanup(cancelContext) }
        for _ in 0..<3 {
            let outcome = await cancelContext.client.performSync()
            #expect(!outcome.usedDirectFetch)
            #expect(!outcome.responseReceived)
            #expect(try await cursor(cancelContext, b) == "cursor-old")
        }
        #expect(calls.get() == 3)
        #expect(WireProtocol.rssRecords().isEmpty)
        let recovered = await cancelContext.client.performSync()
        #expect(recovered.responseReceived)
        #expect(!recovered.usedDirectFetch)
        #expect(calls.get() == 4)
        #expect(WireProtocol.rssRecords().isEmpty)
    }

    // MARK: - Inbox UI integration

    private func makeInboxPage(
        _ context: Context
    ) async throws -> (page: InboxPageViewController, collection: UICollectionView, window: UIWindow) {
        let paths = ApplicationPaths(
            documents: context.directory, applicationSupport: context.directory,
            temporary: context.directory, caches: context.directory
        )
        let settings = AppSettings.defaults(localeIdentifier: "en_US")
        let api = APIClient(client: HTTPClient(), tokenProvider: { nil })
        let cache = EpisodeCacheStore(
            meta: CacheMetaDatabase(queue: nil), directory: context.directory, maxObjects: { 10 }
        )
        let playback = PlaybackService(
            engine: AVPlayerEngine(), cache: cache,
            store: DatabasePlaybackStore(database: context.database),
            settings: settings, session: AudioSessionController(),
            nowPlaying: NowPlayingController(artworkProvider: NowPlayingArtworkProvider(
                coverMeta: CacheMetaDatabase(queue: nil), coverDirectory: context.directory,
                fetchImage: { _ in nil }
            ))
        )
        let subtitles = SubtitlePollController(api: api, subtitles: context.database.subtitleRepository())
        let uiContext = UIContext(
            database: context.database, api: api, paths: paths, playback: playback,
            cacheStore: cache, sleepTimer: SleepTimerController(), subtitles: subtitles,
            translations: TranslationPollController(
                api: api, translations: context.database.translationRepository(),
                subtitles: context.database.subtitleRepository(),
                targetLanguage: { "en" }, subtitleStatuses: { [:] }
            ),
            settingsBox: SettingsBox(settings), auth: context.auth,
            purchases: RevenueCatController(), feedSync: context.client
        )
        let page = InboxPageViewController(context: uiContext)
        let scene = try #require(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.windowLevel = .alert + 1
        window.rootViewController = page
        page.loadViewIfNeeded()
        window.isHidden = false
        window.layoutIfNeeded()
        let collection = try #require(page.view.subviews.compactMap { $0 as? UICollectionView }.first)
        return (page, collection, window)
    }

    @Test("Tab0 re-tap joins a running silent round and keeps its control active")
    func retapJoinsRunningSilentRound() async throws {
        let gate = DispatchSemaphore(value: 0)
        let feedURL = "https://feeds.example.test/show.xml"
        let context = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: feedURL, title: "Show")],
            handler: { record in
                if record.isFeedSyncAPI {
                    return FeedSyncFixtures.okResponse(
                        feeds: [FeedSyncFixtures.unchanged(feedURL)]
                    ).gated(gate)
                }
                return FeedSyncFixtures.rssOutcome()
            }
        )
        defer { cleanup(context) }
        let host = try await makeInboxPage(context)
        defer {
            host.window.isHidden = true
            host.window.rootViewController = nil
        }
        try await waitUntil { WireProtocol.apiRecords().count >= 1 }
        let refresh = try #require(host.collection.refreshControl)
        #expect(!refresh.isRefreshing)

        host.collection.contentOffset = CGPoint(x: 0, y: -host.collection.adjustedContentInset.top)
        host.page.tabZeroReTapped()
        #expect(refresh.isRefreshing)
        try await Task.sleep(for: .milliseconds(120))
        #expect(refresh.isRefreshing)

        gate.signal()
        try await waitUntil { !refresh.isRefreshing }
        #expect(WireProtocol.apiRecords().count == 1)
    }

    @Test("Pull joins a running silent round and keeps its control active")
    func pullJoinsRunningSilentRound() async throws {
        let gate = DispatchSemaphore(value: 0)
        let feedURL = "https://feeds.example.test/show.xml"
        let context = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: feedURL, title: "Show")],
            handler: { record in
                if record.isFeedSyncAPI {
                    return FeedSyncFixtures.okResponse(
                        feeds: [FeedSyncFixtures.unchanged(feedURL)]
                    ).gated(gate)
                }
                return FeedSyncFixtures.rssOutcome()
            }
        )
        defer { cleanup(context) }
        let host = try await makeInboxPage(context)
        defer {
            host.window.isHidden = true
            host.window.rootViewController = nil
        }
        try await waitUntil { WireProtocol.apiRecords().count >= 1 }
        let refresh = try #require(host.collection.refreshControl)
        refresh.beginRefreshing()
        refresh.sendActions(for: .valueChanged)
        #expect(refresh.isRefreshing)
        try await Task.sleep(for: .milliseconds(120))
        #expect(refresh.isRefreshing)

        gate.signal()
        try await waitUntil { !refresh.isRefreshing }
        #expect(WireProtocol.apiRecords().count == 1)
    }

    @Test("Backend failure keeps cached Inbox rows visible with Retry; retry clears the banner")
    func inboxBackendFailureShowsLocalCacheAndRetry() async throws {
        let feedURL = "https://feeds.example.test/inbox-failure.xml"
        let apiCalls = Locked(0)
        let handler: @Sendable (WireProtocol.Recorded) -> WireProtocol.Outcome = { record in
            guard record.isFeedSyncAPI else {
                Issue.record("Inbox failure must not fetch public RSS")
                return FeedSyncFixtures.rssOutcome()
            }
            let count = apiCalls.get() + 1
            apiCalls.set(count)
            if count == 1 { return .text(status: 503, "backend down") }
            return FeedSyncFixtures.okResponse(feeds: [FeedSyncFixtures.unchanged(feedURL)])
        }
        let context = try await makeContext(
            subscriptions: [SubscriptionRow(rssFeedUrl: feedURL, title: "Show")],
            seedSyncStates: false,
            handler: handler
        )
        defer { cleanup(context) }
        try await context.database.feedRepository().insertMany([
            FeedEpisodeRow(
                title: "Saved Episode",
                description: "Saved description",
                enclosureUrl: "https://feeds.example.test/saved.mp3",
                pubDate: 1_700_000_000_000,
                rssFeedUrl: feedURL
            ),
        ])
        let host = try await makeInboxPage(context)
        defer {
            host.window.isHidden = true
            host.window.rootViewController = nil
        }
        // Wait for the settled failure header, not just the internal retry
        // flag: the status and Retry action update only after the refresh's
        // reload finishes and isRefreshing clears.
        try await waitUntil {
            guard let retry = Self.inboxRetryButton(in: host.page.view),
                  let status = Self.headerStatusLabel(in: host.page.view)
            else { return false }
            return !retry.isHidden && retry.isEnabled && status.text == "Couldn't update"
        }
        let retry = try #require(Self.inboxRetryButton(in: host.page.view))
        #expect(!retry.isHidden)
        let status = try #require(Self.headerStatusLabel(in: host.page.view))
        #expect(status.text == "Couldn't update")
        try await waitUntil {
            Self.descendant(in: host.page.view) { view in
                (view as? UILabel)?.text == "Saved Episode"
            } != nil
        }
        #expect(try await context.database.feedRepository().listAll().map(\.title) == ["Saved Episode"])
        #expect(WireProtocol.rssRecords().isEmpty)

        let refresh = try #require(host.collection.refreshControl)
        retry.sendActions(for: .touchUpInside)
        try await waitUntil {
            WireProtocol.apiRecords().count >= 2
                && !refresh.isRefreshing
                && !host.page.syncNeedsRetry
                && Self.headerStatusLabel(in: host.page.view)?.text != "Couldn't update"
                && (Self.inboxRetryButton(in: host.page.view)?.isHidden ?? true)
        }
        #expect(try await context.database.feedRepository().listAll().map(\.title) == ["Saved Episode"])
        #expect(WireProtocol.rssRecords().isEmpty)
        #expect(
            Self.descendant(in: host.page.view) {
                ($0 as? UIButton)?.accessibilityIdentifier == "inbox-retry"
            } as? UIButton == nil
                || Self.descendant(in: host.page.view) {
                    ($0 as? UIButton)?.accessibilityIdentifier == "inbox-retry"
                }?.isHidden == true
        )
    }

    private static func descendant(in root: UIView, matching: (UIView) -> Bool) -> UIView? {
        if matching(root) { return root }
        for child in root.subviews {
            if let found = descendant(in: child, matching: matching) { return found }
        }
        return nil
    }

    private static func inboxRetryButton(in root: UIView) -> UIButton? {
        descendant(in: root) {
            ($0 as? UIButton)?.accessibilityIdentifier == "inbox-retry"
        } as? UIButton
    }

    private static func headerStatusLabel(in root: UIView) -> UILabel? {
        descendant(in: root) {
            ($0 as? UILabel)?.accessibilityIdentifier == "header-status"
        } as? UILabel
    }

    @Test("Will-enter-foreground is silent and passes the 60-second throttle")
    func foregroundTriggerThrottle() {
        #expect(InboxRefreshTrigger.willEnterForeground.passesAutoThrottle)
        #expect(!InboxRefreshTrigger.willEnterForeground.revealsRefreshControl)
        let clock = ManualClock()
        let gate = InboxRefreshGate(now: { clock.now })
        #expect(gate.permits(.firstAppear))
        clock.advance(30)
        #expect(!gate.permits(.willEnterForeground))
        clock.advance(30)
        #expect(gate.permits(.willEnterForeground))
    }
}
