import Foundation
import Testing
import UIKit
import AnycastKit
@testable import Anycast

@Suite(.serialized)
@MainActor
struct FeedPoolFetcherTests {

    final class RecordingFallback: PodcastFetchProviding, @unchecked Sendable {
        private let lock = NSLock()
        private func locked<T>(_ body: () -> T) -> T { lock.withLock(body) }
        private var storedRequested: [[String]] = []
        private var storedFlags: [Bool] = []
        private var dataByURL: [String: PodcastImportData]
        var poolIDToInject: (String, String)?

        init(feeds: [PodcastImportData] = []) {
            self.dataByURL = Dictionary(uniqueKeysWithValues: feeds.compactMap { feed in
                feed.subscription.rssFeedUrl.map { ($0, feed) }
            })
        }

        var requested: [[String]] { locked { storedRequested } }
        var onlyFirstEpisodeFlags: [Bool] { locked { storedFlags } }

        func fetchPodcasts(
            urls: [String],
            onlyFirstEpisode: Bool,
            onBatch: (@Sendable (Int, Int, [PodcastImportData?]) -> Void)?
        ) async -> [PodcastImportData] {
            let (source, inject) = locked { () -> ([String: PodcastImportData], (String, String)?) in
                storedRequested.append(urls)
                storedFlags.append(onlyFirstEpisode)
                return (dataByURL, poolIDToInject)
            }
            var collected: [PodcastImportData] = []
            var start = 0
            while start < urls.count {
                let end = min(start + 8, urls.count)
                let chunk = Array(urls[start..<end])
                let rows: [PodcastImportData?] = chunk.map { url in
                    guard var data = source[url] else { return nil }
                    if let inject {
                        data.feedId = inject.0
                        data.syncCursor = inject.1
                    }
                    return data
                }
                onBatch?(start, urls.count, rows)
                collected.append(contentsOf: rows.compactMap { $0 })
                start = end
            }
            return collected
        }
    }

    private func directPodcast(url: String, title: String) -> PodcastImportData {
        var subscription = SubscriptionRow(rssFeedUrl: url, title: title, description: "d")
        subscription.lastUpdated = 1_765_022_400_000
        let episode = FeedEpisodeRow(
            title: "\(title) Episode",
            enclosureUrl: "\(url)/ep.mp3",
            pubDate: 1_765_022_400_000,
            rssFeedUrl: url
        )
        return PodcastImportData(subscription: subscription, feedEpisodes: [episode])
    }

    private func makeEnvironment(enabled: Bool = true, signedIn: Bool = true) -> (
        api: APIClient, auth: AuthController, flags: FeatureFlags, defaults: UserDefaults, suite: String
    ) {
        let auth = AuthController()
        if signedIn { auth.setCurrentUID("uid-a") }
        let (flags, defaults, suite) = FeedPoolTestSupport.makeFlags(enabled: enabled)
        let api = FeedPoolTestSupport.makeAPI(auth: auth)
        return (api, auth, flags, defaults, suite)
    }

    private func entry(_ index: Int) -> OPMLParser.Entry {
        OPMLParser.Entry(title: "Show \(index)", xmlURL: "https://show\(index).example/feed.xml")
    }

    @Test("45 OPML addresses use preview batches of at most 20 and at most 2 in flight")
    func batchesAndConcurrency() async throws {
        let env = makeEnvironment()
        defer { env.defaults.removePersistentDomain(forName: env.suite) }
        FeedPoolWire.reset { record in
            guard record.path == "/api/v2/feeds/preview" else { return .text(404, "no") }
            let body = try! JSONSerialization.jsonObject(with: record.body) as! [String: Any]
            let urls = body["urls"] as! [String]
            return .response(body: FeedPoolTestSupport.previewResponse(
                urls.enumerated().map { index, url in
                    FeedPoolTestSupport.previewOK(url: url, feedId: "feed-\(url)")
                }
            )).delayed(0.03)
        }
        let fallback = RecordingFallback()
        let fetcher = FeedPoolFetcher(
            api: env.api, auth: env.auth, featureFlags: env.flags,
            fallbackFetcher: fallback
        )
        let urls = (0..<45).map { entry($0).xmlURL }
        nonisolated final class ProgressLog: @unchecked Sendable {
            private let lock = NSLock()
            private var entries: [(Int, Int)] = []
            func append(_ entry: (Int, Int)) { lock.withLock { entries.append(entry) } }
            var values: [(Int, Int)] { lock.withLock { entries } }
        }
        let progress = ProgressLog()
        let results = await fetcher.fetchPodcasts(urls: urls, onlyFirstEpisode: true) { start, total, rows in
            progress.append((start, rows.count))
            #expect(total == 45)
        }
        #expect(results.count == 45)
        #expect(results.map(\.subscription.rssFeedUrl) == urls)
        #expect(results.allSatisfy { $0.feedId != nil && $0.syncCursor == "cursor-preview" })
        let previewRecords = FeedPoolWire.records().filter { $0.path == "/api/v2/feeds/preview" }
        let batchSizes = previewRecords.map { record -> Int in
            let body = try! JSONSerialization.jsonObject(with: record.body) as! [String: Any]
            return (body["urls"] as! [String]).count
        }.sorted()
        #expect(batchSizes == [5, 20, 20])
        #expect(FeedPoolWire.peakActive() <= 2)
        #expect(progress.values.map(\.0) == [0, 20, 40])
        #expect(fallback.requested.isEmpty)
    }

