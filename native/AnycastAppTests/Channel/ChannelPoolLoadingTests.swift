import Foundation
import Testing
import AnycastKit
@testable import Anycast

@Suite(.serialized)
@MainActor
struct ChannelPoolLoadingTests {

    private struct Harness {
        let database: AppDatabase
        let dbURL: URL
        let auth: AuthController
        let api: APIClient
        let rss: RSSFetcher
        let url: String
    }

    private func makeHarness(
        url: String = FeedPoolTestSupport.rssURL,
        signedIn: Bool = true
    ) async throws -> Harness {
        let (database, dbURL) = try await FeedPoolTestSupport.makeDatabase()
        let auth = AuthController()
        if signedIn { auth.setCurrentUID("uid-a") }
        let api = FeedPoolTestSupport.makeAPI(auth: auth)
        let http = HTTPClient(protocolClasses: [FeedPoolWire.self])
        return Harness(
            database: database, dbURL: dbURL, auth: auth,
            api: api,
            rss: RSSFetcher(client: http, userAgent: "test"),
            url: url
        )
    }

    private func cleanup(_ harness: Harness) {
        try? harness.database.queue.close()
        try? FileManager.default.removeItem(at: harness.dbURL)
    }

    private func makeModel(
        _ harness: Harness,
        seedTitle: String = "Seed Show",
        seedImage: String? = nil
    ) -> ChannelViewModel {
        ChannelViewModel(
            rssFeedURL: harness.url,
            seed: SubscriptionRow(
                rssFeedUrl: harness.url, title: seedTitle, imageUrl: seedImage
            ),
            fetcher: harness.rss,
            subscriptions: harness.database.subscriptionRepository(),
            feeds: harness.database.feedRepository(),
            api: harness.api,
            auth: harness.auth,
        )
    }

