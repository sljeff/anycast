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

    private func makeEnvironment(signedIn: Bool = true) -> (
        api: APIClient, auth: AuthController, suite: String
    ) {
        let auth = AuthController()
        if signedIn { auth.setCurrentUID("uid-a") }
        let suite = "feed-pool-fetcher-\(UUID().uuidString)"
        let api = FeedPoolTestSupport.makeAPI(auth: auth)
        return (api, auth, suite)
    }

    private func entry(_ index: Int) -> OPMLParser.Entry {
        OPMLParser.Entry(title: "Show \(index)", xmlURL: "https://show\(index).example/feed.xml")
    }

    @Test("45 OPML addresses use sequential preview batches of at most 4")
    func batchesAndConcurrency() async throws {
        let env = makeEnvironment()
        defer { UserDefaults.standard.removePersistentDomain(forName: env.suite) }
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
            api: env.api, auth: env.auth,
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
        #expect(batchSizes == [1] + Array(repeating: 4, count: 11))
        #expect(FeedPoolWire.peakActive() <= 1)
        #expect(progress.values.map(\.0) == stride(from: 0, to: 45, by: 4).map { $0 })
        #expect(fallback.requested.isEmpty)
    }

    @Test("First signed-in batch run previews directly without a sync round")
    func firstSignedInRunPreviewsWithoutSync() async throws {
        let env = makeEnvironment()
        defer { UserDefaults.standard.removePersistentDomain(forName: env.suite) }
        let url = "https://first.example/feed.xml"
        FeedPoolWire.reset { record in
            guard record.path == "/api/v2/feeds/preview" else { return .text(404, "unexpected") }
            return .response(body: FeedPoolTestSupport.previewResponse([
                FeedPoolTestSupport.previewOK(
                    url: url, feedId: "feed-first", syncCursor: "cursor-first"
                ),
            ]))
        }
        let fetcher = FeedPoolFetcher(
            api: env.api, auth: env.auth, fallbackFetcher: RecordingFallback()
        )
        let got = await fetcher.fetchPodcasts(urls: [url], onlyFirstEpisode: true)
        #expect(got.count == 1)
        #expect(got.first?.feedId == "feed-first")
        #expect(got.first?.syncCursor == "cursor-first")
        #expect(FeedPoolWire.records().map(\.path) == ["/api/v2/feeds/preview"])
        #expect(!FeedPoolWire.records().contains { $0.path == "/api/v2/feeds/sync" })
    }

    @Test("Non-ok preview statuses, transport errors and malformed payloads never fetch public RSS")
    func nonOkStatusesNeverFallbackDirect() async throws {
        let env = makeEnvironment()
        defer { UserDefaults.standard.removePersistentDomain(forName: env.suite) }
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
            api: env.api, auth: env.auth,
            fallbackFetcher: fallback
        )
        let results = await fetcher.fetchPodcasts(urls: allURLs, onlyFirstEpisode: true)
        #expect(results.count == 1)
        #expect(fallback.requested.isEmpty)
        let ok = try #require(results.first)
        #expect(ok.subscription.rssFeedUrl == okURL)
        #expect(ok.feedId == "feed-1")
        #expect(ok.syncCursor == "cursor-preview")
        #expect(FeedPoolWire.records().filter { $0.path != "/api/v2/feeds/preview" }.isEmpty)

        // HTTP 503 and a malformed payload both fail without RSS.
        for outcome in [
            FeedPoolWire.Outcome.text(503, "unavailable"),
            .text(200, "not-json"),
        ] {
            FeedPoolWire.reset { _ in outcome }
            let fallback2 = RecordingFallback(feeds: [directPodcast(url: allURLs[0], title: "Direct")])
            let fetcher2 = FeedPoolFetcher(
                api: env.api, auth: env.auth,
                fallbackFetcher: fallback2
            )
            let got = await fetcher2.fetchPodcasts(urls: [allURLs[0]], onlyFirstEpisode: true)
            #expect(got.isEmpty)
            #expect(fallback2.requested.isEmpty)
            #expect(FeedPoolWire.records().allSatisfy { $0.path == "/api/v2/feeds/preview" })
        }
    }

    @Test("Blocked single preview reports restricted access without fetching public RSS")
    func blockedSinglePreviewNeverFetchesRSS() async throws {
        let env = makeEnvironment(signedIn: false)
        defer { UserDefaults.standard.removePersistentDomain(forName: env.suite) }
        let url = "https://restricted.example/feed.xml"
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewAnswer(url: url, status: "blocked"),
                ]))
            }
            Issue.record("public restricted address must not fetch RSS directly")
            return .text(500, "unexpected")
        }
        let fallback = RecordingFallback(feeds: [directPodcast(url: url, title: "Direct")])
        let fetcher = FeedPoolFetcher(api: env.api, auth: env.auth, fallbackFetcher: fallback)
        let outcome = await fetcher.fetchPodcastOutcome(url: url)
        #expect(outcome == .accessRestricted)
        #expect(fallback.requested.isEmpty)
        let records = FeedPoolWire.records()
        #expect(records.count == 1)
        #expect(records.first?.token == nil)
        #expect(records.first?.headers["Authorization"] == nil)
    }

    @Test("Signed-out public import/paste use anonymous preview with no Authorization and zero RSS")
    func signedOutUsesAnonymousPreview() async throws {
        let env = makeEnvironment(signedIn: false)
        defer { UserDefaults.standard.removePersistentDomain(forName: env.suite) }
        let url = "https://a.example/feed.xml"
        FeedPoolWire.reset { record in
            #expect(record.token == nil)
            #expect(record.headers["Authorization"] == nil)
            if record.path == "/api/v2/feeds/preview" {
                let body = try! JSONSerialization.jsonObject(with: record.body) as! [String: Any]
                let urls = body["urls"] as! [String]
                return .response(body: FeedPoolTestSupport.previewResponse(
                    urls.map { FeedPoolTestSupport.previewOK(url: $0) }
                ))
            }
            Issue.record("signed-out public preview must not fetch RSS: \(record.path)")
            return .text(500, "unexpected")
        }
        let fallback = RecordingFallback(feeds: [directPodcast(url: url, title: "A")])
        let fetcher = FeedPoolFetcher(
            api: env.api, auth: env.auth,
            fallbackFetcher: fallback
        )
        let got = await fetcher.fetchPodcasts(urls: [url], onlyFirstEpisode: true)
        #expect(got.count == 1)
        #expect(got.first?.feedId == "feed-1")
        #expect(fallback.requested.isEmpty)
        let records = FeedPoolWire.records()
        #expect(records.map(\.path) == ["/api/v2/feeds/preview"])
        #expect(records.first?.token == nil)
        #expect(records.first?.headers["Authorization"] == nil)
    }

    @Test("Private/local boundary addresses still use the local reader and never call preview")
    func boundaryUsesLocalReader() async throws {
        let env = makeEnvironment(signedIn: false)
        defer { UserDefaults.standard.removePersistentDomain(forName: env.suite) }
        let localURL = "http://localhost:8080/feed.xml"
        let privateURL = "http://192.168.1.20/feed.xml"
        FeedPoolWire.reset { record in
            Issue.record("boundary addresses must not call the public preview: \(record.path)")
            return .text(500, "unexpected")
        }
        let fallback = RecordingFallback(feeds: [
            directPodcast(url: localURL, title: "Local"),
            directPodcast(url: privateURL, title: "Private"),
        ])
        let fetcher = FeedPoolFetcher(api: env.api, auth: env.auth, fallbackFetcher: fallback)
        let got = await fetcher.fetchPodcasts(urls: [localURL, privateURL], onlyFirstEpisode: true)
        #expect(Set(got.compactMap { $0.subscription.rssFeedUrl }) == [localURL, privateURL])
        #expect(fallback.requested == [[localURL, privateURL]])
        #expect(FeedPoolWire.records().isEmpty)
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
        #expect(direct.requested.isEmpty, "public non-ok answers never fall back to RSS")
        #expect(outcome.imported.compactMap(\.rssFeedUrl) == [urls[1]])
        #expect(outcome.failedEntries.sorted { $0.xmlURL < $1.xmlURL } == [entries[0], entries[2], entries[3]])
        #expect(FeedPoolWire.records().allSatisfy { $0.path == "/api/v2/feeds/preview" })
    }

    @Test("A missing token uses anonymous public preview/episodes with no Authorization and zero RSS",
          arguments: [false, true])
    func missingTokenUsesAnonymousPublicAPI(signedIn: Bool) async throws {
        let calls = FeedPoolLocked(0)
        let api = APIClient(
            client: HTTPClient(protocolClasses: [FeedPoolWire.self]),
            tokenProvider: { calls.update { $0 + 1 }; return nil },
            pinnedTokenProvider: { _, _, _ in calls.update { $0 + 1 }; return nil }
        )
        let box = try await FeedPoolTestSupport.makeContext(signedIn: signedIn, apiOverride: api)
        defer { box.close() }
        try await checkAnonymousPaths(box)
        if signedIn { #expect(calls.get() > 0, "exercise the nil token rather than just a missing UID") }
    }

    private func checkAnonymousPaths(_ box: FeedPoolContextBox) async throws {
        let prompts = FeedPoolLocked(0)
        box.auth.onAuthRequired = { prompts.update { $0 + 1 } }
        let imported = entry(1)
        let show = "https://show.example/show.xml"
        let paste = "https://paste.example/paste.xml"
        let feeds = [imported.xmlURL, show, paste]
        FeedPoolWire.reset { record in
            #expect(record.token == nil)
            #expect(record.headers["Authorization"] == nil)
            if record.path == "/api/v2/discovery/resolve" { return .text(503, "unavailable") }
            if record.path == "/api/v2/feeds/preview" {
                let body = try! JSONSerialization.jsonObject(with: record.body) as! [String: Any]
                let urls = body["urls"] as! [String]
                return .response(body: FeedPoolTestSupport.previewResponse(
                    urls.map { FeedPoolTestSupport.previewOK(url: $0, feedId: "feed-\($0)") }
                ))
            }
            if record.path.hasPrefix("/api/v2/feeds/") && record.path.hasSuffix("/episodes") {
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    FeedPoolTestSupport.episodes(titles: [
                        ("Pool episode", "https://cdn.example\(record.path).mp3"),
                    ]),
                    nextCursor: nil
                ))
            }
            Issue.record("public address must not be fetched directly: \(record.path)")
            return .text(500, "unexpected")
        }
        let db = box.context.database
        let outcome = await PodcastImporter(database: db, context: box.context).run([imported])
        #expect(outcome.imported.compactMap(\.rssFeedUrl) == [imported.xmlURL])
        let store = ChannelSessionStore()
        let model = store.entry(context: box.context, rssFeedURL: show).model
        await model.prepare()
        #expect(model.episodes.map(\.title) == ["Pool episode"])
        #expect(!model.fetchFailed)
        _ = await model.subscribe()
        #expect(try await db.subscriptionRepository().get(byRSSFeedURL: show) != nil)
        #expect(try await db.feedSyncStateRepository().get(rssFeedURL: show) != nil)

        let page = SearchFeedAddressViewController(context: box.context)
        page.loadViewIfNeeded()
        page.load(address: paste)
        for _ in 0..<100 where page.phase == .loading {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard case .loaded(let data) = page.phase else {
            Issue.record("The pasted address should load from anonymous public preview")
            return
        }
        #expect(data.subscription.rssFeedUrl == paste)
        #expect(data.feedId != nil)
        let records = FeedPoolWire.records()
        #expect(records.filter { $0.path == "/api/v2/discovery/resolve" }.count == 1)
        #expect(records.allSatisfy { $0.path.hasPrefix("/api/v2/") })
        #expect(records.allSatisfy { $0.token == nil && $0.headers["Authorization"] == nil })
        #expect(records.contains { $0.path == "/api/v2/feeds/preview" })
        #expect(records.contains { $0.path.hasPrefix("/api/v2/feeds/") && $0.path.hasSuffix("/episodes") })
        #expect(prompts.get() == 0)
    }

    @Test("OPML import commits pool episode, subscription and sync state once; sync cursor bumps lifecycle")
    func importAtomicPoolWrites() async throws {
        let env = makeEnvironment()
        let (database, dbURL) = try await FeedPoolTestSupport.makeDatabase()
        defer {
            UserDefaults.standard.removePersistentDomain(forName: env.suite)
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
            api: env.api, auth: env.auth,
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
            UserDefaults.standard.removePersistentDomain(forName: env.suite)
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
            api: env.api, auth: env.auth,
            fallbackFetcher: fallback
        )
        let importer = PodcastImporter(database: database, fetcher: fetcher)
        let outcome = await importer.run([OPMLParser.Entry(title: "Direct", xmlURL: directURL)])
        #expect(outcome.imported.isEmpty)
        #expect(fallback.requested.isEmpty, "pending public feed must not fall back to RSS")
        #expect(try await database.feedSyncStateRepository().get(rssFeedURL: directURL) == nil)
        #expect(try await database.feedRepository().list(byRSSFeedURL: directURL).isEmpty)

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
        let box = try await FeedPoolTestSupport.makeContext()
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
            Issue.record("pending public paste must not fetch RSS directly")
            return .text(500, "unexpected")
        }
        let page2 = SearchFeedAddressViewController(context: box.context)
        page2.loadViewIfNeeded()
        page2.load(address: pendingAddress)
        for _ in 0..<100 where page2.phase == .loading {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(page2.phase == .notAFeed)
        #expect(FeedPoolWire.records().filter { $0.path == "/api/v2/discovery/resolve" }.count == 1)
        #expect(FeedPoolWire.apiRecords().map(\.path) == ["/api/v2/feeds/preview"])
        #expect(FeedPoolWire.records().allSatisfy { $0.path.hasPrefix("/api/v2/") })
        #expect(!FeedPoolWire.records().contains { $0.url.absoluteString == pendingAddress })
    }

    @Test("Paste Follow captures its load snapshot and is skipped after an account switch and new load")
    func pasteFollowStaleSnapshotSkipped() async throws {
        let box = try await FeedPoolTestSupport.makeContext()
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
        let box = try await FeedPoolTestSupport.makeContext()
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
        defer { UserDefaults.standard.removePersistentDomain(forName: env.suite) }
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
            api: env.api, auth: env.auth,
            fallbackFetcher: fallback
        )
        let results = await fetcher.fetchPodcasts(urls: request, onlyFirstEpisode: true)
        #expect(results.isEmpty, sourceLocation: sourceLocation)
        #expect(fallback.requested.isEmpty, sourceLocation: sourceLocation)
        #expect(
            FeedPoolWire.records().map(\.path) == ["/api/v2/feeds/preview"],
            sourceLocation: sourceLocation
        )
    }

    @Test("Batch preview reordered answer URLs fail without direct RSS")
    func previewReorderedMismatchFallback() async throws {
        let a = "https://a.example/feed.xml"
        let b = "https://b.example/feed.xml"
        try await expectMismatchFallback(request: [a, b], answers: [b, a])
    }

    @Test("Batch preview duplicate answer URL fails without direct RSS")
    func previewDuplicateMismatchFallback() async throws {
        let a = "https://a.example/feed.xml"
        let b = "https://b.example/feed.xml"
        try await expectMismatchFallback(request: [a, b], answers: [a, a])
    }

    @Test("Single preview wrong answer URL fails without direct RSS")
    func previewSingleWrongURLFallback() async throws {
        let a = "https://a.example/feed.xml"
        let wrong = "https://wrong.example/feed.xml"
        try await expectMismatchFallback(request: [a], answers: [wrong])
    }

    @Test("Preview 401 performs one POST, never refreshes, and never fetches RSS")
    func preview401SinglePost() async throws {
        let auth = AuthController()
        auth.setCurrentUID("uid-a")
        let authRequired = FeedPoolLocked(0)
        auth.onAuthRequired = { authRequired.update { $0 + 1 } }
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
            api: api, auth: auth
        )
        let results = await fetcher.fetchPodcasts(urls: [url], onlyFirstEpisode: true)
        #expect(results.isEmpty)
        let previewRecords = FeedPoolWire.records().filter { $0.path == "/api/v2/feeds/preview" }
        #expect(previewRecords.count == 1)
        #expect(previewRecords.first?.method == "POST")
        #expect(previewRecords.first?.token == "initial-token")
        #expect(pinnedCalls.get().count == 1)
        #expect(pinnedCalls.get().first?.force == false)
        #expect(refreshCalls.get() == 0)
        #expect(authRequired.get() == 0)
        #expect(FeedPoolWire.records().filter { $0.path != "/api/v2/feeds/preview" }.isEmpty,
                "401 must not silently fetch public RSS")
    }

    @Test("20 new public feeds import as five sequential batches of 4 for anonymous and signed-in callers",
          arguments: [false, true])
    func twentyNewFeedsImportInBatches(signedIn: Bool) async throws {
        let env = makeEnvironment(signedIn: signedIn)
        let (database, dbURL) = try await FeedPoolTestSupport.makeDatabase()
        defer {
            UserDefaults.standard.removePersistentDomain(forName: env.suite)
            try? database.queue.close()
            try? FileManager.default.removeItem(at: dbURL)
        }
        let urls = (0..<20).map { "https://batch-\($0).example.test/feed.xml" }
        let indexByURL = Dictionary(uniqueKeysWithValues: urls.enumerated().map { ($0.element, $0.offset) })
        FeedPoolWire.reset { record in
            guard record.path == "/api/v2/feeds/preview" else {
                Issue.record("public import must only use preview, got \(record.path)")
                return .text(500, "unexpected")
            }
            let body = try! JSONSerialization.jsonObject(with: record.body) as! [String: Any]
            let requested = body["urls"] as! [String]
            let answers = requested.map { url -> [String: Any] in
                let index = indexByURL[url] ?? -1
                return FeedPoolTestSupport.previewOK(
                    url: url,
                    feedId: "feed-\(index)",
                    channel: FeedPoolTestSupport.channel(title: "Show \(index)"),
                    newest: FeedPoolTestSupport.episode(
                        guid: "guid-\(index)",
                        enclosureUrl: "https://cdn.example.test/\(index).mp3",
                        title: "Episode \(index)",
                        pubDateMs: 1_765_022_400_000 + Int64(index)
                    ),
                    syncCursor: "cursor-\(index)"
                )
            }
            return .response(body: FeedPoolTestSupport.previewResponse(answers))
        }
        let fallback = RecordingFallback(
            feeds: urls.map { directPodcast(url: $0, title: "Direct") }
        )
        let fetcher = FeedPoolFetcher(
            api: env.api, auth: env.auth, fallbackFetcher: fallback
        )
        let importer = PodcastImporter(
            database: database, auth: env.auth, fetcher: fetcher
        )
        let entries = urls.enumerated().map { index, url in
            OPMLParser.Entry(title: "Show \(index)", xmlURL: url)
        }
        let outcome = await importer.run(entries)
        #expect(!outcome.cancelled && !outcome.writeFailed)
        #expect(outcome.failures.isEmpty)
        #expect(outcome.imported.count == 20)
        #expect(outcome.imported.compactMap(\.rssFeedUrl) == urls)
        #expect(outcome.addedEpisodeCount == 20)

        let records = FeedPoolWire.records()
        #expect(records.count == 5)
        #expect(records.allSatisfy { $0.path == "/api/v2/feeds/preview" && $0.method == "POST" })
        let batches = records.map { record -> [String] in
            let body = try! JSONSerialization.jsonObject(with: record.body) as! [String: Any]
            return body["urls"] as! [String]
        }
        #expect(batches.map(\.count) == [4, 4, 4, 4, 4])
        #expect(batches.flatMap { $0 } == urls)
        #expect(FeedPoolWire.peakActive() <= 1)
        for record in records {
            if signedIn {
                #expect(record.token == "test-token")
                #expect(record.headers["Authorization"] == "Bearer test-token")
            } else {
                #expect(record.token == nil)
                #expect(record.headers["Authorization"] == nil)
            }
        }
        #expect(fallback.requested.isEmpty)
        let subscriptions = try await database.subscriptionRepository().listAll()
        #expect(subscriptions.count == 20)
        #expect(Set(subscriptions.compactMap(\.rssFeedUrl)) == Set(urls))
        #expect(try await database.feedRepository().count() == 20)
        let states = try await database.feedSyncStateRepository().listAll()
        #expect(states.count == 20)
        #expect(Set(states.map(\.feedId)) == Set((0..<20).map { "feed-\($0)" }))
    }

    @Test("Duplicate entry URLs in one import are fetched once and stored once")
    func duplicateEntriesDeduplicated() async throws {
        let env = makeEnvironment(signedIn: false)
        let (database, dbURL) = try await FeedPoolTestSupport.makeDatabase()
        defer {
            UserDefaults.standard.removePersistentDomain(forName: env.suite)
            try? database.queue.close()
            try? FileManager.default.removeItem(at: dbURL)
        }
        let u0 = "https://dup-0.example.test/feed.xml"
        let u1 = "https://dup-1.example.test/feed.xml"
        let u2 = "https://dup-2.example.test/feed.xml"
        FeedPoolWire.reset { record in
            guard record.path == "/api/v2/feeds/preview" else { return .text(500, "unexpected") }
            let body = try! JSONSerialization.jsonObject(with: record.body) as! [String: Any]
            let requested = body["urls"] as! [String]
            return .response(body: FeedPoolTestSupport.previewResponse(
                requested.map {
                    FeedPoolTestSupport.previewOK(
                        url: $0,
                        feedId: "feed-\($0)",
                        channel: FeedPoolTestSupport.channel(title: "Show \($0)"),
                        newest: FeedPoolTestSupport.episode(
                            guid: "guid-\($0)",
                            enclosureUrl: "https://cdn.example.test/\($0).mp3"
                        )
                    )
                }
            ))
        }
        let fallback = RecordingFallback()
        let fetcher = FeedPoolFetcher(api: env.api, auth: env.auth, fallbackFetcher: fallback)
        let importer = PodcastImporter(database: database, auth: env.auth, fetcher: fetcher)
        let entries = [
            OPMLParser.Entry(title: "A", xmlURL: u0),
            OPMLParser.Entry(title: "B", xmlURL: u1),
            OPMLParser.Entry(title: "A again", xmlURL: u0),
            OPMLParser.Entry(title: "C", xmlURL: u2),
            OPMLParser.Entry(title: "B again", xmlURL: u1),
        ]
        let outcome = await importer.run(entries)
        #expect(!outcome.cancelled && !outcome.writeFailed)
        #expect(outcome.failures.isEmpty)
        #expect(outcome.imported.compactMap(\.rssFeedUrl) == [u0, u1, u2])
        let records = FeedPoolWire.records()
        #expect(records.count == 1)
        let requestBody = try JSONSerialization.jsonObject(with: records[0].body) as! [String: Any]
        #expect(requestBody["urls"] as! [String] == [u0, u1, u2])
        #expect(try await database.subscriptionRepository().listAll().count == 3)
        #expect(try await database.feedRepository().count() == 3)
        #expect(fallback.requested.isEmpty)
    }

    @Test("429 honors Retry-After, stops preview requests, stays rateLimited, and recovers after the window")
    func rateLimitStopsAndRetryAfterWindow() async throws {
        let env = makeEnvironment(signedIn: false)
        let (database, dbURL) = try await FeedPoolTestSupport.makeDatabase()
        defer {
            UserDefaults.standard.removePersistentDomain(forName: env.suite)
            try? database.queue.close()
            try? FileManager.default.removeItem(at: dbURL)
        }
        let nowMs = FeedPoolLocked<Int64>(1_000_000)
        let urls = (0..<10).map { "https://limited-\($0).example.test/feed.xml" }
        let attempts = FeedPoolLocked(0)
        let rateBody = Data(
            #"{"error":{"code":"RATE_LIMITED","message":"Too many requests","retryable":true}}"#.utf8
        )
        FeedPoolWire.reset { record in
            guard record.path == "/api/v2/feeds/preview" else {
                Issue.record("rate-limited import must not fetch RSS: \(record.path)")
                return .text(500, "unexpected")
            }
            let body = try! JSONSerialization.jsonObject(with: record.body) as! [String: Any]
            _ = body["urls"] as! [String]
            attempts.update { $0 + 1 }
            return .response(
                status: 429, body: rateBody,
                headers: ["Content-Type": "application/json", "Retry-After": "120"]
            )
        }
        let fallback = RecordingFallback(
            feeds: urls.map { directPodcast(url: $0, title: "Direct") }
        )
        let fetcher = FeedPoolFetcher(
            api: env.api, auth: env.auth, fallbackFetcher: fallback,
            nowEpochMilliseconds: { nowMs.get() }
        )
        let importer = PodcastImporter(database: database, auth: env.auth, fetcher: fetcher)
        let entries = urls.map { OPMLParser.Entry(title: $0, xmlURL: $0) }

        let limited = await importer.run(entries)
        #expect(attempts.get() == 1)
        let firstBatchBody = try JSONSerialization.jsonObject(
            with: FeedPoolWire.records()[0].body
        ) as! [String: Any]
        #expect((firstBatchBody["urls"] as! [String]).count == 4)
        #expect(limited.imported.isEmpty)
        #expect(limited.failures.count == 10)
        #expect(limited.failures.allSatisfy { $0.reason == .rateLimited })
        #expect(limited.retryAfterSeconds == 120)
        #expect(fallback.requested.isEmpty)
        #expect(FeedPoolWire.records().count == 1)

        FeedPoolWire.resetHandler { record in
            guard record.path == "/api/v2/feeds/preview" else { return .text(500, "unexpected") }
            let body = try! JSONSerialization.jsonObject(with: record.body) as! [String: Any]
            let requested = body["urls"] as! [String]
            return .response(body: FeedPoolTestSupport.previewResponse(
                requested.enumerated().map { index, url in
                    FeedPoolTestSupport.previewOK(
                        url: url,
                        feedId: "feed-\(url)",
                        channel: FeedPoolTestSupport.channel(title: "Show \(index)-\(url)"),
                        newest: FeedPoolTestSupport.episode(
                            guid: "guid-\(url)",
                            enclosureUrl: "https://cdn.example.test/\(index).mp3"
                        )
                    )
                }
            ))
        }
        let stillLimited = await importer.run(entries)
        #expect(attempts.get() == 1, "must not hit preview while Retry-After is active")
        #expect(stillLimited.imported.isEmpty)
        #expect(stillLimited.failures.allSatisfy { $0.reason == .rateLimited })
        #expect(stillLimited.retryAfterSeconds == 120)
        #expect(FeedPoolWire.records().count == 1)
        #expect(fallback.requested.isEmpty)

        nowMs.update { $0 + 121_000 }
        let recovered = await importer.run(entries)
        #expect(recovered.failures.isEmpty)
        #expect(recovered.imported.count == 10)
        #expect(recovered.addedEpisodeCount == 10)
        #expect(attempts.get() == 1)
        #expect(FeedPoolWire.records().count == 4)
        #expect(fallback.requested.isEmpty)
        #expect(try await database.subscriptionRepository().listAll().count == 10)
    }

    @Test("Pending and limited preview answers stay waiting, stop later batches, and never become unreachable")
    func waitingStatusesNotUnreachable() async throws {
        let env = makeEnvironment(signedIn: false)
        let (database, dbURL) = try await FeedPoolTestSupport.makeDatabase()
        defer {
            UserDefaults.standard.removePersistentDomain(forName: env.suite)
            try? database.queue.close()
            try? FileManager.default.removeItem(at: dbURL)
        }
        let urls = (0..<8).map { "https://waiting-\($0).example.test/feed.xml" }
        let calls = FeedPoolLocked(0)
        FeedPoolWire.reset { record in
            guard record.path == "/api/v2/feeds/preview" else {
                Issue.record("waiting import must not fetch RSS: \(record.path)")
                return .text(500, "unexpected")
            }
            calls.update { $0 + 1 }
            let body = try! JSONSerialization.jsonObject(with: record.body) as! [String: Any]
            let requested = body["urls"] as! [String]
            let answers = requested.map { url -> [String: Any] in
                switch url {
                case urls[0]: return FeedPoolTestSupport.previewAnswer(url: url, status: "pending")
                case urls[1]: return FeedPoolTestSupport.previewAnswer(url: url, status: "limited")
                case urls[2]: return FeedPoolTestSupport.previewAnswer(url: url, status: "unreachable")
                default: return FeedPoolTestSupport.previewOK(url: url)
                }
            }
            return .response(body: FeedPoolTestSupport.previewResponse(answers))
        }
        let fallback = RecordingFallback(feeds: urls.map { directPodcast(url: $0, title: "Direct") })
        let fetcher = FeedPoolFetcher(api: env.api, auth: env.auth, fallbackFetcher: fallback)
        let states = await fetcher.fetchPodcastStates(urls: urls, onlyFirstEpisode: true)
        #expect(calls.get() == 1)
        #expect(states[0] == .waiting)
        #expect(states[1] == .waiting)
        #expect(states[2] == .failed)
        #expect(states[3].data != nil)
        for index in 4..<8 { #expect(states[index] == .waiting) }
        #expect(fallback.requested.isEmpty)

        calls.set(0)
        FeedPoolWire.reset { record in
            guard record.path == "/api/v2/feeds/preview" else {
                Issue.record("waiting import must not fetch RSS: \(record.path)")
                return .text(500, "unexpected")
            }
            calls.update { $0 + 1 }
            let body = try! JSONSerialization.jsonObject(with: record.body) as! [String: Any]
            let requested = body["urls"] as! [String]
            let answers = requested.map { url -> [String: Any] in
                switch url {
                case urls[0]: return FeedPoolTestSupport.previewAnswer(url: url, status: "pending")
                case urls[1]: return FeedPoolTestSupport.previewAnswer(url: url, status: "limited")
                case urls[2]: return FeedPoolTestSupport.previewAnswer(url: url, status: "unreachable")
                default: return FeedPoolTestSupport.previewOK(url: url)
                }
            }
            return .response(body: FeedPoolTestSupport.previewResponse(answers))
        }
        let importer = PodcastImporter(database: database, auth: env.auth, fetcher: fetcher)
        let entries = urls.map { OPMLParser.Entry(title: $0, xmlURL: $0) }
        let outcome = await importer.run(entries)
        #expect(calls.get() == 1)
        #expect(outcome.imported.compactMap(\.rssFeedUrl) == [urls[3]])
        #expect(outcome.failures.count == 7)
        #expect(Set(outcome.failures.filter { $0.reason == .waiting }.map(\.entry.xmlURL))
            == Set([urls[0], urls[1], urls[4], urls[5], urls[6], urls[7]]))
        #expect(outcome.failures.first { $0.entry.xmlURL == urls[2] }?.reason == .unreachable)
        #expect(!outcome.failures.contains { $0.reason == .rateLimited })
        #expect(ImportFailureReason.waiting.text == "Still preparing. Try again shortly.")
        #expect(ImportCopy.waitingSummary(count: 6) == "6 couldn\u{2019}t be imported yet")
        #expect(fallback.requested.isEmpty)
    }

    @Test("Account switch between batches stops remaining chunks and writes nothing")
    func importMidSwitchBetweenBatches() async throws {
        let env = makeEnvironment()
        let (database, dbURL) = try await FeedPoolTestSupport.makeDatabase()
        defer {
            UserDefaults.standard.removePersistentDomain(forName: env.suite)
            try? database.queue.close()
            try? FileManager.default.removeItem(at: dbURL)
        }
        let gate = DispatchSemaphore(value: 0)
        let requests = FeedPoolLocked(0)
        FeedPoolWire.reset { record in
            guard record.path == "/api/v2/feeds/preview" else { return .text(500, "unexpected") }
            let body = try! JSONSerialization.jsonObject(with: record.body) as! [String: Any]
            let requested = body["urls"] as! [String]
            let response = FeedPoolTestSupport.previewResponse(
                requested.map { FeedPoolTestSupport.previewOK(url: $0) }
            )
            requests.update { $0 + 1 }
            if requests.get() == 2 { return .response(body: response).gated(gate) }
            return .response(body: response)
        }
        let fallback = RecordingFallback()
        let fetcher = FeedPoolFetcher(api: env.api, auth: env.auth, fallbackFetcher: fallback)
        let importer = PodcastImporter(database: database, auth: env.auth, fetcher: fetcher)
        let entries = (0..<10).map { entry($0) }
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
        let outcome = await task.value
        #expect(outcome.cancelled)
        #expect(outcome.imported.isEmpty)
        #expect(outcome.failures.isEmpty)
        #expect(FeedPoolWire.records().filter { $0.path == "/api/v2/feeds/preview" }.count == 2)
        #expect(fallback.requested.isEmpty)
        #expect(try await database.subscriptionRepository().listAll().isEmpty)
        #expect(await (try? database.feedRepository().count()) == 0)
        #expect(try await database.feedSyncStateRepository().listAll().isEmpty)
    }

    @Test("Import mid-switch stops further preview batches and writes nothing")
    func importMidSwitchBlocked() async throws {
        let env = makeEnvironment()
        let (database, dbURL) = try await FeedPoolTestSupport.makeDatabase()
        defer {
            UserDefaults.standard.removePersistentDomain(forName: env.suite)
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
            api: env.api, auth: env.auth,
            fallbackFetcher: fallback
        )
        let importer = PodcastImporter(
            database: database, auth: env.auth, fetcher: fetcher
        )
        let entries = (0..<45).map { entry($0) }
        let task = Task { await importer.run(entries) }
        for _ in 0..<200 {
            if FeedPoolWire.records().filter({ $0.path == "/api/v2/feeds/preview" }).count == 1 {
                break
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(FeedPoolWire.records().filter { $0.path == "/api/v2/feeds/preview" }.count == 1)
        env.auth.setCurrentUID("uid-b")
        gate.signal()
        let outcome = await task.value
        #expect(outcome.cancelled)
        #expect(outcome.imported.isEmpty)
        #expect(outcome.addedEpisodeCount == 0)
        #expect(FeedPoolWire.records().filter { $0.path == "/api/v2/feeds/preview" }.count == 1)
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
            UserDefaults.standard.removePersistentDomain(forName: env.suite)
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
            UserDefaults.standard.removePersistentDomain(forName: env.suite)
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
            api: env.api, auth: env.auth,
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
        let box = try await FeedPoolTestSupport.makeContext()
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
        let box = try await FeedPoolTestSupport.makeContext()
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
            UserDefaults.standard.removePersistentDomain(forName: env.suite)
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