    @Test("Every non-ok preview status and transport/disabled failure falls back to direct RSS")
    func fallbackForAllStatuses() async throws {
        let env = makeEnvironment()
        defer { env.defaults.removePersistentDomain(forName: env.suite) }
        let statuses = ["pending", "unreachable", "not_a_feed", "blocked", "limited"]
        let urls: [String] = statuses.enumerated().map { index, _ in
            "https://fallback\(index).example/feed.xml"
        }
        let okURL = "https://ok.example/feed.xml"
        let allURLs = [okURL] + urls
        FeedPoolWire.reset { record in
            let body = try! JSONSerialization.jsonObject(with: record.body) as! [String: Any]
            let requested = body["urls"] as! [String]
            let answers = requested.map { url -> [String: Any] in
                if url == okURL { return FeedPoolTestSupport.previewOK(url: url) }
                let index = urls.firstIndex(of: url)!
                return FeedPoolTestSupport.previewAnswer(url: url, status: statuses[index])
            }
            return .response(body: FeedPoolTestSupport.previewResponse(answers))
        }
        let fallback = RecordingFallback(feeds: allURLs.map { directPodcast(url: $0, title: "Direct") })
        fallback.poolIDToInject = ("stale-feed", "stale-cursor")
        let fetcher = FeedPoolFetcher(
            api: env.api, auth: env.auth, featureFlags: env.flags,
            fallbackFetcher: fallback
        )
        let results = await fetcher.fetchPodcasts(urls: allURLs, onlyFirstEpisode: true)
        #expect(results.count == allURLs.count)
        #expect(fallback.requested == [urls])
        #expect(fallback.onlyFirstEpisodeFlags == [true])
        let ok = try #require(results.first { $0.subscription.rssFeedUrl == okURL })
        #expect(ok.feedId == "feed-1")
        #expect(ok.syncCursor == "cursor-preview")
        for url in urls {
            let direct = try #require(results.first { $0.subscription.rssFeedUrl == url })
            #expect(direct.feedId == nil)
            #expect(direct.syncCursor == nil)
        }

        // HTTP 503 and a top-level disabled answer both fall back to RSS.
        for outcome in [
            FeedPoolWire.Outcome.text(503, "unavailable"),
            .response(body: Data(#"{"status":"disabled","retry_after_ms":60000}"#.utf8)),
        ] {
            FeedPoolWire.reset { _ in outcome }
            let fallback2 = RecordingFallback(feeds: [directPodcast(url: allURLs[0], title: "Direct")])
            let fetcher2 = FeedPoolFetcher(
                api: env.api, auth: env.auth, featureFlags: env.flags,
                fallbackFetcher: fallback2
            )
            let got = await fetcher2.fetchPodcasts(urls: [allURLs[0]], onlyFirstEpisode: true)
            #expect(got.count == 1)
            #expect(got.first?.feedId == nil)
            #expect(fallback2.requested == [[allURLs[0]]])
        }
    }

    @Test("Feature flag off or signed out makes zero preview requests and uses direct RSS")
    func gateOff() async throws {
        for (enabled, signedIn) in [(false, true), (true, false)] {
            let env = makeEnvironment(enabled: enabled, signedIn: signedIn)
            defer { env.defaults.removePersistentDomain(forName: env.suite) }
            FeedPoolWire.reset { _ in .text(500, "must not be called") }
            let fallback = RecordingFallback(feeds: [directPodcast(url: "https://a.example/f", title: "A")])
            let fetcher = FeedPoolFetcher(
                api: env.api, auth: env.auth, featureFlags: env.flags,
                fallbackFetcher: fallback
            )
            let got = await fetcher.fetchPodcasts(urls: ["https://a.example/f"], onlyFirstEpisode: true)
            #expect(got.count == 1)
            #expect(FeedPoolWire.apiRecords().isEmpty)
            #expect(fallback.requested == [["https://a.example/f"]])
        }
    }

    @Test("Import reports only entries that neither preview nor direct RSS could serve")
    func mixedImportFailures() async throws {
        let box = try await FeedPoolTestSupport.makeContext()
        defer { box.close() }
        let entries = (0..<4).map(entry)
        let urls = entries.map(\.xmlURL)
        FeedPoolWire.reset { record in
            guard record.path == "/api/v2/feeds/preview" else { return .text(404, "unexpected") }
            return .response(body: FeedPoolTestSupport.previewResponse([
                FeedPoolTestSupport.previewAnswer(url: urls[0], status: "pending"),
                FeedPoolTestSupport.previewOK(url: urls[1]),
                FeedPoolTestSupport.previewAnswer(url: urls[2], status: "blocked"),
                FeedPoolTestSupport.previewAnswer(url: urls[3], status: "unreachable"),
            ]))
        }
        let direct = RecordingFallback(feeds: [directPodcast(url: urls[2], title: "Recovered")])
        let importer = PodcastImporter(
            database: box.context.database,
            fetcher: FeedPoolFetcher(context: box.context, fallbackFetcher: direct)
        )
        let outcome = await importer.run(entries)
        #expect(!outcome.cancelled && !outcome.writeFailed)
        #expect(direct.requested.flatMap { $0 }.sorted() == [urls[0], urls[2], urls[3]])
        #expect(outcome.imported.compactMap(\.rssFeedUrl).sorted() == [urls[1], urls[2]])
        #expect(outcome.failedEntries.sorted { $0.xmlURL < $1.xmlURL } == [entries[0], entries[3]])
    }

    @Test("A missing token sends no preview or episode requests and never prompts for login",
          arguments: [false, true])
    func missingTokenUsesDirectRSS(signedIn: Bool) async throws {
        // Also exercise a still-present UID whose token cannot be obtained.
        let calls = FeedPoolLocked(0)
        let api = APIClient(
            client: HTTPClient(protocolClasses: [FeedPoolWire.self]),
            tokenProvider: { calls.update { $0 + 1 }; return nil },
            pinnedTokenProvider: { _, _, _ in calls.update { $0 + 1 }; return nil }
        )
        let box = try await FeedPoolTestSupport.makeContext(signedIn: signedIn, apiOverride: api)
        defer { box.close() }
        try await checkDirectPaths(box)
        if signedIn { #expect(calls.get() > 0, "exercise the nil token rather than just a missing UID") }
    }

    @Test("A missing preview key leaves import, show Follow and unresolved paste on direct RSS")
    func missingPreviewKeyUsesDirectRSS() async throws {
        let box = try await FeedPoolTestSupport.makeContext()
        defer { box.close() }
        box.flags.replace(["feed_pool_sync": true])
        #expect(box.defaults.dictionary(forKey: FeatureFlags.storageKey)?["feed_pool_preview"] == nil)
        try await checkDirectPaths(box)
    }

    private func checkDirectPaths(_ box: FeedPoolContextBox) async throws {
        let prompts = FeedPoolLocked(0)
        box.auth.onAuthRequired = { prompts.update { $0 + 1 } }
        let imported = entry(1)
        let show = "https://show.example/show.xml"
        let paste = "https://paste.example/paste.xml"
        let feeds = [imported.xmlURL, show, paste]
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/discovery/resolve" { return .text(503, "unavailable") }
            guard record.method == "GET", feeds.contains(record.url.absoluteString) else {
                return .text(404, "unexpected")
            }
            return .response(body: FeedPoolTestSupport.rssXML(
                title: record.path, episodes: [("Direct episode", "https://cdn.example\(record.path).mp3")]
            ))
        }
        let db = box.context.database
        let outcome = await PodcastImporter(database: db, context: box.context).run([imported])
        #expect(outcome.imported.compactMap(\.rssFeedUrl) == [imported.xmlURL])
        let store = ChannelSessionStore()
        let model = store.entry(context: box.context, rssFeedURL: show).model
        await model.prepare()
        #expect(model.episodes.map(\.title) == ["Direct episode"])
        let followed = await model.subscribe()
        #expect(followed)
        #expect(try await db.subscriptionRepository().get(byRSSFeedURL: show) != nil)
        #expect(try await db.feedSyncStateRepository().listAll().isEmpty)

        let page = SearchFeedAddressViewController(context: box.context)
        page.loadViewIfNeeded()
        page.load(address: paste)
        for _ in 0..<100 where page.phase == .loading {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard case .loaded(let data) = page.phase else {
            Issue.record("The pasted address should load from RSS when resolve is unavailable")
            return
        }
        #expect(data.subscription.rssFeedUrl == paste)
        #expect(data.feedId == nil)
        let records = FeedPoolWire.records()
        #expect(records.filter { $0.path == "/api/v2/discovery/resolve" }.count == 1)
        #expect(FeedPoolWire.apiRecords().isEmpty)
        #expect(records.filter { $0.method == "GET" }.map(\.url.absoluteString).sorted() == feeds.sorted())
        #expect(prompts.get() == 0)
    }

    @Test("OPML import commits pool episode, subscription and sync state once; sync cursor bumps lifecycle")
    func importAtomicPoolWrites() async throws {
        let env = makeEnvironment()
        let (database, dbURL) = try await FeedPoolTestSupport.makeDatabase()
        defer {
            env.defaults.removePersistentDomain(forName: env.suite)
            try? database.queue.close()
            try? FileManager.default.removeItem(at: dbURL)
        }
        let url = "https://show.example/feed.xml"
        FeedPoolWire.reset { record in
            .response(body: FeedPoolTestSupport.previewResponse([
                FeedPoolTestSupport.previewOK(url: url, feedId: "feed-abc", syncCursor: "cursor-abc"),
            ]))
        }
        let fallback = RecordingFallback()
        let fetcher = FeedPoolFetcher(
            api: env.api, auth: env.auth, featureFlags: env.flags,
            fallbackFetcher: fallback
        )
        let importer = PodcastImporter(database: database, fetcher: fetcher)
        let tokenBefore = database.feedRepository().lifecycleToken(forRSSFeedURL: url)
        let outcome = await importer.run([OPMLParser.Entry(title: "Show", xmlURL: url)])
        #expect(outcome.imported.count == 1)
        #expect(outcome.addedEpisodeCount == 1)
        #expect(outcome.failures.isEmpty)
        #expect(!outcome.writeFailed)
        let episodes = try await database.feedRepository().list(byRSSFeedURL: url)
        #expect(episodes.count == 1)
        #expect(episodes.first?.enclosureUrl == "https://cdn.example.test/ep1.mp3")
        let state = try #require(await database.feedSyncStateRepository().get(rssFeedURL: url))
        #expect(state.feedId == "feed-abc")
        #expect(state.syncCursor == "cursor-abc")
        #expect(database.feedRepository().lifecycleToken(forRSSFeedURL: url) > tokenBefore)
        #expect(fallback.requested.isEmpty)
    }

    @Test("Direct fallback import writes no sync state; pool follow without newest writes subscription and sync state only")
    func directAndNullNewestImport() async throws {
        let env = makeEnvironment()
        let (database, dbURL) = try await FeedPoolTestSupport.makeDatabase()
        defer {
            env.defaults.removePersistentDomain(forName: env.suite)
            try? database.queue.close()
            try? FileManager.default.removeItem(at: dbURL)
        }
        let directURL = "https://direct.example/feed.xml"
        FeedPoolWire.reset { record in
            .response(body: FeedPoolTestSupport.previewResponse([
                FeedPoolTestSupport.previewAnswer(url: directURL, status: "pending"),
            ]))
        }
        let fallback = RecordingFallback(feeds: [directPodcast(url: directURL, title: "Direct")])
        let fetcher = FeedPoolFetcher(
            api: env.api, auth: env.auth, featureFlags: env.flags,
            fallbackFetcher: fallback
        )
        let importer = PodcastImporter(database: database, fetcher: fetcher)
        let outcome = await importer.run([OPMLParser.Entry(title: "Direct", xmlURL: directURL)])
        #expect(outcome.imported.count == 1)
        #expect(outcome.addedEpisodeCount == 1)
        #expect(try await database.feedSyncStateRepository().get(rssFeedURL: directURL) == nil)
        #expect(try await database.feedRepository().list(byRSSFeedURL: directURL).count == 1)

        let nullURL = "https://empty-newest.example/feed.xml"
        FeedPoolWire.reset { _ in
            .response(body: FeedPoolTestSupport.previewResponse([
                FeedPoolTestSupport.previewOK(
                    url: nullURL, feedId: "feed-null", newest: nil, syncCursor: "cursor-null"
                ),
            ]))
        }
        let outcome2 = await importer.run([OPMLParser.Entry(title: "Empty", xmlURL: nullURL)])
        #expect(outcome2.imported.count == 1)
        #expect(outcome2.addedEpisodeCount == 0)
        #expect(try await database.feedRepository().list(byRSSFeedURL: nullURL).isEmpty)
        #expect(try await database.feedSubscription(url: nullURL) != nil)
        let state2 = try #require(await database.feedSyncStateRepository().get(rssFeedURL: nullURL))
        #expect(state2.feedId == "feed-null")
        #expect(state2.syncCursor == "cursor-null")
    }


    @Test("Paste address default flow follows pool preview and writes sync state; pending answer falls back to RSS")
    func pasteAddressPoolAndPending() async throws {
        let box = try await FeedPoolTestSupport.makeContext(enabled: true)
        defer { box.close() }
        let address = "https://paste.example/feed.xml"
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/discovery/resolve" { return .text(503, "unavailable") }
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(
                        url: address, feedId: "feed-paste", syncCursor: "cursor-paste"
                    ),
                ]))
            }
            return .response(body: FeedPoolTestSupport.rssXML(
                title: "Direct Paste",
                episodes: [("Direct Ep", "https://direct.example/ep.mp3")]
            ))
        }
        let page = SearchFeedAddressViewController(context: box.context)
        page.loadViewIfNeeded()
        page.load(address: address)
        for _ in 0..<100 where page.phase == .loading {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard case .loaded(let loaded) = page.phase else {
            Issue.record("expected loaded pool preview")
            return
        }
        #expect(loaded.feedId == "feed-paste")
        #expect(loaded.syncCursor == "cursor-paste")
        #expect(loaded.subscription.title == "Parity Show")
        let follow = Self.button("search-feed-follow", in: page.view)
        follow?.sendActions(for: .touchUpInside)
        for _ in 0..<100 {
            if (try? await box.context.database.feedSyncStateRepository().get(rssFeedURL: address)) != nil {
                break
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        let state = try #require(
            await box.context.database.feedSyncStateRepository().get(rssFeedURL: address)
        )
        #expect(state.feedId == "feed-paste")
        #expect(state.syncCursor == "cursor-paste")
        #expect(try await box.context.database.feedRepository().list(byRSSFeedURL: address).count == 1)
        #expect(try await box.context.database.subscriptionRepository().get(byRSSFeedURL: address) != nil)

        #expect(FeedPoolWire.records().filter { $0.path == "/api/v2/discovery/resolve" }.count == 1)
        #expect(FeedPoolWire.apiRecords().map(\.path) == ["/api/v2/feeds/preview"])
        #expect(!FeedPoolWire.records().contains { $0.url.absoluteString == address })

        let pendingAddress = "https://pending-paste.example/feed.xml"
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/discovery/resolve" { return .text(503, "unavailable") }
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewAnswer(url: pendingAddress, status: "pending"),
                ]))
            }
            return .response(body: FeedPoolTestSupport.rssXML(
                title: "Direct Paste",
                episodes: [("Direct Ep", "https://direct.example/ep.mp3")]
            ))
        }
        let page2 = SearchFeedAddressViewController(context: box.context)
        page2.loadViewIfNeeded()
        page2.load(address: pendingAddress)
        for _ in 0..<100 where page2.phase == .loading {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard case .loaded = page2.phase else {
            Issue.record("expected direct fallback loaded")
            return
        }
        #expect(FeedPoolWire.records().filter { $0.path == "/api/v2/discovery/resolve" }.count == 1)
        #expect(FeedPoolWire.apiRecords().map(\.path) == ["/api/v2/feeds/preview"])
        let direct = FeedPoolWire.records().filter { $0.url.absoluteString == pendingAddress }
        #expect(direct.map(\.method) == ["GET"])
    }

    @Test("Paste Follow captures its load snapshot and is skipped after an account switch and new load")
    func pasteFollowStaleSnapshotSkipped() async throws {
        let box = try await FeedPoolTestSupport.makeContext(enabled: true)
        defer { box.close() }
        let addressA = "https://snapshot-a.example/feed.xml"
        let addressB = "https://snapshot-b.example/feed.xml"
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(
                        url: addressA, feedId: "feed-a", syncCursor: "cursor-a"
                    ),
                ]))
            }
            return .text(500, "unexpected")
        }
        let page = SearchFeedAddressViewController(context: box.context)
        page.loadViewIfNeeded()
        page.load(address: addressA)
        for _ in 0..<100 where page.phase == .loading {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard case .loaded = page.phase else {
            Issue.record("expected loaded A")
            return
        }
        let follow = try #require(Self.button("search-feed-follow", in: page.view))
        follow.sendActions(for: .touchUpInside)
        #expect(page.isFollowing)

        // Before the Follow task starts running, switch to B and start a new
        // load; A's captured snapshot/load token is now stale.
        box.auth.setCurrentUID("uid-b")
        box.flags.replace(["feed_pool_preview": true])
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(
                        url: addressB, feedId: "feed-b", syncCursor: "cursor-b"
                    ),
                ]))
            }
            return .text(500, "unexpected")
        }
        page.load(address: addressB)
        for _ in 0..<100 where page.phase == .loading {
            try? await Task.sleep(for: .milliseconds(20))
        }
        try? await Task.sleep(for: .milliseconds(150))
        guard case .loaded(let loadedB) = page.phase else {
            Issue.record("expected loaded B")
            return
        }
        #expect(loadedB.feedId == "feed-b")
        #expect(!page.isFollowing)
        #expect(try await box.context.database.subscriptionRepository().listAll().isEmpty)
        #expect(await (try? box.context.database.feedRepository().count()) == 0)
        #expect(try await box.context.database.feedSyncStateRepository().listAll().isEmpty)
        #expect(FeedPoolWire.records().filter { !$0.path.hasPrefix("/api/v2/feeds/") && $0.path != "/api/v2/discovery/resolve" }.isEmpty)
    }

    @Test("Paste Follow load token rejects an old follow after the same account starts a new load")
    func pasteFollowStaleLoadTokenSkipped() async throws {
        let box = try await FeedPoolTestSupport.makeContext(enabled: true)
        defer { box.close() }
        let addressA = "https://token-a.example/feed.xml"
        let addressB = "https://token-b.example/feed.xml"
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(
                        url: addressA, feedId: "feed-a", syncCursor: "cursor-a"
                    ),
                ]))
            }
            return .text(500, "unexpected")
        }
        let page = SearchFeedAddressViewController(context: box.context)
        page.loadViewIfNeeded()
        page.load(address: addressA)
        for _ in 0..<100 where page.phase == .loading {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard case .loaded = page.phase else {
            Issue.record("expected loaded A")
            return
        }
        Self.button("search-feed-follow", in: page.view)?.sendActions(for: .touchUpInside)
        #expect(page.isFollowing)
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(
                        url: addressB, feedId: "feed-b", syncCursor: "cursor-b"
                    ),
                ]))
            }
            return .text(500, "unexpected")
        }
        page.load(address: addressB)
        for _ in 0..<100 where page.phase == .loading {
            try? await Task.sleep(for: .milliseconds(20))
        }
        try? await Task.sleep(for: .milliseconds(150))
        guard case .loaded(let loadedB) = page.phase else {
            Issue.record("expected loaded B")
            return
        }
        #expect(loadedB.feedId == "feed-b")
        #expect(!page.isFollowing)
        #expect(try await box.context.database.subscriptionRepository().listAll().isEmpty)
        #expect(await (try? box.context.database.feedRepository().count()) == 0)
        #expect(try await box.context.database.feedSyncStateRepository().listAll().isEmpty)
        #expect(FeedPoolWire.records().filter { !$0.path.hasPrefix("/api/v2/feeds/") && $0.path != "/api/v2/discovery/resolve" }.isEmpty)
    }

    @Test("Paste preview result is rejected when the preview flag turns off before Follow")
    func pastePreviewFlagOffRejectsPoolFollow() async throws {
        let box = try await FeedPoolTestSupport.makeContext(enabled: true)
        defer { box.close() }
        let address = "https://flag-off-paste.example/feed.xml"
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(
                        url: address, feedId: "feed-stale", syncCursor: "cursor-stale"
                    ),
                ]))
            }
            return .text(500, "unexpected direct or page request")
        }
        let page = SearchFeedAddressViewController(context: box.context)
        page.loadViewIfNeeded()
        page.load(address: address)
        for _ in 0..<100 where page.phase == .loading {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard case .loaded = page.phase else {
            Issue.record("expected loaded preview result")
            return
        }
        box.flags.replace(["feed_pool_preview": false])
        Self.button("search-feed-follow", in: page.view)?.sendActions(for: .touchUpInside)
        try? await Task.sleep(for: .milliseconds(150))
        #expect(!page.isFollowing)
        #expect(try await box.context.database.subscriptionRepository().listAll().isEmpty)
        #expect(await (try? box.context.database.feedRepository().count()) == 0)
        #expect(try await box.context.database.feedSyncStateRepository().listAll().isEmpty)
        #expect(FeedPoolWire.records().filter { !$0.path.hasPrefix("/api/v2/feeds/") && $0.path != "/api/v2/discovery/resolve" }.isEmpty,
                "no direct RSS retry when rejecting the stale pool result")
    }

    private static func button(_ identifier: String, in view: UIView) -> UIButton? {
        if let button = view as? UIButton, button.accessibilityIdentifier == identifier { return button }
        for subview in view.subviews {
            if let found = button(identifier, in: subview) { return found }
        }
        return nil
    }


    private func expectMismatchFallback(
        request: [String],
        answers: [String],
        sourceLocation: SourceLocation = #_sourceLocation
    ) async throws {
        let env = makeEnvironment()
        defer { env.defaults.removePersistentDomain(forName: env.suite) }
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse(
                    answers.map { FeedPoolTestSupport.previewOK(url: $0) }
                ))
            }
            return .text(500, "unexpected")
        }
        let fallback = RecordingFallback(
            feeds: request.map { directPodcast(url: $0, title: "Direct") }
        )
        let fetcher = FeedPoolFetcher(
            api: env.api, auth: env.auth, featureFlags: env.flags,
            fallbackFetcher: fallback
        )
        let results = await fetcher.fetchPodcasts(urls: request, onlyFirstEpisode: true)
        #expect(results.count == request.count, sourceLocation: sourceLocation)
        #expect(
            results.allSatisfy { $0.feedId == nil && $0.syncCursor == nil },
            sourceLocation: sourceLocation
        )
        #expect(fallback.requested == [request], sourceLocation: sourceLocation)
        #expect(
            FeedPoolWire.records().filter { $0.path == "/api/v2/feeds/preview" }.count == 1,
            sourceLocation: sourceLocation
        )
    }

    @Test("Batch preview reordered answer URLs fall back to direct RSS")
    func previewReorderedMismatchFallback() async throws {
        let a = "https://a.example/feed.xml"
        let b = "https://b.example/feed.xml"
        try await expectMismatchFallback(request: [a, b], answers: [b, a])
    }

    @Test("Batch preview duplicate answer URL falls back to direct RSS")
    func previewDuplicateMismatchFallback() async throws {
        let a = "https://a.example/feed.xml"
        let b = "https://b.example/feed.xml"
        try await expectMismatchFallback(request: [a, b], answers: [a, a])
    }

    @Test("Single preview wrong answer URL falls back to direct RSS")
    func previewSingleWrongURLFallback() async throws {
        let a = "https://a.example/feed.xml"
        let wrong = "https://wrong.example/feed.xml"
        try await expectMismatchFallback(request: [a], answers: [wrong])
    }

    @Test("Preview 401 performs exactly one POST, never refreshes, and falls back without a login sheet")
    func preview401SinglePost() async throws {
        let auth = AuthController()
        auth.setCurrentUID("uid-a")
        let authRequired = FeedPoolLocked(0)
        auth.onAuthRequired = { authRequired.update { $0 + 1 } }
        let (flags, defaults, suite) = FeedPoolTestSupport.makeFlags(enabled: true)
        defer { defaults.removePersistentDomain(forName: suite) }
        let pinnedCalls = FeedPoolLocked<[(uid: String, generation: UInt64, force: Bool)]>([])
        let refreshCalls = FeedPoolLocked(0)
        let initialGeneration = auth.authGeneration
        let api = APIClient(
            client: HTTPClient(protocolClasses: [FeedPoolWire.self]),
            tokenProvider: { "legacy-token" },
            forceRefreshTokenProvider: {
                refreshCalls.update { $0 + 1 }
                return "legacy-refreshed"
            },
            pinnedTokenProvider: { uid, generation, force in
                pinnedCalls.update { $0 + [(uid, generation, force)] }
                return force ? "refreshed-token" : "initial-token"
            },
            pinnedGenerationProvider: { initialGeneration }
        )
        let url = "https://a.example/feed.xml"
        let unauthorized = #"{"error":{"code":"UNAUTHORIZED","message":"Authentication required","retryable":false}}"#
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .text(401, unauthorized)
            }
            return .response(body: FeedPoolTestSupport.rssXML(
                title: "Direct 401",
                episodes: [("Direct Ep", "https://direct.example/ep.mp3")]
            ))
        }
        let fetcher = FeedPoolFetcher(
            api: api, auth: auth, featureFlags: flags
        )
        let results = await fetcher.fetchPodcasts(urls: [url], onlyFirstEpisode: true)
        #expect(results.count == 1)
        #expect(results.first?.feedId == nil)
        #expect(results.first?.syncCursor == nil)
        let previewRecords = FeedPoolWire.records().filter { $0.path == "/api/v2/feeds/preview" }
        #expect(previewRecords.count == 1)
        #expect(previewRecords.first?.method == "POST")
        #expect(previewRecords.first?.token == "initial-token")
        #expect(pinnedCalls.get().count == 1)
        #expect(pinnedCalls.get().first?.force == false)
        #expect(refreshCalls.get() == 0)
        #expect(authRequired.get() == 0)
        #expect(FeedPoolWire.records().filter { $0.path != "/api/v2/feeds/preview" }.count == 1)
    }

    @Test("Import mid-switch stops further preview batches and writes nothing")
    func importMidSwitchBlocked() async throws {
        let env = makeEnvironment()
        let (database, dbURL) = try await FeedPoolTestSupport.makeDatabase()
        defer {
            env.defaults.removePersistentDomain(forName: env.suite)
            try? database.queue.close()
            try? FileManager.default.removeItem(at: dbURL)
        }
        let gate = DispatchSemaphore(value: 0)
        FeedPoolWire.reset { record in
            guard record.path == "/api/v2/feeds/preview" else { return .text(500, "rss") }
            let body = try! JSONSerialization.jsonObject(with: record.body) as! [String: Any]
            let urls = body["urls"] as! [String]
            return .response(body: FeedPoolTestSupport.previewResponse(
                urls.map { FeedPoolTestSupport.previewOK(url: $0) }
            )).gated(gate)
        }
        let fallback = RecordingFallback()
        let fetcher = FeedPoolFetcher(
            api: env.api, auth: env.auth, featureFlags: env.flags,
            fallbackFetcher: fallback
        )
        let importer = PodcastImporter(
            database: database, auth: env.auth, fetcher: fetcher
        )
        let entries = (0..<45).map { entry($0) }
        let task = Task { await importer.run(entries) }
        for _ in 0..<200 {
            if FeedPoolWire.records().filter({ $0.path == "/api/v2/feeds/preview" }).count == 2 {
                break
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(FeedPoolWire.records().filter { $0.path == "/api/v2/feeds/preview" }.count == 2)
        env.auth.setCurrentUID("uid-b")
        gate.signal()
        gate.signal()
        let outcome = await task.value
        #expect(outcome.imported.isEmpty)
        #expect(outcome.addedEpisodeCount == 0)
        #expect(FeedPoolWire.records().filter { $0.path == "/api/v2/feeds/preview" }.count == 2)
        #expect(fallback.requested.isEmpty)
        #expect(try await database.subscriptionRepository().listAll().isEmpty)
        #expect(await (try? database.feedRepository().count()) == 0)
        #expect(try await database.feedSyncStateRepository().listAll().isEmpty)
    }

    @Test("Existing subscription/import entries are skipped; new ids and orphan cursors are safe")
    func existingSkipsIdsAndOrphans() async throws {
        let env = makeEnvironment()
        let (database, dbURL) = try await FeedPoolTestSupport.makeDatabase()
        defer {
            env.defaults.removePersistentDomain(forName: env.suite)
            try? database.queue.close()
            try? FileManager.default.removeItem(at: dbURL)
        }
        let repo = database.feedRepository()
        let subRepo = database.subscriptionRepository()
        let stateRepo = database.feedSyncStateRepository()
        let existingURL = "https://existing.example/feed.xml"
        let existingSub = SubscriptionRow(
            rssFeedUrl: existingURL, title: "Existing", description: "keep",
            lastUpdated: 100
        )
        try await subRepo.addMany([existingSub])
        try await stateRepo.upsert(FeedSyncStateRow(
            rssFeedUrl: existingURL, feedId: "old-feed", syncCursor: "old-cursor", syncedAt: 1
        ))
        let existingEpisode = FeedEpisodeRow(
            title: "Old Episode", enclosureUrl: "https://existing.example/old.mp3",
            pubDate: 90, rssFeedUrl: existingURL
        )
        try await repo.insertMany([existingEpisode])

        let incoming = FeedEpisodeMapping.poolImportData(
            rssFeedUrl: existingURL,
            feedId: "new-feed",
            syncCursor: "new-cursor",
            channel: FeedSyncChannel(
                title: "Changed", description: "new", imageUrl: "https://img.example/new.jpg",
                link: "https://new.example", categories: ["Cat"], author: "A", email: "E"
            ),
            newestEpisode: FeedPoolEpisode(
                guid: "new-guid", enclosureUrl: "https://existing.example/new.mp3",
                title: "New Episode", description: "new", durationMs: 1000, pubDateMs: 999
            ),
            nowEpochMilliseconds: 999
        )
        let importResult = try await repo.applyImport([incoming])
        #expect(importResult.subscriptions.isEmpty)
        #expect(importResult.addedEpisodeCount == 0)
        let afterImport = try #require(try await subRepo.get(byRSSFeedURL: existingURL))
        #expect(afterImport.title == "Existing")
        #expect(afterImport.description == "keep")
        #expect(afterImport.lastUpdated == 100)
        let oldState = try #require(try await stateRepo.get(rssFeedURL: existingURL))
        #expect(oldState.feedId == "old-feed")
        #expect(oldState.syncCursor == "old-cursor")
        let episodesAfter = try await repo.list(byRSSFeedURL: existingURL)
        #expect(episodesAfter.map(\.title) == ["Old Episode"])
        let followExisting = try await repo.applyFollow(
            subscription: incoming.subscription,
            newestEpisode: incoming.feedEpisodes.first,
            syncState: FeedSyncStateRow(
                rssFeedUrl: existingURL, feedId: "new-feed", syncCursor: "new-cursor", syncedAt: 999
            )
        )
        #expect(!followExisting)
        #expect(try await repo.list(byRSSFeedURL: existingURL).map(\.title) == ["Old Episode"])
        #expect(try await stateRepo.get(rssFeedURL: existingURL)?.syncCursor == "old-cursor")

        // A seed row id used by another subscription must not replace it.
        let cURL = "https://c.example/feed.xml"
        try await subRepo.addMany([SubscriptionRow(
            rssFeedUrl: cURL, title: "C", lastUpdated: 1
        )])
        let cRow = try #require(try await subRepo.get(byRSSFeedURL: cURL))
        let bURL = "https://b.example/feed.xml"
        var candidate = SubscriptionRow(
            id: cRow.id, rssFeedUrl: bURL, title: "B", lastUpdated: 2
        )
        candidate.id = cRow.id
        let followedNew = try await repo.applyFollow(
            subscription: candidate,
            newestEpisode: FeedEpisodeRow(
                title: "B Ep", enclosureUrl: "https://b.example/1.mp3",
                pubDate: 2, rssFeedUrl: bURL
            )
        )
        #expect(followedNew)
        let allSubs = try await subRepo.listAll()
        #expect(Set(allSubs.compactMap(\.rssFeedUrl)) == [cURL, existingURL, bURL])
        #expect(try await subRepo.get(byRSSFeedURL: cURL)?.title == "C")

        // Orphan cursor for a newly followed direct URL is removed.
        let directURL = "https://direct-orphan.example/feed.xml"
        try await stateRepo.upsert(FeedSyncStateRow(
            rssFeedUrl: directURL, feedId: "orphan", syncCursor: "orphan", syncedAt: 1
        ))
        _ = try await repo.applyFollow(
            subscription: SubscriptionRow(rssFeedUrl: directURL, title: "Direct"),
            newestEpisode: nil,
            syncState: nil
        )
        #expect(try await stateRepo.get(rssFeedURL: directURL) == nil)

        // K13 same-title replacement still removes the old row and cursor.
        let oldTitleURL = "https://same-old.example/feed.xml"
        let newTitleURL = "https://same-new.example/feed.xml"
        try await subRepo.addMany([SubscriptionRow(
            rssFeedUrl: oldTitleURL, title: "Same Title", lastUpdated: 1
        )])
        try await stateRepo.upsert(FeedSyncStateRow(
            rssFeedUrl: oldTitleURL, feedId: "old", syncCursor: "old", syncedAt: 1
        ))
        _ = try await repo.applyFollow(
            subscription: SubscriptionRow(rssFeedUrl: newTitleURL, title: "Same Title"),
            newestEpisode: nil,
            syncState: FeedSyncStateRow(
                rssFeedUrl: newTitleURL, feedId: "new", syncCursor: "new", syncedAt: 2
            )
        )
        #expect(try await subRepo.get(byRSSFeedURL: oldTitleURL) == nil)
        #expect(try await subRepo.get(byRSSFeedURL: newTitleURL) != nil)
        #expect(try await stateRepo.get(rssFeedURL: oldTitleURL) == nil)
        #expect(try await stateRepo.get(rssFeedURL: newTitleURL)?.syncCursor == "new")
    }

    @Test("OPML import reports only actually inserted shows and preserves existing rows")
    func importSkipsExistingOutcome() async throws {
        let env = makeEnvironment()
        let (database, dbURL) = try await FeedPoolTestSupport.makeDatabase()
        defer {
            env.defaults.removePersistentDomain(forName: env.suite)
            try? database.queue.close()
            try? FileManager.default.removeItem(at: dbURL)
        }
        let existingURL = "https://existing-opml.example/feed.xml"
        let newURL = "https://new-opml.example/feed.xml"
        try await database.subscriptionRepository().addMany([SubscriptionRow(
            rssFeedUrl: existingURL, title: "Existing OPML", lastUpdated: 100
        )])
        try await database.feedSyncStateRepository().upsert(FeedSyncStateRow(
            rssFeedUrl: existingURL, feedId: "old-feed", syncCursor: "old-cursor", syncedAt: 1
        ))
        FeedPoolWire.reset { record in
            guard record.path == "/api/v2/feeds/preview" else { return .text(500, "rss") }
            let body = try! JSONSerialization.jsonObject(with: record.body) as! [String: Any]
            let urls = body["urls"] as! [String]
            return .response(body: FeedPoolTestSupport.previewResponse(
                urls.map { url in
                    FeedPoolTestSupport.previewOK(
                        url: url,
                        feedId: url == existingURL ? "new-feed" : "feed-new",
                        channel: FeedPoolTestSupport.channel(
                            title: url == existingURL ? "Existing Pool New" : "New"
                        ),
                        newest: FeedPoolTestSupport.episode(
                            guid: "guid-\(url)",
                            enclosureUrl: "\(url)/new.mp3",
                            title: "New Ep",
                            pubDateMs: 200
                        ),
                        syncCursor: url == existingURL ? "new-cursor" : "cursor-new"
                    )
                }
            ))
        }
        let fallback = RecordingFallback()
        let fetcher = FeedPoolFetcher(
            api: env.api, auth: env.auth, featureFlags: env.flags,
            fallbackFetcher: fallback
        )
        let importer = PodcastImporter(database: database, fetcher: fetcher)
        let outcome = await importer.run([
            OPMLParser.Entry(title: "Existing", xmlURL: existingURL),
            OPMLParser.Entry(title: "New", xmlURL: newURL),
        ])
        #expect(outcome.imported.map(\.title) == ["New"])
        #expect(outcome.addedEpisodeCount == 1)
        #expect(outcome.failures.isEmpty)
        #expect(!outcome.writeFailed && !outcome.cancelled)
        let existingSub = try #require(
            try await database.subscriptionRepository().get(byRSSFeedURL: existingURL)
        )
        #expect(existingSub.title == "Existing OPML")
        #expect(existingSub.lastUpdated == 100)
        let existingState = try #require(
            await database.feedSyncStateRepository().get(rssFeedURL: existingURL)
        )
        #expect(existingState.feedId == "old-feed")
        #expect(existingState.syncCursor == "old-cursor")
        #expect(try await database.feedRepository().list(byRSSFeedURL: existingURL).isEmpty)
        #expect(try await database.feedRepository().list(byRSSFeedURL: newURL).count == 1)
        let newState = try #require(
            await database.feedSyncStateRepository().get(rssFeedURL: newURL)
        )
        #expect(newState.feedId == "feed-new")
        #expect(newState.syncCursor == "cursor-new")
    }

    @Test("Paste load discards a gated pool result after an account switch")
    func pasteLoadIdentitySwitchDiscards() async throws {
        let box = try await FeedPoolTestSupport.makeContext(enabled: true)
        defer { box.close() }
        let address = "https://switch-load.example/feed.xml"
        let gate = DispatchSemaphore(value: 0)
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: address),
                ])).gated(gate)
            }
            return .text(500, "unexpected")
        }
        let page = SearchFeedAddressViewController(context: box.context)
        page.loadViewIfNeeded()
        page.load(address: address)
        for _ in 0..<200 {
            if FeedPoolWire.apiRecords().count == 1 { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        box.auth.setCurrentUID("uid-b")
        gate.signal()
        for _ in 0..<200 where page.phase == .loading {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(page.phase == .notAFeed)
        #expect(FeedPoolWire.records().filter { !$0.path.hasPrefix("/api/v2/feeds/") && $0.path != "/api/v2/discovery/resolve" }.isEmpty)
        #expect(try await box.context.database.subscriptionRepository().listAll().isEmpty)
        #expect(try await box.context.database.feedSyncStateRepository().listAll().isEmpty)
    }

    @Test("Paste follow rejects stale identity before any database write")
    func pasteFollowStaleIdentityBlocked() async throws {
        let box = try await FeedPoolTestSupport.makeContext(enabled: true)
        defer { box.close() }
        let address = "https://stale-paste.example/feed.xml"
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: address),
                ]))
            }
            return .text(500, "unexpected")
        }
        let page = SearchFeedAddressViewController(context: box.context)
        page.loadViewIfNeeded()
        page.load(address: address)
        for _ in 0..<100 where page.phase == .loading {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard case .loaded = page.phase else {
            Issue.record("expected loaded paste result")
            return
        }
        box.auth.setCurrentUID("uid-b")
        Self.button("search-feed-follow", in: page.view)?.sendActions(for: .touchUpInside)
        try? await Task.sleep(for: .milliseconds(150))
        #expect(try await box.context.database.subscriptionRepository().get(byRSSFeedURL: address) == nil)
        #expect(try await box.context.database.feedSyncStateRepository().listAll().isEmpty)
        #expect(await (try? box.context.database.feedRepository().count()) == 0)
        #expect(!page.isFollowing)
    }

    @Test("A failed episode, subscription or sync-state write rolls back both pool Follow and import",
          arguments: ["feedEpisode", "subscription", "feedSyncState"])
    func atomicRollback(table: String) async throws {
        let env = makeEnvironment()
        let (database, dbURL) = try await FeedPoolTestSupport.makeDatabase()
        defer {
            env.defaults.removePersistentDomain(forName: env.suite)
            try? database.queue.close()
            try? FileManager.default.removeItem(at: dbURL)
        }
        let url = "https://rollback.example/feed.xml"
        try await database.queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_pool_insert BEFORE INSERT ON \(table)
                BEGIN SELECT RAISE(ABORT, 'injected'); END;
            """)
        }
        let mapped = FeedEpisodeMapping.poolImportData(
            rssFeedUrl: url,
            feedId: "feed-1",
            syncCursor: "cursor-1",
            channel: FeedSyncChannel(
                title: "Show", description: "D", imageUrl: "", link: "",
                categories: [], author: "A", email: "E"
            ),
            newestEpisode: FeedPoolEpisode(
                guid: "g", enclosureUrl: "https://cdn.example/ep.mp3",
                title: "Ep", description: "D", durationMs: 1000, pubDateMs: 1000
            ),
            nowEpochMilliseconds: 500
        )
        await #expect(throws: (any Error).self) {
            try await database.feedRepository().applyImport([mapped])
        }
        #expect(try await database.subscriptionRepository().listAll().isEmpty)
        #expect(await (try? database.feedRepository().count()) == 0)
        #expect(try await database.feedSyncStateRepository().listAll().isEmpty)

        await #expect(throws: (any Error).self) {
            _ = try await database.feedRepository().applyFollow(
                subscription: mapped.subscription,
                newestEpisode: mapped.feedEpisodes.first,
                syncState: FeedSyncStateRow(
                    rssFeedUrl: url, feedId: "feed-1", syncCursor: "cursor-1", syncedAt: 1
                )
            )
        }
        #expect(try await database.subscriptionRepository().listAll().isEmpty)
        #expect(await (try? database.feedRepository().count()) == 0)
        #expect(try await database.feedSyncStateRepository().listAll().isEmpty)
    }
}

private extension AppDatabase {
    func feedSubscription(url: String) async throws -> SubscriptionRow? {
        try await subscriptionRepository().get(byRSSFeedURL: url)
    }
}