    private func wait(
        timeout: TimeInterval = 4,
        _ condition: @escaping @MainActor () async -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test("Signed-out public show loads preview and episodes anonymously, without Authorization or RSS")
    func signedOutAnonymousChannelFirstOpen() async throws {
        let harness = try await makeHarness(signedIn: false)
        defer { cleanup(harness) }
        try await harness.database.feedRepository().insertMany([
            FeedEpisodeRow(
                title: "Saved Episode",
                enclosureUrl: "https://cdn.example/saved.mp3",
                rssFeedUrl: harness.url
            ),
        ])
        FeedPoolWire.reset { record in
            #expect(record.token == nil)
            #expect(record.headers["Authorization"] == nil)
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: harness.url),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    FeedPoolTestSupport.episodes(titles: [
                        ("Pool Ep", "https://cdn.example/pool.mp3"),
                    ]),
                    nextCursor: nil
                ))
            }
            Issue.record("anonymous public channel must not fetch RSS: \(record.path)")
            return .text(500, "unexpected")
        }
        let model = makeModel(harness)
        await model.prepare()
        #expect(model.episodes.map(\.title) == ["Pool Ep"])
        #expect(!model.fetchFailed)
        #expect(!model.isLoading)
        #expect(FeedPoolWire.records().map(\.path) == [
            "/api/v2/feeds/preview",
            "/api/v2/feeds/feed-1/episodes",
        ])
        #expect(FeedPoolWire.records().allSatisfy {
            $0.token == nil && $0.headers["Authorization"] == nil
        })
    }

    @Test("Signed-out public follow previews, subscribes and writes sync state anonymously with zero RSS")
    func signedOutAnonymousChannelSubscribe() async throws {
        let harness = try await makeHarness(signedIn: false)
        defer { cleanup(harness) }
        FeedPoolWire.reset { record in
            #expect(record.token == nil)
            #expect(record.headers["Authorization"] == nil)
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(
                        url: harness.url,
                        newest: FeedPoolTestSupport.episode(
                            guid: "signed-out-newest",
                            enclosureUrl: "https://cdn.example/newest.mp3",
                            title: "Newest"
                        ),
                        syncCursor: "cursor-signed-out"
                    ),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    FeedPoolTestSupport.episodes(titles: [
                        ("Pool Ep", "https://cdn.example/pool.mp3"),
                    ]),
                    nextCursor: nil
                ))
            }
            Issue.record("signed-out subscribe must not fetch RSS: \(record.path)")
            return .text(500, "unexpected")
        }
        let model = makeModel(harness)
        await model.prepare()
        #expect(model.episodes.map(\.title) == ["Pool Ep"])
        let inserted = await model.subscribe()
        #expect(inserted)
        let stored = try await harness.database.feedRepository().list(byRSSFeedURL: harness.url)
        #expect(stored.map(\.title) == ["Newest"])
        #expect(try await harness.database.subscriptionRepository().get(byRSSFeedURL: harness.url) != nil)
        let state = try #require(
            await harness.database.feedSyncStateRepository().get(rssFeedURL: harness.url)
        )
        #expect(state.feedId == "feed-1")
        #expect(state.syncCursor == "cursor-signed-out")
        let records = FeedPoolWire.records()
        #expect(records.allSatisfy { $0.path.hasPrefix("/api/v2/feeds/") })
        #expect(records.allSatisfy { $0.token == nil && $0.headers["Authorization"] == nil })
    }

    @Test("Signed-out channel paging uses anonymous episodes requests and never fetches RSS")
    func signedOutAnonymousChannelPaging() async throws {
        let harness = try await makeHarness(signedIn: false)
        defer { cleanup(harness) }
        FeedPoolWire.reset { record in
            #expect(record.token == nil)
            #expect(record.headers["Authorization"] == nil)
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: harness.url),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                let cursor = record.queryItems.first { $0.name == "cursor" }?.value
                if cursor == nil {
                    return .response(body: FeedPoolTestSupport.episodesResponse(
                        FeedPoolTestSupport.episodes(titles: [
                            ("Ep2", "https://cdn.example/ep2.mp3"),
                        ]),
                        nextCursor: "n2"
                    ))
                }
                #expect(cursor == "n2")
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    FeedPoolTestSupport.episodes(titles: [
                        ("Ep1", "https://cdn.example/ep1.mp3"),
                    ]),
                    nextCursor: nil
                ))
            }
            Issue.record("anonymous public channel must not fetch RSS: \(record.path)")
            return .text(500, "unexpected")
        }
        let model = makeModel(harness)
        await model.prepare()
        #expect(model.episodes.map(\.title) == ["Ep2"])
        await model.loadMoreIfNeeded()
        #expect(model.episodes.map(\.title) == ["Ep2", "Ep1"])
        #expect(FeedPoolWire.records().allSatisfy {
            $0.token == nil && $0.headers["Authorization"] == nil
        })
        #expect(FeedPoolWire.apiRecords().count == 3)
        #expect(FeedPoolWire.records().count == 3)
    }

    @Test("Signed-out channel failure keeps saved rows, offers retry, and recovers anonymously")
    func signedOutAnonymousChannelFailureAndRetry() async throws {
        let harness = try await makeHarness(signedIn: false)
        defer { cleanup(harness) }
        try await harness.database.feedRepository().insertMany([
            FeedEpisodeRow(
                title: "Saved Episode",
                enclosureUrl: "https://cdn.example/saved.mp3",
                rssFeedUrl: harness.url
            ),
        ])
        let previewCalls = FeedPoolLocked(0)
        FeedPoolWire.reset { record in
            #expect(record.token == nil)
            #expect(record.headers["Authorization"] == nil)
            if record.path == "/api/v2/feeds/preview" {
                let call = previewCalls.get()
                previewCalls.set(call + 1)
                if call == 0 { return .text(503, "backend down") }
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: harness.url),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    FeedPoolTestSupport.episodes(titles: [
                        ("Recovered Pool Ep", "https://cdn.example/recovered.mp3"),
                    ]),
                    nextCursor: nil
                ))
            }
            Issue.record("anonymous public channel must not fetch RSS: \(record.path)")
            return .text(500, "unexpected")
        }
        let model = makeModel(harness)
        await model.prepare()
        #expect(model.episodes.map(\.title) == ["Saved Episode"])
        #expect(model.fetchFailed)
        #expect(FeedPoolWire.apiRecords().count == 1)
        #expect(FeedPoolWire.records().count == 1)

        await model.retryFetch()
        #expect(!model.fetchFailed)
        #expect(model.episodes.map(\.title) == ["Recovered Pool Ep"])
        #expect(FeedPoolWire.records().allSatisfy {
            $0.token == nil && $0.headers["Authorization"] == nil
        })
        #expect(FeedPoolWire.records().count == 3)
    }

    @Test("Open loads preview then newest first page without auth or limit; seed and author fill")
    func opensWithPreviewAndFirstPage() async throws {
        let harness = try await makeHarness()
        defer { cleanup(harness) }
        try await harness.database.feedRepository().insertMany([
            FeedEpisodeRow(
                title: "Existing Inbox", enclosureUrl: "https://inbox.example/1.mp3",
                pubDate: 5, rssFeedUrl: harness.url
            ),
        ])
        let previewGate = DispatchSemaphore(value: 0)
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: harness.url),
                ])).gated(previewGate)
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    FeedPoolTestSupport.episodes(titles: [
                        ("Ep3", "https://cdn.example/ep3.mp3"),
                        ("Ep2", "https://cdn.example/ep2.mp3"),
                    ]),
                    nextCursor: "newest-2"
                ))
            }
            return .text(500, "unexpected")
        }
        let model = makeModel(harness)
        let task = Task { await model.prepare() }
        await wait { FeedPoolWire.apiRecords().count == 1 }
        #expect(model.episodes.map(\.title) == ["Existing Inbox"], "Inbox rows show first")
        #expect(model.isLoading)
        previewGate.signal()
        await task.value
        #expect(!model.isLoading)
        #expect(model.episodes.map(\.title) == ["Ep3", "Ep2"])
        #expect(model.showEpisodes.map(\.title) == ["Ep3", "Ep2"])
        #expect(model.channel.title == "Parity Show")
        #expect(model.channel.description == "Channel notes & info")
        #expect(model.channel.author == "Parity Author")
        #expect(model.channel.categories == "Tech,Science")
        let records = FeedPoolWire.apiRecords()
        #expect(records.count == 2)
        #expect(records[0].path == "/api/v2/feeds/preview")
        #expect(records[0].method == "POST")
        #expect(records[0].token == "test-token")
        let body = try JSONSerialization.jsonObject(with: records[0].body) as! [String: Any]
        #expect(body["urls"] as? [String] == [harness.url])
        let pageRecord = records[1]
        #expect(pageRecord.method == "GET")
        #expect(pageRecord.path == "/api/v2/feeds/feed-1/episodes")
        #expect(pageRecord.token == nil)
        #expect(pageRecord.queryItems.isEmpty)
        #expect(FeedPoolWire.records().filter { !$0.path.hasPrefix("/api/v2/feeds/") }.isEmpty)
    }

    @Test("First signed-in channel run loads preview directly without waiting for a sync round")
    func firstSignedInRunUsesPoolWithoutSync() async throws {
        let harness = try await makeHarness()
        defer { cleanup(harness) }
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: harness.url),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                return .response(body: FeedPoolTestSupport.episodesResponse([], nextCursor: nil))
            }
            if record.path == "/api/v2/feeds/sync" {
                return .text(500, "sync is not needed before opening a channel")
            }
            return .text(500, "unexpected")
        }
        let model = makeModel(harness)
        await model.prepare()
        #expect(model.episodes.isEmpty)
        #expect(FeedPoolWire.apiRecords().map(\.path) == [
            "/api/v2/feeds/preview",
            "/api/v2/feeds/feed-1/episodes",
        ])
        #expect(FeedPoolWire.records().filter { $0.path == "/api/v2/feeds/sync" }.isEmpty)
    }

    @Test("Scrolling to the bottom fetches the next newest page with cursor without RSS")
    func nextNewestPage() async throws {
        let harness = try await makeHarness()
        defer { cleanup(harness) }
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: harness.url),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                let cursor = record.queryItems.first { $0.name == "cursor" }?.value
                if cursor == nil {
                    return .response(body: FeedPoolTestSupport.episodesResponse(
                        FeedPoolTestSupport.episodes(titles: [
                            ("Ep3", "https://cdn.example/ep3.mp3"),
                            ("Ep2", "https://cdn.example/ep2.mp3"),
                        ]),
                        nextCursor: "newest-2"
                    ))
                }
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    FeedPoolTestSupport.episodes(titles: [("Ep1", "https://cdn.example/ep1.mp3")]),
                    nextCursor: nil
                ))
            }
            return .text(500, "unexpected")
        }
        let model = makeModel(harness)
        await model.prepare()
        #expect(FeedPoolWire.apiRecords().count == 2)
        await model.loadMoreIfNeeded()
        #expect(model.episodes.map(\.title) == ["Ep3", "Ep2", "Ep1"])
        let pageRecords = FeedPoolWire.apiRecords().filter { $0.method == "GET" }
        #expect(pageRecords.count == 2)
        #expect(pageRecords[1].token == nil)
        #expect(pageRecords[1].queryItems.map(\.name) == ["cursor"])
        #expect(pageRecords[1].queryItems.first?.value == "newest-2")
        await model.loadMoreIfNeeded()
        #expect(FeedPoolWire.apiRecords().count == 3, "no cursor left: no request")
    }

    @Test("Oldest first switch sends one unauthenticated request without cursor, pages in Oldest, and completes the local list")
    func oldestSwitchAndPaging() async throws {
        let harness = try await makeHarness()
        defer { cleanup(harness) }
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: harness.url),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                let order = record.queryItems.first { $0.name == "order" }?.value
                let cursor = record.queryItems.first { $0.name == "cursor" }?.value
                if order == "oldest" {
                    if cursor == nil {
                        return .response(body: FeedPoolTestSupport.episodesResponse(
                            FeedPoolTestSupport.episodes(titles: [
                                ("Ep0", "https://cdn.example/ep0.mp3"),
                                ("Ep1", "https://cdn.example/ep1.mp3"),
                            ]),
                            nextCursor: "oldest-2"
                        ))
                    }
                    return .response(body: FeedPoolTestSupport.episodesResponse(
                        FeedPoolTestSupport.episodes(titles: [
                            ("Ep2", "https://cdn.example/ep2.mp3"),
                            ("Ep3", "https://cdn.example/ep3.mp3"),
                        ]),
                        nextCursor: nil
                    ))
                }
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    FeedPoolTestSupport.episodes(titles: [
                        ("Ep3", "https://cdn.example/ep3.mp3"),
                        ("Ep2", "https://cdn.example/ep2.mp3"),
                    ]),
                    nextCursor: "newest-2"
                ))
            }
            return .text(500, "unexpected")
        }
        let model = makeModel(harness)
        await model.prepare()
        #expect(model.showEpisodes.map(\.title) == ["Ep3", "Ep2"])
        model.isReversed = true
        await wait { model.showEpisodes.map(\.title) == ["Ep0", "Ep1"] }
        #expect(model.showEpisodes.map(\.title) == ["Ep0", "Ep1"])
        let oldestFirst = FeedPoolWire.apiRecords().last!
        #expect(oldestFirst.queryItems.first { $0.name == "order" }?.value == "oldest")
        #expect(!oldestFirst.queryItems.contains { $0.name == "cursor" })
        #expect(oldestFirst.token == nil)
        let countAfterOldest = FeedPoolWire.apiRecords().count
        await model.loadMoreIfNeeded()
        await wait { model.showEpisodes.count == 4 }
        #expect(model.showEpisodes.map(\.title) == ["Ep0", "Ep1", "Ep2", "Ep3"])
        #expect(FeedPoolWire.apiRecords().count == countAfterOldest + 1)
        let oldestNext = FeedPoolWire.apiRecords().last!
        #expect(oldestNext.queryItems.first { $0.name == "order" }?.value == "oldest")
        #expect(oldestNext.queryItems.first { $0.name == "cursor" }?.value == "oldest-2")
        // Oldest reached the end: the full list is now local in both orders.
        model.isReversed = false
        #expect(model.showEpisodes.map(\.title) == ["Ep3", "Ep2", "Ep1", "Ep0"])
        #expect(FeedPoolWire.apiRecords().count == countAfterOldest + 1)
        model.isReversed = true
        #expect(model.showEpisodes.map(\.title) == ["Ep0", "Ep1", "Ep2", "Ep3"])
        #expect(FeedPoolWire.apiRecords().count == countAfterOldest + 1)
        await model.loadMoreIfNeeded()
        #expect(FeedPoolWire.apiRecords().count == countAfterOldest + 1)
    }

    @Test("Search loads every remaining newest page in order; then Oldest and search stay local")
    func searchLoadsRemainingPages() async throws {
        let harness = try await makeHarness()
        defer { cleanup(harness) }
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: harness.url),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                let cursor = record.queryItems.first { $0.name == "cursor" }?.value
                switch cursor {
                case nil:
                    return .response(body: FeedPoolTestSupport.episodesResponse(
                        FeedPoolTestSupport.episodes(titles: [
                            ("Ep5", "https://cdn.example/ep5.mp3"),
                            ("Ep4", "https://cdn.example/ep4.mp3"),
                        ]), nextCursor: "p2"))
                case "p2":
                    return .response(body: FeedPoolTestSupport.episodesResponse(
                        FeedPoolTestSupport.episodes(titles: [
                            ("Ep3", "https://cdn.example/ep3.mp3"),
                            ("Ep2", "https://cdn.example/ep2.mp3"),
                        ]), nextCursor: "p3"))
                case "p3":
                    return .response(body: FeedPoolTestSupport.episodesResponse(
                        FeedPoolTestSupport.episodes(titles: [("Ep1", "https://cdn.example/ep1.mp3")]),
                        nextCursor: nil))
                default:
                    return .text(500, "bad cursor")
                }
            }
            return .text(500, "unexpected")
        }
        let model = makeModel(harness)
        await model.prepare()
        #expect(model.episodes.count == 2)
        await model.loadAllNewestForSearch()
        #expect(model.episodes.map(\.title) == ["Ep5", "Ep4", "Ep3", "Ep2", "Ep1"])
        let cursorRequests = FeedPoolWire.apiRecords()
            .filter { $0.method == "GET" }
            .compactMap { $0.queryItems.first { $0.name == "cursor" }?.value }
        #expect(cursorRequests == ["p2", "p3"])
        #expect(FeedPoolWire.apiRecords().allSatisfy { $0.method == "GET" ? $0.token == nil : true })
        let requestsAfter = FeedPoolWire.apiRecords().count
        model.isReversed = true
        #expect(model.showEpisodes.map(\.title) == ["Ep1", "Ep2", "Ep3", "Ep4", "Ep5"])
        #expect(FeedPoolWire.apiRecords().count == requestsAfter)
        await model.loadMoreIfNeeded()
        #expect(FeedPoolWire.apiRecords().count == requestsAfter)
        model.isReversed = false
        #expect(model.showEpisodes.map(\.title) == ["Ep5", "Ep4", "Ep3", "Ep2", "Ep1"])
        #expect(ChannelSearchFilter.apply("Ep1", to: model.showEpisodes).map(\.title) == ["Ep1"])
    }

    @Test("history_complete false keeps pool rows and never fetches RSS")
    func incompleteHistoryKeepsPoolRows() async throws {
        let harness = try await makeHarness()
        defer { cleanup(harness) }
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: harness.url, historyComplete: false),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    FeedPoolTestSupport.episodes(titles: [("Pool Ep", "https://cdn.example/pool.mp3")]),
                    nextCursor: nil
                ))
            }
            return .response(body: FeedPoolTestSupport.rssXML(
                title: "RSS Show",
                episodes: [
                    ("RSS Latest", "https://rss.example/latest.mp3"),
                    ("RSS Old", "https://rss.example/old.mp3"),
                ]
            ))
        }
        let model = makeModel(harness)
        await model.prepare()
        try? await Task.sleep(for: .milliseconds(120))
        #expect(model.episodes.map(\.title) == ["Pool Ep"])
        #expect(!model.fetchFailed)
        #expect(FeedPoolWire.records().filter { !$0.path.hasPrefix("/api/v2/feeds/") }.isEmpty)
    }

    @Test("Preview and page failures keep saved rows and mark retryable; retry uses the pool flow again")
    func failureKeepsLocalRowsAndRetryUsesPool() async throws {
        let harness = try await makeHarness()
        defer { cleanup(harness) }
        try await harness.database.feedRepository().insertMany([
            FeedEpisodeRow(
                title: "Saved Local",
                enclosureUrl: "https://local.example/saved.mp3",
                rssFeedUrl: harness.url
            ),
        ])
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .text(503, "down")
            }
            if record.path.hasPrefix("/api/v2/feeds/") {
                return .text(500, "page down")
            }
            return .response(body: FeedPoolTestSupport.rssXML(
                title: "Direct",
                episodes: [("Direct Ep", "https://direct.example/ep.mp3")]
            ))
        }
        let model = makeModel(harness)
        await model.prepare()
        #expect(model.episodes.map(\.title) == ["Saved Local"])
        #expect(model.channel.title == "Seed Show")
        #expect(model.fetchFailed)
        #expect(FeedPoolWire.apiRecords().count == 1)
        #expect(FeedPoolWire.records().filter { !$0.path.hasPrefix("/api/v2/feeds/") }.isEmpty)

        // Page failure after an ok preview keeps the locally saved rows.
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: harness.url),
                ]))
            }
            if record.path.hasPrefix("/api/v2/feeds/") {
                return .text(500, "page down")
            }
            return .response(body: FeedPoolTestSupport.rssXML(
                title: "Direct Page", episodes: [("Fallback", "https://direct.example/f.mp3")]
            ))
        }
        let model2 = makeModel(harness)
        await model2.prepare()
        #expect(model2.episodes.map(\.title) == ["Saved Local"])
        #expect(model2.fetchFailed)
        #expect(FeedPoolWire.apiRecords().count == 2)
        #expect(FeedPoolWire.records().filter { !$0.path.hasPrefix("/api/v2/feeds/") }.isEmpty)

        // Retry after a total failure runs preview + page again.
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: harness.url),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    FeedPoolTestSupport.episodes(titles: [("Retry Pool", "https://cdn.example/retry.mp3")]),
                    nextCursor: nil
                ))
            }
            return .text(500, "unexpected")
        }
        let failed = makeModel(harness)
        FeedPoolWire.reset { _ in .text(503, "down") }
        await failed.prepare()
        #expect(failed.fetchFailed)
        #expect(failed.episodes.map(\.title) == ["Saved Local"])
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: harness.url),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    FeedPoolTestSupport.episodes(titles: [("Retry Pool", "https://cdn.example/retry.mp3")]),
                    nextCursor: nil
                ))
            }
            return .text(500, "unexpected")
        }
        await failed.retryFetch()
        #expect(!failed.fetchFailed)
        #expect(failed.episodes.map(\.title) == ["Retry Pool"])
        #expect(FeedPoolWire.apiRecords().count == 2)
        #expect(FeedPoolWire.records().filter { !$0.path.hasPrefix("/api/v2/feeds/") }.isEmpty)
    }

    @Test("Follow from Oldest writes preview newest, subscription and sync state atomically; null newest writes no episode")
    func poolFollow() async throws {
        let harness = try await makeHarness()
        defer { cleanup(harness) }
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(
                        url: harness.url,
                        newest: FeedPoolTestSupport.episode(
                            guid: "preview-newest",
                            enclosureUrl: "https://cdn.example/newest.mp3",
                            title: "  Preview Newest  "
                        ),
                        syncCursor: "cursor-preview"
                    ),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                let order = record.queryItems.first { $0.name == "order" }?.value
                if order == "oldest" {
                    return .response(body: FeedPoolTestSupport.episodesResponse(
                        FeedPoolTestSupport.episodes(titles: [("Oldest", "https://cdn.example/oldest.mp3")]),
                        nextCursor: nil
                    ))
                }
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    FeedPoolTestSupport.episodes(titles: [("Newest Page", "https://cdn.example/page.mp3")]),
                    nextCursor: "newest-2"
                ))
            }
            return .text(500, "unexpected")
        }
        let model = makeModel(harness)
        await model.prepare()
        model.isReversed = true
        await wait { model.showEpisodes.map(\.title) == ["Oldest"] }
        #expect(model.latestEpisode?.title == "Preview Newest")
        let inserted = await model.subscribe()
        #expect(inserted)
        let stored = try await harness.database.feedRepository().list(byRSSFeedURL: harness.url)
        #expect(stored.map(\.title) == ["Preview Newest"])
        #expect(stored.first?.guid == "preview-newest")
        let subscription = try #require(
            try await harness.database.subscriptionRepository().get(byRSSFeedURL: harness.url)
        )
        #expect(subscription.title == "Parity Show")
        let state = try #require(
            await harness.database.feedSyncStateRepository().get(rssFeedURL: harness.url)
        )
        #expect(state.feedId == "feed-1")
        #expect(state.syncCursor == "cursor-preview")
        let again = await model.subscribe()
        #expect(!again, "newest is already in the Inbox")
        #expect(FeedPoolWire.apiRecords().count == 3, "Follow makes no registration request")

        let nullHarness = try await makeHarness(url: "https://empty-newest.example/feed.xml")
        defer { cleanup(nullHarness) }
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(
                        url: nullHarness.url, feedId: "feed-null",
                        newest: nil, syncCursor: "cursor-null"
                    ),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-null/episodes" {
                return .response(body: FeedPoolTestSupport.episodesResponse([], nextCursor: nil))
            }
            return .text(500, "unexpected")
        }
        let emptyModel = makeModel(nullHarness)
        await emptyModel.prepare()
        let insertedEmpty = await emptyModel.subscribe()
        #expect(!insertedEmpty)
        #expect(try await nullHarness.database.feedRepository().list(byRSSFeedURL: nullHarness.url).isEmpty)
        let stateNull = try #require(
            await nullHarness.database.feedSyncStateRepository().get(rssFeedURL: nullHarness.url)
        )
        #expect(stateNull.feedId == "feed-null")
        #expect(stateNull.syncCursor == "cursor-null")
    }

    @Test("Follow after backend failure uses saved local episode and writes no sync state")
    func followAfterFailureUsesLocalEpisodeWithoutSyncState() async throws {
        let harness = try await makeHarness()
        defer { cleanup(harness) }
        try await harness.database.feedRepository().insertMany([
            FeedEpisodeRow(
                title: "Saved Direct Show",
                enclosureUrl: "https://direct.example/ep.mp3",
                pubDate: 1_700_000_000_000,
                rssFeedUrl: harness.url
            ),
        ])
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .text(503, "unavailable")
            }
            if record.path.hasPrefix("/api/v2/feeds/") {
                return .text(500, "unexpected pool page")
            }
            return .response(body: FeedPoolTestSupport.rssXML(
                title: "Direct Show",
                episodes: [("  Direct Ep  ", "https://direct.example/ep.mp3")]
            ))
        }
        let model = makeModel(harness)
        await model.prepare()
        #expect(FeedPoolWire.apiRecords().map(\.path) == ["/api/v2/feeds/preview"])
        #expect(FeedPoolWire.records().filter { !$0.path.hasPrefix("/api/v2/feeds/") }.isEmpty)
        #expect(model.episodes.map(\.title) == ["Saved Direct Show"])
        #expect(model.fetchFailed)
        let inserted = await model.subscribe()
        #expect(!inserted, "the saved local episode is already in the inbox")
        #expect(try await harness.database.feedSyncStateRepository().get(rssFeedURL: harness.url) == nil)
        #expect(try await harness.database.feedRepository().list(byRSSFeedURL: harness.url).count == 1)
        #expect(try await harness.database.subscriptionRepository().listAll().count == 1)
    }

    @Test("Cached pool view stops all further page/order/search GETs after logout or account switch")
    func cachedSessionCutsRequests() async throws {
        for change in ["logout", "aba"] {
            let harness = try await makeHarness()
            defer { cleanup(harness) }
            FeedPoolWire.reset { record in
                if record.path == "/api/v2/feeds/preview" {
                    return .response(body: FeedPoolTestSupport.previewResponse([
                        FeedPoolTestSupport.previewOK(url: harness.url),
                    ]))
                }
                if record.path == "/api/v2/feeds/feed-1/episodes" {
                    return .response(body: FeedPoolTestSupport.episodesResponse(
                        FeedPoolTestSupport.episodes(titles: [
                            ("Ep2", "https://cdn.example/ep2.mp3"),
                            ("Ep1", "https://cdn.example/ep1.mp3"),
                        ]),
                        nextCursor: "next-cursor"
                    ))
                }
                return .text(500, "unexpected")
            }
            let model = makeModel(harness)
            await model.prepare()
            let baseline = FeedPoolWire.records().count
            #expect(baseline == 2)
            switch change {
            case "logout":
                harness.auth.setCurrentUID(nil)
            default:
                harness.auth.setCurrentUID("uid-b")
                harness.auth.setCurrentUID("uid-a")
            }
            model.isReversed = true
            await model.loadMoreIfNeeded()
            await model.loadAllNewestForSearch()
            try? await Task.sleep(for: .milliseconds(100))
            #expect(FeedPoolWire.records().count == baseline, "\(change): no further requests")
            model.isReversed = false
            await model.loadMoreIfNeeded()
            #expect(FeedPoolWire.records().count == baseline, "\(change): newest also local/no request")
        }
    }

    @Test("In-flight pool page after logout is discarded and sends no fallback")
    func inFlightPageLogoutDiscarded() async throws {
        let harness = try await makeHarness()
        defer { cleanup(harness) }
        let pageGate = DispatchSemaphore(value: 0)
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: harness.url),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                let cursor = record.queryItems.first { $0.name == "cursor" }?.value
                if cursor == nil {
                    return .response(body: FeedPoolTestSupport.episodesResponse(
                        FeedPoolTestSupport.episodes(titles: [
                            ("Ep2", "https://cdn.example/ep2.mp3"),
                        ]),
                        nextCursor: "c2"
                    ))
                }
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    FeedPoolTestSupport.episodes(titles: [
                        ("Late", "https://cdn.example/late.mp3"),
                    ]),
                    nextCursor: nil
                )).gated(pageGate)
            }
            return .text(500, "unexpected")
        }
        let model = makeModel(harness)
        await model.prepare()
        let pageTask = Task { await model.loadMoreIfNeeded() }
        await wait { FeedPoolWire.apiRecords().count == 3 }
        harness.auth.setCurrentUID(nil)
        pageGate.signal()
        await pageTask.value
        try? await Task.sleep(for: .milliseconds(100))
        #expect(FeedPoolWire.records().count == 3, "no RSS fallback after logout")
        #expect(model.episodes.map(\.title) == ["Ep2"])
        #expect(!model.isLoadingMore)
        model.isReversed = true
        await model.loadMoreIfNeeded()
        await model.loadAllNewestForSearch()
        #expect(FeedPoolWire.records().count == 3)
    }

    @Test("Follow waits for in-flight preview and repeated taps serialize into one transaction")
    func followWaitsForPreviewAndSerializes() async throws {
        let harness = try await makeHarness()
        defer { cleanup(harness) }
        let previewGate = DispatchSemaphore(value: 0)
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(
                        url: harness.url,
                        newest: FeedPoolTestSupport.episode(
                            guid: "preview-newest",
                            enclosureUrl: "https://cdn.example/preview-newest.mp3",
                            title: "Preview Newest"
                        ),
                        syncCursor: "cursor-preview"
                    ),
                ])).gated(previewGate)
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    FeedPoolTestSupport.episodes(titles: [
                        ("Page Episode", "https://cdn.example/page.mp3"),
                    ]),
                    nextCursor: nil
                ))
            }
            return .text(500, "unexpected")
        }
        let model = makeModel(harness)
        let prepareTask = Task { await model.prepare() }
        await wait { FeedPoolWire.apiRecords().count == 1 }
        let first = Task { await model.subscribe() }
        let second = Task { await model.subscribe() }
        try? await Task.sleep(for: .milliseconds(100))
        #expect(try await harness.database.subscriptionRepository().listAll().isEmpty)
        #expect(await (try? harness.database.feedRepository().count()) == 0)
        #expect(try await harness.database.feedSyncStateRepository().listAll().isEmpty)
        previewGate.signal()
        await prepareTask.value
        let firstInserted = await first.value
        let secondInserted = await second.value
        #expect([firstInserted, secondInserted].filter { $0 }.count == 1)
        let episodes = try await harness.database.feedRepository().list(byRSSFeedURL: harness.url)
        #expect(episodes.map(\.title) == ["Preview Newest"])
        let state = try #require(
            await harness.database.feedSyncStateRepository().get(rssFeedURL: harness.url)
        )
        #expect(state.feedId == "feed-1")
        #expect(state.syncCursor == "cursor-preview")
        #expect(try await harness.database.subscriptionRepository().listAll().count == 1)
        #expect(FeedPoolWire.apiRecords().count == 2)
    }

    @Test("history_complete false keeps pool paging and never fetches RSS")
    func historyIncompleteKeepsPoolPaging() async throws {
        let harness = try await makeHarness()
        defer { cleanup(harness) }
        let pageGate = DispatchSemaphore(value: 0)
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: harness.url, historyComplete: false),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                let cursor = record.queryItems.first { $0.name == "cursor" }?.value
                if cursor == nil {
                    return .response(body: FeedPoolTestSupport.episodesResponse(
                        FeedPoolTestSupport.episodes(titles: [
                            ("Pool", "https://cdn.example/pool.mp3"),
                        ]),
                        nextCursor: "n2"
                    ))
                }
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    FeedPoolTestSupport.episodes(titles: [
                        ("Late Pool", "https://cdn.example/late-pool.mp3"),
                    ]),
                    nextCursor: nil
                )).gated(pageGate)
            }
            return .response(body: FeedPoolTestSupport.rssXML(
                title: "Direct Show",
                episodes: [
                    ("Direct New", "https://direct.example/new.mp3"),
                    ("Direct Old", "https://direct.example/old.mp3"),
                ]
            ))
        }
        let model = makeModel(harness)
        await model.prepare()
        try? await Task.sleep(for: .milliseconds(80))
        #expect(model.episodes.map(\.title) == ["Pool"])
        #expect(FeedPoolWire.records().filter { !$0.path.hasPrefix("/api/v2/feeds/") }.isEmpty)
        let lateTask = Task { await model.loadMoreIfNeeded() }
        await wait { FeedPoolWire.apiRecords().filter { $0.method == "GET" }.count == 2 }
        pageGate.signal()
        await lateTask.value
        await wait { model.episodes.map(\.title) == ["Pool", "Late Pool"] }
        #expect(model.episodes.map(\.title) == ["Pool", "Late Pool"])
        #expect(!model.fetchFailed)
        #expect(FeedPoolWire.records().filter { !$0.path.hasPrefix("/api/v2/feeds/") }.isEmpty)
    }

    @Test("Concurrent Oldest and Newest failures keep loaded rows and mark retryable without RSS")
    func concurrentFailuresKeepRowsAndMarkRetryable() async throws {
        let harness = try await makeHarness()
        defer { cleanup(harness) }
        let newestGate = DispatchSemaphore(value: 0)
        let oldestGate = DispatchSemaphore(value: 0)
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: harness.url),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                let order = record.queryItems.first { $0.name == "order" }?.value
                if order == "oldest" {
                    return .text(500, "oldest failed").gated(oldestGate)
                }
                let cursor = record.queryItems.first { $0.name == "cursor" }?.value
                if cursor == nil {
                    return .response(body: FeedPoolTestSupport.episodesResponse(
                        FeedPoolTestSupport.episodes(titles: [
                            ("Ep3", "https://cdn.example/ep3.mp3"),
                            ("Ep2", "https://cdn.example/ep2.mp3"),
                        ]),
                        nextCursor: "n2"
                    ))
                }
                return .text(500, "newest failed").gated(newestGate)
            }
            return .response(body: FeedPoolTestSupport.rssXML(
                title: "Direct Once",
                episodes: [("Only Direct", "https://direct.example/one.mp3")]
            ))
        }
        let model = makeModel(harness)
        await model.prepare()
        #expect(model.episodes.map(\.title) == ["Ep3", "Ep2"])
        let newestTask = Task { await model.loadMoreIfNeeded() }
        await wait { FeedPoolWire.apiRecords().filter { $0.method == "GET" }.count == 2 }
        model.isReversed = true
        await wait { FeedPoolWire.apiRecords().filter { $0.method == "GET" }.count == 3 }
        newestGate.signal()
        oldestGate.signal()
        await newestTask.value
        await wait { model.fetchFailed }
        try? await Task.sleep(for: .milliseconds(100))
        #expect(model.episodes.map(\.title) == ["Ep3", "Ep2"])
        #expect(model.fetchFailed)
        #expect(FeedPoolWire.records().filter { !$0.path.hasPrefix("/api/v2/feeds/") }.isEmpty)
    }

    @Test("First newest page already at the end makes both orders and search local-only")
    func singlePageCompleteLocal() async throws {
        let harness = try await makeHarness()
        defer { cleanup(harness) }
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: harness.url),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    FeedPoolTestSupport.episodes(titles: [
                        ("Ep2", "https://cdn.example/ep2.mp3"),
                        ("Ep1", "https://cdn.example/ep1.mp3"),
                    ]),
                    nextCursor: nil
                ))
            }
            return .text(500, "unexpected")
        }
        let model = makeModel(harness)
        await model.prepare()
        #expect(FeedPoolWire.records().count == 2)
        model.isReversed = true
        #expect(model.showEpisodes.map(\.title) == ["Ep1", "Ep2"])
        #expect(FeedPoolWire.records().count == 2)
        await model.loadMoreIfNeeded()
        await model.loadAllNewestForSearch()
        #expect(model.searchEpisodes.map(\.title) == ["Ep2", "Ep1"])
        model.isReversed = false
        #expect(model.showEpisodes.map(\.title) == ["Ep2", "Ep1"])
        #expect(FeedPoolWire.records().count == 2)
    }

    @Test("Completing Oldest pages makes the full list local in both orders and search")
    func oldestCompletionLocalBothOrders() async throws {
        let harness = try await makeHarness()
        defer { cleanup(harness) }
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: harness.url),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                let order = record.queryItems.first { $0.name == "order" }?.value
                let cursor = record.queryItems.first { $0.name == "cursor" }?.value
                if order == "oldest" {
                    if cursor == nil {
                        return .response(body: FeedPoolTestSupport.episodesResponse(
                            FeedPoolTestSupport.episodes(titles: [
                                ("Ep1", "https://cdn.example/ep1.mp3"),
                                ("Ep2", "https://cdn.example/ep2.mp3"),
                            ]),
                            nextCursor: "o2"
                        ))
                    }
                    return .response(body: FeedPoolTestSupport.episodesResponse(
                        FeedPoolTestSupport.episodes(titles: [
                            ("Ep3", "https://cdn.example/ep3.mp3"),
                            ("Ep4", "https://cdn.example/ep4.mp3"),
                        ]),
                        nextCursor: nil
                    ))
                }
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    FeedPoolTestSupport.episodes(titles: [
                        ("Ep4", "https://cdn.example/ep4.mp3"),
                        ("Ep3", "https://cdn.example/ep3.mp3"),
                    ]),
                    nextCursor: "n2"
                ))
            }
            return .text(500, "unexpected")
        }
        let model = makeModel(harness)
        await model.prepare()
        model.isReversed = true
        await wait { model.showEpisodes.map(\.title) == ["Ep1", "Ep2"] }
        await model.loadMoreIfNeeded()
        await wait { model.showEpisodes.map(\.title) == ["Ep1", "Ep2", "Ep3", "Ep4"] }
        let baseline = FeedPoolWire.records().count
        #expect(baseline == 4)
        model.isReversed = false
        #expect(model.showEpisodes.map(\.title) == ["Ep4", "Ep3", "Ep2", "Ep1"])
        await model.loadAllNewestForSearch()
        #expect(model.searchEpisodes.map(\.title) == ["Ep4", "Ep3", "Ep2", "Ep1"])
        await model.loadMoreIfNeeded()
        model.isReversed = true
        #expect(model.showEpisodes.map(\.title) == ["Ep1", "Ep2", "Ep3", "Ep4"])
        #expect(FeedPoolWire.records().count == baseline)
    }

    @Test("Oldest-mode search shows independent newest pages and ignores a late Oldest page")
    func oldestSearchUsesIndependentNewestResults() async throws {
        let harness = try await makeHarness()
        defer { cleanup(harness) }
        let oldestGate = DispatchSemaphore(value: 0)
        let lastPageGate = DispatchSemaphore(value: 0)
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: harness.url),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                let order = record.queryItems.first { $0.name == "order" }?.value
                let cursor = record.queryItems.first { $0.name == "cursor" }?.value
                if order == "oldest" {
                    return .response(body: FeedPoolTestSupport.episodesResponse(
                        FeedPoolTestSupport.episodes(titles: [
                            ("Ep1", "https://cdn.example/ep1.mp3"),
                            ("Ep2", "https://cdn.example/ep2.mp3"),
                        ]),
                        nextCursor: "o2"
                    )).gated(oldestGate)
                }
                switch cursor {
                case nil:
                    return .response(body: FeedPoolTestSupport.episodesResponse(
                        FeedPoolTestSupport.episodes(titles: [
                            ("Ep5", "https://cdn.example/ep5.mp3"),
                            ("Ep4", "https://cdn.example/ep4.mp3"),
                        ]),
                        nextCursor: "n2"
                    ))
                case "n2":
                    return .response(body: FeedPoolTestSupport.episodesResponse(
                        FeedPoolTestSupport.episodes(titles: [
                            ("Ep3", "https://cdn.example/ep3.mp3"),
                            ("Ep2", "https://cdn.example/ep2.mp3"),
                        ]),
                        nextCursor: "n3"
                    ))
                default:
                    return .response(body: FeedPoolTestSupport.episodesResponse(
                        FeedPoolTestSupport.episodes(titles: [
                            ("Ep1", "https://cdn.example/ep1.mp3"),
                        ]),
                        nextCursor: nil
                    )).gated(lastPageGate)
                }
            }
            return .text(500, "unexpected")
        }
        let model = makeModel(harness)
        await model.prepare()
        model.isReversed = true
        await wait { FeedPoolWire.apiRecords().filter { $0.queryItems.first { $0.name == "order" }?.value == "oldest" }.count == 1 }
        let searchTask = Task { await model.loadAllNewestForSearch() }
        await wait {
            FeedPoolWire.apiRecords().contains {
                $0.queryItems.first { $0.name == "cursor" }?.value == "n3"
            }
        }
        #expect(model.searchResultsActive)
        #expect(model.searchEpisodes.map(\.title) == ["Ep5", "Ep4", "Ep3", "Ep2"])
        lastPageGate.signal()
        await searchTask.value
        #expect(model.searchEpisodes.map(\.title) == ["Ep5", "Ep4", "Ep3", "Ep2", "Ep1"])
        #expect(model.showEpisodes.map(\.title) == ["Ep1", "Ep2", "Ep3", "Ep4", "Ep5"])
        let requestsAfterSearch = FeedPoolWire.records().count
        oldestGate.signal()
        try? await Task.sleep(for: .milliseconds(150))
        #expect(model.searchEpisodes.map(\.title) == ["Ep5", "Ep4", "Ep3", "Ep2", "Ep1"])
        #expect(model.showEpisodes.map(\.title) == ["Ep1", "Ep2", "Ep3", "Ep4", "Ep5"])
        #expect(FeedPoolWire.records().count == requestsAfterSearch)
    }

    @Test("Cyclic cursor stops search paging, keeps loaded rows and never fetches RSS")
    func cyclicCursorStopsWithoutDirectRSS() async throws {
        let harness = try await makeHarness()
        defer { cleanup(harness) }
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: harness.url),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                let cursor = record.queryItems.first { $0.name == "cursor" }?.value
                switch cursor {
                case nil:
                    return .response(body: FeedPoolTestSupport.episodesResponse(
                        FeedPoolTestSupport.episodes(titles: [
                            ("EpA", "https://cdn.example/a.mp3"),
                        ]),
                        nextCursor: "cA"
                    ))
                case "cA":
                    return .response(body: FeedPoolTestSupport.episodesResponse(
                        FeedPoolTestSupport.episodes(titles: [
                            ("EpB", "https://cdn.example/b.mp3"),
                        ]),
                        nextCursor: "cB"
                    ))
                default:
                    return .response(body: FeedPoolTestSupport.episodesResponse(
                        FeedPoolTestSupport.episodes(titles: [
                            ("EpC", "https://cdn.example/c.mp3"),
                        ]),
                        nextCursor: "cA"
                    ))
                }
            }
            return .response(body: FeedPoolTestSupport.rssXML(
                title: "Cycle Direct",
                episodes: [
                    ("Direct 1", "https://direct.example/1.mp3"),
                    ("Direct 2", "https://direct.example/2.mp3"),
                ]
            ))
        }
        let model = makeModel(harness)
        await model.prepare()
        await model.loadAllNewestForSearch()
        let getCursors = FeedPoolWire.apiRecords()
            .filter { $0.method == "GET" }
            .compactMap { $0.queryItems.first { $0.name == "cursor" }?.value }
        #expect(getCursors == ["cA", "cB"])
        #expect(FeedPoolWire.apiRecords().filter { $0.method == "GET" }.count == 3)
        #expect(FeedPoolWire.records().filter { !$0.path.hasPrefix("/api/v2/feeds/") }.isEmpty)
        #expect(model.episodes.map(\.title) == ["EpA", "EpB", "EpC"])
        #expect(model.searchEpisodes.map(\.title) == ["EpA", "EpB", "EpC"])
        #expect(model.fetchFailed)
    }

    @Test("Single preview with wrong answer URL marks retryable and never fetches RSS")
    func singlePreviewWrongURLMarksRetryable() async throws {
        let harness = try await makeHarness()
        defer { cleanup(harness) }
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: "https://wrong.example/feed.xml"),
                ]))
            }
            if record.path.hasPrefix("/api/v2/feeds/") {
                return .text(500, "episodes must not be requested")
            }
            return .response(body: FeedPoolTestSupport.rssXML(
                title: "URL Fallback",
                episodes: [("Direct Ep", "https://direct.example/ep.mp3")]
            ))
        }
        let model = makeModel(harness)
        await model.prepare()
        #expect(model.episodes.isEmpty)
        #expect(model.channel.title == "Seed Show")
        #expect(model.fetchFailed)
        #expect(FeedPoolWire.apiRecords().filter { $0.method == "GET" }.isEmpty)
        #expect(FeedPoolWire.records().filter { !$0.path.hasPrefix("/api/v2/feeds/") }.isEmpty)
    }

    @Test("ChannelSessionStore isolates context, UID and auth generation")
    func sessionStoreIdentityIsolation() async throws {
        let box = try await FeedPoolTestSupport.makeContext()
        defer { box.close() }
        let url = "https://store.example/feed.xml"
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: url),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    FeedPoolTestSupport.episodes(titles: [
                        ("Store Ep", "https://cdn.example/store.mp3"),
                    ]),
                    nextCursor: "c2"
                ))
            }
            return .text(500, "unexpected")
        }
        let store = ChannelSessionStore()
        let first = store.entry(
            context: box.context, rssFeedURL: url,
            seed: SubscriptionRow(rssFeedUrl: url, title: "Seed")
        )
        #expect(first.isNew)
        await first.model.prepare()
        let baseline = FeedPoolWire.records().count
        let hit = store.entry(context: box.context, rssFeedURL: url)
        #expect(!hit.isNew)
        #expect(hit.model === first.model)
        #expect(FeedPoolWire.records().count == baseline)

        box.auth.setCurrentUID(nil)
        let loggedOut = store.entry(context: box.context, rssFeedURL: url)
        #expect(loggedOut.isNew)
        #expect(loggedOut.model !== first.model)
        #expect(FeedPoolWire.records().count == baseline, "old tasks cancelled, no fetch on cache miss")

        box.auth.setCurrentUID("uid-a")
        let signedIn = store.entry(context: box.context, rssFeedURL: url)
        #expect(signedIn.isNew)
        box.auth.setCurrentUID("uid-b")
        box.auth.setCurrentUID("uid-a")
        let switchedBack = store.entry(context: box.context, rssFeedURL: url)
        #expect(switchedBack.isNew, "A→B→A generation differs")
        let cachedAgain = store.entry(context: box.context, rssFeedURL: url)
        #expect(!cachedAgain.isNew)
        #expect(cachedAgain.model === switchedBack.model)
        #expect(FeedPoolWire.records().count == baseline)
    }


    @Test("Late Oldest first-page failure after newest search completes is ignored without direct fallback")
    func lateOldestFirstFailureAfterSearchComplete() async throws {
        let harness = try await makeHarness()
        defer { cleanup(harness) }
        let oldestGate = DispatchSemaphore(value: 0)
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: harness.url),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                let order = record.queryItems.first { $0.name == "order" }?.value
                let cursor = record.queryItems.first { $0.name == "cursor" }?.value
                if order == "oldest" {
                    return .text(503, "oldest first failed").gated(oldestGate)
                }
                if cursor == nil {
                    return .response(body: FeedPoolTestSupport.episodesResponse(
                        FeedPoolTestSupport.episodes(titles: [
                            ("Ep3", "https://cdn.example/ep3.mp3"),
                            ("Ep2", "https://cdn.example/ep2.mp3"),
                        ]),
                        nextCursor: "n2"
                    ))
                }
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    FeedPoolTestSupport.episodes(titles: [
                        ("Ep1", "https://cdn.example/ep1.mp3"),
                    ]),
                    nextCursor: nil
                ))
            }
            return .text(500, "unexpected direct RSS")
        }
        let model = makeModel(harness)
        await model.prepare()
        model.isReversed = true
        await wait {
            FeedPoolWire.apiRecords().contains {
                $0.queryItems.first { $0.name == "order" }?.value == "oldest"
            }
        }
        let searchTask = Task { await model.loadAllNewestForSearch() }
        await searchTask.value
        #expect(model.searchEpisodes.map(\.title) == ["Ep3", "Ep2", "Ep1"])
        #expect(model.showEpisodes.map(\.title) == ["Ep1", "Ep2", "Ep3"])
        let baseline = FeedPoolWire.records().count
        oldestGate.signal()
        try? await Task.sleep(for: .milliseconds(150))
        #expect(FeedPoolWire.records().count == baseline, "late failure sends no direct fallback")
        #expect(FeedPoolWire.records().filter { !$0.path.hasPrefix("/api/v2/feeds/") }.isEmpty)
        #expect(model.searchEpisodes.map(\.title) == ["Ep3", "Ep2", "Ep1"])
        #expect(model.showEpisodes.map(\.title) == ["Ep1", "Ep2", "Ep3"])
        model.isReversed = false
        #expect(model.showEpisodes.map(\.title) == ["Ep3", "Ep2", "Ep1"])
        #expect(FeedPoolWire.records().count == baseline)
    }

    @Test("Late Oldest continuation failure after newest search completes is ignored and keeps cursors")
    func lateOldestNextFailureAfterSearchComplete() async throws {
        let harness = try await makeHarness()
        defer { cleanup(harness) }
        let nextGate = DispatchSemaphore(value: 0)
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: harness.url),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                let order = record.queryItems.first { $0.name == "order" }?.value
                let cursor = record.queryItems.first { $0.name == "cursor" }?.value
                if order == "oldest" {
                    if cursor == nil {
                        return .response(body: FeedPoolTestSupport.episodesResponse(
                            FeedPoolTestSupport.episodes(titles: [
                                ("Ep1", "https://cdn.example/ep1.mp3"),
                                ("Ep2", "https://cdn.example/ep2.mp3"),
                            ]),
                            nextCursor: "o2"
                        ))
                    }
                    return .text(200, "not json").gated(nextGate)
                }
                if cursor == nil {
                    return .response(body: FeedPoolTestSupport.episodesResponse(
                        FeedPoolTestSupport.episodes(titles: [
                            ("Ep4", "https://cdn.example/ep4.mp3"),
                            ("Ep3", "https://cdn.example/ep3.mp3"),
                        ]),
                        nextCursor: "n2"
                    ))
                }
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    FeedPoolTestSupport.episodes(titles: [
                        ("Ep2", "https://cdn.example/ep2.mp3"),
                        ("Ep1", "https://cdn.example/ep1.mp3"),
                    ]),
                    nextCursor: nil
                ))
            }
            return .text(500, "unexpected direct RSS")
        }
        let model = makeModel(harness)
        await model.prepare()
        model.isReversed = true
        await wait { model.showEpisodes.map(\.title) == ["Ep1", "Ep2"] }
        let moreTask = Task { await model.loadMoreIfNeeded() }
        await wait {
            FeedPoolWire.apiRecords().contains {
                $0.queryItems.first { $0.name == "order" }?.value == "oldest"
                    && $0.queryItems.first { $0.name == "cursor" }?.value == "o2"
            }
        }
        let searchTask = Task { await model.loadAllNewestForSearch() }
        await searchTask.value
        #expect(model.searchEpisodes.map(\.title) == ["Ep4", "Ep3", "Ep2", "Ep1"])
        let baseline = FeedPoolWire.records().count
        nextGate.signal()
        await moreTask.value
        try? await Task.sleep(for: .milliseconds(100))
        #expect(FeedPoolWire.records().count == baseline, "late failure sends no direct fallback")
        #expect(FeedPoolWire.records().filter { !$0.path.hasPrefix("/api/v2/feeds/") }.isEmpty)
        #expect(model.searchEpisodes.map(\.title) == ["Ep4", "Ep3", "Ep2", "Ep1"])
        model.isReversed = false
        #expect(model.showEpisodes.map(\.title) == ["Ep4", "Ep3", "Ep2", "Ep1"])
        model.isReversed = true
        #expect(model.showEpisodes.map(\.title) == ["Ep1", "Ep2", "Ep3", "Ep4"])
        await model.loadMoreIfNeeded()
        #expect(FeedPoolWire.records().count == baseline)
    }

    @Test("Late Oldest failure during search keeps loaded rows and marks retryable without RSS")
    func lateOldestFailureDuringSearchKeepsRows() async throws {
        let harness = try await makeHarness()
        defer { cleanup(harness) }
        let nextGate = DispatchSemaphore(value: 0)
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: harness.url, historyComplete: false),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                let order = record.queryItems.first { $0.name == "order" }?.value
                let cursor = record.queryItems.first { $0.name == "cursor" }?.value
                if order == "oldest" {
                    if cursor == nil {
                        return .response(body: FeedPoolTestSupport.episodesResponse(
                            FeedPoolTestSupport.episodes(titles: [
                                ("Old 1", "https://cdn.example/old1.mp3"),
                                ("Old 2", "https://cdn.example/old2.mp3"),
                            ]),
                            nextCursor: "o2"
                        ))
                    }
                    return .text(503, "late oldest next failure").gated(nextGate)
                }
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    FeedPoolTestSupport.episodes(titles: [
                        ("New 2", "https://cdn.example/new2.mp3"),
                        ("New 1", "https://cdn.example/new1.mp3"),
                    ]),
                    nextCursor: nil
                ))
            }
            return .text(500, "background direct down")
        }
        let model = makeModel(harness)
        await model.prepare()
        await wait { !model.isLoading && model.episodes.map(\.title) == ["New 2", "New 1"] }
        model.isReversed = true
        await wait { model.showEpisodes.map(\.title) == ["Old 1", "Old 2"] }
        let moreTask = Task { await model.loadMoreIfNeeded() }
        await wait {
            FeedPoolWire.apiRecords().contains {
                $0.queryItems.first { $0.name == "order" }?.value == "oldest"
                    && $0.queryItems.first { $0.name == "cursor" }?.value == "o2"
            }
        }
        let searchTask = Task { await model.loadAllNewestForSearch() }
        await searchTask.value
        #expect(model.searchResultsActive)
        let baseline = FeedPoolWire.records().count
        nextGate.signal()
        await moreTask.value
        await wait { model.fetchFailed }
        try? await Task.sleep(for: .milliseconds(100))
        #expect(FeedPoolWire.records().count == baseline, "failure must not trigger RSS or more requests")
        #expect(FeedPoolWire.records().filter { !$0.path.hasPrefix("/api/v2/feeds/") }.isEmpty)
        model.endSearch()
        #expect(!model.searchResultsActive)
        await model.loadMoreIfNeeded()
        #expect(FeedPoolWire.records().filter { !$0.path.hasPrefix("/api/v2/feeds/") }.isEmpty)
        #expect(model.fetchFailed)
        #expect(model.showEpisodes.map(\.title) == ["Old 1", "Old 2"])
    }

    @Test("Follow during a failing background page commits trusted preview and never fetches RSS")
    func followDuringFailingPageUsesTrustedPreview() async throws {
        let harness = try await makeHarness()
        defer { cleanup(harness) }
        let nextGate = DispatchSemaphore(value: 0)
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(
                        url: harness.url,
                        newest: FeedPoolTestSupport.episode(
                            guid: "preview-newest",
                            enclosureUrl: "https://cdn.example/preview-newest.mp3",
                            title: "Preview Newest"
                        ),
                        historyComplete: false,
                        syncCursor: "cursor-preview"
                    ),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                let order = record.queryItems.first { $0.name == "order" }?.value
                let cursor = record.queryItems.first { $0.name == "cursor" }?.value
                if order == "oldest" {
                    if cursor == nil {
                        return .response(body: FeedPoolTestSupport.episodesResponse(
                            FeedPoolTestSupport.episodes(titles: [
                                ("Old 1", "https://cdn.example/old1.mp3"),
                                ("Old 2", "https://cdn.example/old2.mp3"),
                            ]),
                            nextCursor: "o2"
                        ))
                    }
                    return .text(503, "oldest next down").gated(nextGate)
                }
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    FeedPoolTestSupport.episodes(titles: [
                        ("New 2", "https://cdn.example/new2.mp3"),
                        ("New 1", "https://cdn.example/new1.mp3"),
                    ]),
                    nextCursor: nil
                ))
            }
            return .response(body: FeedPoolTestSupport.rssXML(
                title: "Direct Follow",
                episodes: [("Direct Latest", "https://direct.example/latest.mp3")]
            ))
        }
        let model = makeModel(harness)
        await model.prepare()
        model.isReversed = true
        await wait { model.showEpisodes.map(\.title) == ["Old 1", "Old 2"] }
        let moreTask = Task { await model.loadMoreIfNeeded() }
        await wait {
            FeedPoolWire.apiRecords().contains {
                $0.queryItems.first { $0.name == "order" }?.value == "oldest"
                    && $0.queryItems.first { $0.name == "cursor" }?.value == "o2"
            }
        }
        let followTask = Task { await model.subscribe() }
        let inserted = await followTask.value
        #expect(inserted)
        let stored = try await harness.database.feedRepository().list(byRSSFeedURL: harness.url)
        #expect(stored.map(\.title) == ["Preview Newest"])
        #expect(stored.first?.enclosureUrl == "https://cdn.example/preview-newest.mp3")
        let state = try #require(
            await harness.database.feedSyncStateRepository().get(rssFeedURL: harness.url)
        )
        #expect(state.feedId == "feed-1")
        #expect(state.syncCursor == "cursor-preview")
        nextGate.signal()
        await moreTask.value
        await wait { model.fetchFailed }
        #expect(model.showEpisodes.map(\.title) == ["Old 1", "Old 2"])
        #expect(FeedPoolWire.records().filter { !$0.path.hasPrefix("/api/v2/feeds/") }.isEmpty)
    }

    @Test("Closing search keeps loaded pool rows after a backend failure and never fetches RSS")
    func closingSearchKeepsRowsAfterBackendFailure() async throws {
        let box = try await FeedPoolTestSupport.makeContext()
        let url = "https://search-takeover.example/feed.xml"
        defer {
            ChannelSessionStore.shared.remove(rssFeedURL: url)
            box.close()
        }
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: url),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                let cursor = record.queryItems.first { $0.name == "cursor" }?.value
                if cursor == nil {
                    return .response(body: FeedPoolTestSupport.episodesResponse(
                        FeedPoolTestSupport.episodes(titles: [
                            ("Ep3", "https://cdn.example/ep3.mp3"),
                            ("Ep2", "https://cdn.example/ep2.mp3"),
                        ]),
                        nextCursor: "n2"
                    ))
                }
                return .text(503, "second page down")
            }
            return .response(body: FeedPoolTestSupport.rssXML(
                title: "Direct Search",
                episodes: [
                    ("Direct 1", "https://direct.example/1.mp3"),
                    ("Direct 2", "https://direct.example/2.mp3"),
                ]
            ))
        }
        let entry = ChannelSessionStore.shared.entry(
            context: box.context, rssFeedURL: url,
            seed: SubscriptionRow(rssFeedUrl: url, title: "Seed")
        )
        let model = entry.model
        await model.prepare()
        #expect(model.episodes.map(\.title) == ["Ep3", "Ep2"])
        let search = ChannelSearchViewController(
            context: box.context, rssFeedURL: url, searchText: ""
        )
        search.loadViewIfNeeded()
        await wait { model.fetchFailed }
        search.viewWillDisappear(false)
        #expect(!model.searchResultsActive)
        #expect(model.episodes.map(\.title) == ["Ep3", "Ep2"],
                "loaded pool rows stay visible after the failure")
        #expect(!model.isLoading && !model.isLoadingMore)
        #expect(FeedPoolWire.records().filter { !$0.path.hasPrefix("/api/v2/feeds/") }.isEmpty)
    }

    @Test("Closing search clears display state so Oldest loads after failed background direct fallback")
    func closingSearchReleasesOldestLoading() async throws {
        let box = try await FeedPoolTestSupport.makeContext()
        let url = "https://search-exit.example/feed.xml"
        defer {
            ChannelSessionStore.shared.remove(rssFeedURL: url)
            box.close()
        }
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: url, historyComplete: false),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                let order = record.queryItems.first { $0.name == "order" }?.value
                let cursor = record.queryItems.first { $0.name == "cursor" }?.value
                if order == "oldest" {
                    if cursor == nil {
                        return .response(body: FeedPoolTestSupport.episodesResponse(
                            FeedPoolTestSupport.episodes(titles: [
                                ("Old 1", "https://cdn.example/old1.mp3"),
                                ("Old 2", "https://cdn.example/old2.mp3"),
                            ]),
                            nextCursor: "o2"
                        ))
                    }
                    return .response(body: FeedPoolTestSupport.episodesResponse(
                        FeedPoolTestSupport.episodes(titles: [
                            ("Old 3", "https://cdn.example/old3.mp3"),
                        ]),
                        nextCursor: nil
                    ))
                }
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    FeedPoolTestSupport.episodes(titles: [
                        ("New 2", "https://cdn.example/new2.mp3"),
                        ("New 1", "https://cdn.example/new1.mp3"),
                    ]),
                    nextCursor: nil
                ))
            }
            return .text(500, "background direct down")
        }
        let entry = ChannelSessionStore.shared.entry(
            context: box.context, rssFeedURL: url,
            seed: SubscriptionRow(rssFeedUrl: url, title: "Seed")
        )
        let model = entry.model
        await model.prepare()
        await wait { FeedPoolWire.records().contains { !$0.path.hasPrefix("/api/v2/feeds/") } }
        try? await Task.sleep(for: .milliseconds(100))
        let search = ChannelSearchViewController(
            context: box.context, rssFeedURL: url, searchText: ""
        )
        search.loadViewIfNeeded()
        await wait { model.searchResultsActive }
        search.viewWillDisappear(false)
        #expect(!model.searchResultsActive)
        model.isReversed = true
        await wait { model.showEpisodes.map(\.title) == ["Old 1", "Old 2"] }
        #expect(model.showEpisodes.map(\.title) == ["Old 1", "Old 2"])
        await model.loadMoreIfNeeded()
        await wait { model.showEpisodes.map(\.title) == ["Old 1", "Old 2", "Old 3"] }
        #expect(model.showEpisodes.map(\.title) == ["Old 1", "Old 2", "Old 3"])
        let oldestRequests = FeedPoolWire.apiRecords().filter {
            $0.method == "GET"
                && $0.queryItems.first { $0.name == "order" }?.value == "oldest"
        }
        #expect(oldestRequests.count == 2)
    }

    @Test("ChannelSearchViewController in Oldest mode displays newest search pages and ignores late Oldest")
    func searchControllerOldestMode() async throws {
        let box = try await FeedPoolTestSupport.makeContext()
        let url = "https://search-controller.example/feed.xml"
        defer {
            ChannelSessionStore.shared.remove(rssFeedURL: url)
            box.close()
        }
        let oldestGate = DispatchSemaphore(value: 0)
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: url),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                let order = record.queryItems.first { $0.name == "order" }?.value
                let cursor = record.queryItems.first { $0.name == "cursor" }?.value
                if order == "oldest" {
                    return .response(body: FeedPoolTestSupport.episodesResponse(
                        FeedPoolTestSupport.episodes(titles: [
                            ("Oldest", "https://cdn.example/oldest.mp3"),
                        ]),
                        nextCursor: nil
                    )).gated(oldestGate)
                }
                if cursor == nil {
                    return .response(body: FeedPoolTestSupport.episodesResponse(
                        FeedPoolTestSupport.episodes(titles: [
                            ("Ep5", "https://cdn.example/ep5.mp3"),
                            ("Ep4", "https://cdn.example/ep4.mp3"),
                        ]),
                        nextCursor: "n2"
                    ))
                }
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    FeedPoolTestSupport.episodes(titles: [
                        ("Ep3", "https://cdn.example/ep3.mp3"),
                    ]),
                    nextCursor: nil
                ))
            }
            return .text(500, "unexpected")
        }
        let entry = ChannelSessionStore.shared.entry(
            context: box.context, rssFeedURL: url,
            seed: SubscriptionRow(rssFeedUrl: url, title: "Seed")
        )
        await entry.model.prepare()
        entry.model.isReversed = true
        await wait {
            FeedPoolWire.apiRecords().contains {
                $0.queryItems.first { $0.name == "order" }?.value == "oldest"
            }
        }
        let search = ChannelSearchViewController(
            context: box.context, rssFeedURL: url, searchText: "Ep3"
        )
        search.loadViewIfNeeded()
        await wait { search.displayedEpisodes.map(\.title) == ["Ep3"] }
        #expect(search.displayedEpisodes.map(\.title) == ["Ep3"])
        oldestGate.signal()
        try? await Task.sleep(for: .milliseconds(150))
        #expect(search.displayedEpisodes.map(\.title) == ["Ep3"])
    }

    @Test("Preview fills missing channel metadata while keeping seed artwork and existing values")
    func previewFillsMissingMetadataWithArtwork() async throws {
        let harness = try await makeHarness()
        defer { cleanup(harness) }
        let seedArtwork = "https://seed.example/art.jpg"
        let seed = SubscriptionRow(
            rssFeedUrl: harness.url, title: "Seed Show", imageUrl: seedArtwork
        )
        let model = ChannelViewModel(
            rssFeedURL: harness.url,
            seed: seed,
            fetcher: harness.rss,
            subscriptions: harness.database.subscriptionRepository(),
            feeds: harness.database.feedRepository(),
            api: harness.api,
            auth: harness.auth,
        )
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(
                        url: harness.url,
                        channel: [
                            "title": "Feed Title",
                            "description": "Full feed description\nwith a second line",
                            "image_url": "https://feed.example/art.jpg",
                            "link": "https://feed.example/show",
                            "categories": ["Tech", "Science"],
                            "author": "Feed Author",
                            "email": "feed@example.test",
                        ]
                    ),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                return .response(body: FeedPoolTestSupport.episodesResponse([], nextCursor: nil))
            }
            return .text(500, "unexpected")
        }
        await model.prepare()
        #expect(model.channel.imageUrl == seedArtwork, "existing artwork rule keeps seed artwork")
        #expect(model.channel.title == "Seed Show")
        #expect(model.channel.description == "Full feed description\nwith a second line")
        #expect(model.channel.author == "Feed Author")
        #expect(model.channel.link == "https://feed.example/show")
        #expect(model.channel.categories == "Tech,Science")
        #expect(model.channel.email == "feed@example.test")
        #expect(model.channel.lastUpdated == 1_765_022_400_000)

        // A non-empty seed value is never replaced by an empty feed value.
        let fullSeed = SubscriptionRow(
            rssFeedUrl: harness.url,
            title: "Seed Show",
            description: "Seed description",
            imageUrl: seedArtwork,
            link: "https://seed.example/link",
            categories: "SeedCat",
            author: "Seed Author",
            email: "seed@example.test"
        )
        let preserved = ChannelViewModel(
            rssFeedURL: harness.url,
            seed: fullSeed,
            fetcher: harness.rss,
            subscriptions: harness.database.subscriptionRepository(),
            feeds: harness.database.feedRepository(),
            api: harness.api,
            auth: harness.auth,
        )
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(
                        url: harness.url,
                        channel: [
                            "title": "Feed Title",
                            "description": "",
                            "image_url": "https://feed.example/art.jpg",
                            "link": "",
                            "categories": [],
                            "author": "",
                            "email": "",
                        ]
                    ),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                return .response(body: FeedPoolTestSupport.episodesResponse([], nextCursor: nil))
            }
            return .text(500, "unexpected")
        }
        await preserved.prepare()
        #expect(preserved.channel.imageUrl == seedArtwork)
        #expect(preserved.channel.title == "Seed Show")
        #expect(preserved.channel.description == "Seed description")
        #expect(preserved.channel.author == "Seed Author")
        #expect(preserved.channel.link == "https://seed.example/link")
        #expect(preserved.channel.categories == "SeedCat")
        #expect(preserved.channel.email == "seed@example.test")
    }

    @Test("Local boundary RSS fills missing channel metadata while keeping seed artwork")
    func localBoundaryRSSFillsMissingMetadataWithArtwork() async throws {
        for signedIn in [false, true] {
        let localURL = "http://localhost:8080/feed.xml"
        let harness = try await makeHarness(url: localURL, signedIn: signedIn)
        defer { cleanup(harness) }
        let seedArtwork = "https://seed.example/art.jpg"
        let model = ChannelViewModel(
            rssFeedURL: localURL,
            seed: SubscriptionRow(
                rssFeedUrl: localURL, title: "Seed Show", imageUrl: seedArtwork
            ),
            fetcher: harness.rss,
            subscriptions: harness.database.subscriptionRepository(),
            feeds: harness.database.feedRepository(),
            api: harness.api,
            auth: harness.auth,
        )
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
        <channel>
          <title>Direct Feed Show</title>
          <description>Direct feed channel notes</description>
          <link>https://direct.example/show</link>
          <category>News</category>
          <category>Tech</category>
          <itunes:author>Direct Author</itunes:author>
          <itunes:owner><itunes:email>direct@example.test</itunes:email></itunes:owner>
          <image><url>https://direct.example/art.jpg</url></image>
          <item>
            <title>Direct Episode</title>
            <description>Episode notes</description>
            <enclosure url="https://direct.example/ep.mp3" length="1" type="audio/mpeg"/>
            <pubDate>Tue, 14 Nov 2023 22:13:20 GMT</pubDate>
          </item>
        </channel>
        </rss>
        """
        FeedPoolWire.reset { record in
            if record.path.hasPrefix("/api/v2/feeds/") {
                Issue.record("local boundary address must not call the pool API")
                return .text(500, "unexpected")
            }
            return .response(
                body: Data(xml.utf8),
                headers: ["Content-Type": "application/rss+xml"]
            )
        }
        await model.prepare()
        #expect(model.channel.imageUrl == seedArtwork)
        #expect(model.channel.title == "Seed Show")
        #expect(model.channel.description == "Direct feed channel notes")
        #expect(model.channel.author == "Direct Author")
        #expect(model.channel.link == "https://direct.example/show")
        #expect(model.channel.categories == "News,Tech")
        #expect(model.channel.email == "direct@example.test")
        #expect(model.episodes.map(\.title) == ["Direct Episode"])
        #expect(FeedPoolWire.apiRecords().isEmpty)
        }
    }

}
