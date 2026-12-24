import Foundation
import Testing
import UIKit
import AnycastKit
@testable import Anycast

private nonisolated final class AlternativesLocked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<Result>(_ body: (inout Value) -> Result) -> Result {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }

    var current: Value { withLock { $0 } }
}

@Suite(.serialized)
@MainActor
struct ChannelAlternativesTests {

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
        signedIn: Bool = false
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
        seedTitle: String? = "Dead Show",
        seedAuthor: String? = "Seed Author",
        country: String = "US"
    ) -> ChannelViewModel {
        ChannelViewModel(
            rssFeedURL: harness.url,
            seed: SubscriptionRow(
                rssFeedUrl: harness.url, title: seedTitle, author: seedAuthor
            ),
            fetcher: harness.rss,
            subscriptions: harness.database.subscriptionRepository(),
            feeds: harness.database.feedRepository(),
            api: harness.api,
            auth: harness.auth,
            countryProvider: { country }
        )
    }

    nonisolated private static func jsonData(_ object: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    nonisolated private static func channelJSON(
        feedURL: String,
        title: String,
        author: String,
        description: String = "Channel description",
        imageURL: String = "https://cdn.example/alt.jpg",
        link: String = "https://example.test/alt",
        categories: [String] = ["Tech", "Science"],
        email: String? = "alt@example.test",
        health: String = "healthy"
    ) -> [String: Any] {
        var object: [String: Any] = [
            "feed_url": feedURL,
            "title": title,
            "description": description,
            "image_url": imageURL,
            "link": link,
            "categories": categories,
            "author": author,
            "apple_id": NSNull(),
            "podcast_guid": NSNull(),
            "episode_count": NSNull(),
            "latest_episode_at": NSNull(),
            "health": health,
        ]
        if let email { object["email"] = email }
        return object
    }

    nonisolated private static func alternativesBody(
        status: String = "ok", channels: [[String: Any]]
    ) -> Data {
        jsonData(["status": status, "channels": channels, "next_cursor": NSNull()])
    }

    nonisolated private static let recoveredRSS = """
    <?xml version="1.0" encoding="UTF-8"?>
    <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
    <channel>
      <title>Recovered Show</title>
      <description>Recovered description</description>
      <link>https://recovered.example/show</link>
      <itunes:author>Recovered Author</itunes:author>
      <item>
        <title>Recovered Episode</title>
        <description>Recovered notes</description>
        <enclosure url="https://recovered.example/ep.mp3" length="1" type="audio/mpeg"/>
        <pubDate>Tue, 14 Nov 2023 22:13:20 GMT</pubDate>
      </item>
    </channel>
    </rss>
    """

    // MARK: - Model

    @Test("A normal open never requests alternatives and leaves the list empty")
    func normalOpenNoAlternatives() async throws {
        let harness = try await makeHarness(signedIn: true)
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
                        ("Ep1", "https://cdn.example/ep1.mp3"),
                    ]),
                    nextCursor: nil
                ))
            }
            return .text(500, "unexpected")
        }
        let model = makeModel(harness)
        await model.prepare()
        #expect(model.episodes.count == 1)
        #expect(!model.fetchFailed)
        #expect(model.alternatives.isEmpty)
        let records = FeedPoolWire.records()
        #expect(!records.contains { $0.path.contains("discovery") })
        #expect(!records.contains { $0.path == "/api/v2/discovery/podcasts/alternatives" })
    }

    @Test("An empty failed show requests healthy alternatives without auth and carries the query fields")
    func failedShowLoadsAlternatives() async throws {
        let harness = try await makeHarness(signedIn: false)
        defer { cleanup(harness) }
        let healthyFeed = "https://alt.example/healthy.xml"
        let unhealthyFeed = "https://alt.example/unhealthy.xml"
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/discovery/podcasts/alternatives" {
                return .response(body: Self.alternativesBody(channels: [
                    Self.channelJSON(feedURL: healthyFeed, title: "Healthy Alt", author: "Alt Author"),
                    Self.channelJSON(
                        feedURL: unhealthyFeed, title: "Unhealthy Alt", author: "Bad Author",
                        health: "unhealthy"
                    ),
                ]))
            }
            if record.path == "/show.xml" {
                return .text(404, "missing")
            }
            return .text(500, "unexpected")
        }
        let model = makeModel(harness, country: "GB")
        await model.prepare()
        await Self.waitUntil { !model.alternatives.isEmpty || Self.alternativesRecords().count >= 1 }
        await Self.waitUntil { !model.alternatives.isEmpty }
        #expect(model.fetchFailed)
        #expect(model.episodes.isEmpty)
        #expect(!model.isLoading)
        #expect(model.alternatives.map(\.rssFeedUrl) == [healthyFeed])
        #expect(model.alternatives.first?.title == "Healthy Alt")
        #expect(model.alternatives.first?.author == "Alt Author")
        #expect(model.alternatives.first?.description == "Channel description")
        #expect(model.alternatives.first?.imageUrl == "https://cdn.example/alt.jpg")

        let records = Self.alternativesRecords()
        #expect(records.count == 1)
        let record = try #require(records.first)
        #expect(record.method == "GET")
        #expect(record.queryItems.map(\.name) == ["feed_url", "title", "author", "country"])
        #expect(Self.percentEncodedQuery(record) ==
            "feed_url=https%3A%2F%2Ffeeds.example.test%2Fshow.xml&title=Dead+Show&author=Seed+Author&country=GB")
        #expect(record.token == nil)
        #expect(!record.headers.keys.contains { $0.lowercased() == "authorization" })
        #expect(record.timeout == 10)
    }

    @Test("Empty, failed, or degraded-empty alternatives hide the list")
    func emptyOrFailedAlternativesHidden() async throws {
        for response in [
            FeedPoolWire.Outcome.response(body: Self.alternativesBody(channels: [])),
            FeedPoolWire.Outcome.text(500, "boom"),
            FeedPoolWire.Outcome.response(body: Self.alternativesBody(status: "degraded", channels: [])),
            FeedPoolWire.Outcome.response(body: Data("not json".utf8)),
        ] {
            let harness = try await makeHarness(signedIn: false)
            defer { cleanup(harness) }
            FeedPoolWire.reset { record in
                if record.path == "/api/v2/discovery/podcasts/alternatives" { return response }
                if record.path == "/show.xml" { return .text(404, "missing") }
                return .text(500, "unexpected")
            }
            let model = makeModel(harness)
            await model.prepare()
            await Self.waitUntil { !Self.alternativesRecords().isEmpty }
            try? await Task.sleep(for: .milliseconds(60))
            #expect(model.alternatives.isEmpty)
            #expect(model.fetchFailed)
        }
    }

    @Test("Retry cancels an in-flight alternatives request and clears a failure after recovery")
    func retryCancelsAlternatives() async throws {
        let harness = try await makeHarness(signedIn: true)
        defer { cleanup(harness) }
        let gate = DispatchSemaphore(value: 0)
        let previewCalls = AlternativesLocked(0)
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/discovery/podcasts/alternatives" {
                return .response(body: Self.alternativesBody(channels: [
                    Self.channelJSON(feedURL: "https://alt.example/one.xml", title: "Alt", author: "A"),
                ])).gated(gate)
            }
            if record.path == "/api/v2/feeds/preview" {
                let attempt = previewCalls.withLock { value -> Int in
                    defer { value += 1 }
                    return value
                }
                if attempt == 0 { return .text(503, "preview down") }
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(url: harness.url),
                ]))
            }
            if record.path == "/api/v2/feeds/feed-1/episodes" {
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    FeedPoolTestSupport.episodes(titles: [
                        ("Recovered Episode", "https://cdn.example/recovered.mp3"),
                    ]),
                    nextCursor: nil
                ))
            }
            return .text(500, "unexpected")
        }
        let model = makeModel(harness)
        await model.prepare()
        await Self.waitUntil { !Self.alternativesRecords().isEmpty }
        #expect(model.fetchFailed)
        #expect(model.alternatives.isEmpty)

        let retry = Task { await model.retryFetch() }
        await Self.waitUntil { model.episodes.count == 1 && !model.isLoading }
        await retry.value
        #expect(model.episodes.first?.title == "Recovered Episode")
        #expect(!model.fetchFailed)
        #expect(model.alternatives.isEmpty)

        gate.signal()
        try? await Task.sleep(for: .milliseconds(120))
        #expect(model.alternatives.isEmpty, "the stale alternatives response is dropped")
        #expect(Self.alternativesRecords().count == 1)
        #expect(FeedPoolWire.records().filter { !$0.path.hasPrefix("/api/v2/") }.isEmpty)
    }

    @Test("Leaving/switching and session invalidation cancel pending alternatives")
    func cancelAlternativesOnLeaveAndInvalidation() async throws {
        let harness = try await makeHarness(signedIn: false)
        defer { cleanup(harness) }

        for useInvalidation in [false, true] {
            let gate = DispatchSemaphore(value: 0)
            FeedPoolWire.reset { record in
                if record.path == "/api/v2/discovery/podcasts/alternatives" {
                    return .response(body: Self.alternativesBody(channels: [
                        Self.channelJSON(feedURL: "https://alt.example/one.xml", title: "Alt", author: "A"),
                    ])).gated(gate)
                }
                if record.path == "/show.xml" { return .text(404, "missing") }
                return .text(500, "unexpected")
            }
            let model = makeModel(harness)
            await model.prepare()
            await Self.waitUntil { !Self.alternativesRecords().isEmpty }
            if useInvalidation {
                model.cancelPendingWork()
            } else {
                model.cancelAlternatives(clear: false)
            }
            gate.signal()
            try? await Task.sleep(for: .milliseconds(100))
            #expect(model.alternatives.isEmpty, "pending alternatives dropped on cancel")
            #expect(!Self.alternativesRecords().isEmpty)
        }
    }

    // MARK: - UI

    @Test("Opening an alternative passes the full seed and leaves subscriptions unchanged",
          arguments: [false, true])
    func alternativesSectionUI(alreadyFollowing: Bool) async throws {
        let box = try await FeedPoolTestSupport.makeContext(signedIn: false)
        defer { box.close() }
        let seed = SubscriptionRow(
            rssFeedUrl: FeedPoolTestSupport.rssURL,
            title: "Dead Show",
            description: "Seed description",
            author: "Seed Author"
        )
        let repository = box.context.database.subscriptionRepository()
        if alreadyFollowing {
            var original = seed
            original.description = "Saved description distinct from the navigation seed"
            original.imageUrl = "https://cdn.example/original.jpg"
            original.link = "https://original.example/"
            original.categories = "Culture,History"
            original.email = "original@example.test"
            original.lastUpdated = 1_700_000_000_000
            try await repository.addMany([original])
        }
        let before = try await repository.listAll()
        #expect(before.count == (alreadyFollowing ? 1 : 0))
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/discovery/podcasts/alternatives" {
                return .response(body: Self.alternativesBody(channels: [
                    Self.channelJSON(
                        feedURL: "https://alt.example/one.xml",
                        title: "Alt One", author: "Author One",
                        description: "Alternative one full description\nsecond line",
                        imageURL: "https://cdn.example/one.jpg",
                        link: "https://alt.example/one",
                        categories: ["Tech", "News"],
                        email: "one@example.test"
                    ),
                    Self.channelJSON(
                        feedURL: "https://alt.example/two.xml",
                        title: "Alt Two", author: "Author Two",
                        description: "Alternative two description",
                        imageURL: "https://cdn.example/two.jpg",
                        link: "https://alt.example/two",
                        categories: ["Science"],
                        email: nil
                    ),
                ]))
            }
            return .text(404, "missing")
        }
        let controller = ChannelViewController(
            context: box.context,
            rssFeedURL: FeedPoolTestSupport.rssURL,
            seed: seed
        )
        controller.prefetchesShortShareURL = false
        let openedValues = AlternativesLocked<(String, SubscriptionRow)?>(nil)
        controller.alternativeOpener = { url, seed in
            openedValues.withLock { $0 = (url, seed) }
        }
        let window = Self.makeWindow()
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.loadViewIfNeeded()
        controller.view.layoutIfNeeded()

        await Self.waitUntil {
            Self.labels(in: controller.view).contains("Other sources for this show")
                && Self.collectionView(in: controller.view)?.numberOfSections ?? 0 >= 4
        }
        controller.view.layoutIfNeeded()
        let labels = Self.labels(in: controller.view)
        #expect(labels.contains("Couldn’t load this show."))
        #expect(labels.contains("This feed may no longer work."))
        #expect(labels.contains("Other sources for this show"))
        #expect(labels.contains("Alt One"))
        #expect(labels.contains("Author One"))
        #expect(labels.contains("Alt Two"))
        #expect(Self.button("channel-retry", in: controller.view) != nil)

        let records = Self.alternativesRecords()
        #expect(records.count == 1)
        #expect(records.first?.queryItems.map(\.name) == ["feed_url", "title", "author", "country"])
        #expect(records.first.map(Self.percentEncodedQuery) ==
            "feed_url=https%3A%2F%2Ffeeds.example.test%2Fshow.xml&title=Dead+Show&author=Seed+Author&country=US")
        #expect(records.first?.token == nil)

        let collection = try #require(Self.collectionView(in: controller.view))
        #expect(collection.numberOfSections == 4)
        #expect(collection.numberOfItems(inSection: 3) == 2)
        controller.collectionView(collection, didSelectItemAt: IndexPath(item: 0, section: 3))
        let openedSeed = try #require(controller.lastOpenedAlternativeSeed)
        let openedTarget = try #require(openedValues.current)
        #expect(openedTarget.0 == "https://alt.example/one.xml")
        #expect(openedTarget.1 == openedSeed)
        #expect(openedSeed.rssFeedUrl == "https://alt.example/one.xml")
        #expect(openedSeed.title == "Alt One")
        #expect(openedSeed.author == "Author One")
        #expect(openedSeed.description == "Alternative one full description\nsecond line")
        #expect(openedSeed.imageUrl == "https://cdn.example/one.jpg")
        #expect(openedSeed.link == "https://alt.example/one")
        #expect(openedSeed.categories == "Tech,News")
        #expect(openedSeed.email == "one@example.test")
        #expect(openedSeed.id == nil)

        // SubscriptionRow's synthesized equality includes the database id,
        // feed address, every saved metadata field and lastUpdated.
        #expect(try await repository.listAll() == before)
        window.isHidden = true
    }

    @Test("Backend failure shows saved episodes with retry banner; no RSS fallback")
    func backendFailureShowsSavedEpisodesAndRetryUI() async throws {
        let box = try await FeedPoolTestSupport.makeContext(signedIn: true)
        defer { box.close() }
        let url = FeedPoolTestSupport.rssURL
        try await box.context.database.feedRepository().insertMany([
            FeedEpisodeRow(
                title: "Saved Episode",
                description: "Saved notes",
                enclosureUrl: "https://cdn.example/saved.mp3",
                rssFeedUrl: url
            ),
        ])
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" { return .text(503, "backend down") }
            if record.path == "/api/v2/discovery/podcasts/alternatives" {
                return .response(body: Self.alternativesBody(channels: []))
            }
            if record.path.hasPrefix("/api/v2/") { return .text(500, "unexpected") }
            Issue.record("backend failure must not fetch public RSS")
            return .text(500, "unexpected")
        }
        let controller = ChannelViewController(
            context: box.context,
            rssFeedURL: url,
            seed: SubscriptionRow(rssFeedUrl: url, title: "Saved Show", author: "Seed Author")
        )
        controller.prefetchesShortShareURL = false
        let window = Self.makeWindow()
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.loadViewIfNeeded()
        await Self.waitUntil {
            Self.labels(in: controller.view).contains("Showing saved episodes.")
                && Self.button("channel-retry", in: controller.view) != nil
                && Self.labels(in: controller.view).contains("Saved Episode")
        }
        controller.view.layoutIfNeeded()
        let labels = Self.labels(in: controller.view)
        #expect(labels.contains("Couldn’t update this show."))
        #expect(labels.contains("Showing saved episodes."))
        #expect(labels.contains("Saved Episode"))
        #expect(Self.button("channel-retry", in: controller.view) != nil)
        let collection = try #require(Self.collectionView(in: controller.view))
        #expect(collection.numberOfItems(inSection: 1) == 2,
                "one saved episode plus one retry banner")
        #expect(FeedPoolWire.records().filter { !$0.path.hasPrefix("/api/v2/") }.isEmpty)
        window.isHidden = true
    }

    @Test("No alternatives keeps the error page without the Other sources section")
    func emptyAlternativesSectionHiddenUI() async throws {
        let box = try await FeedPoolTestSupport.makeContext(signedIn: false)
        defer { box.close() }
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/discovery/podcasts/alternatives" {
                return .response(body: Self.alternativesBody(channels: []))
            }
            return .text(404, "missing")
        }
        let controller = ChannelViewController(
            context: box.context,
            rssFeedURL: FeedPoolTestSupport.rssURL,
            seed: SubscriptionRow(
                rssFeedUrl: FeedPoolTestSupport.rssURL, title: "Dead Show", author: "Seed Author"
            )
        )
        controller.prefetchesShortShareURL = false
        let window = Self.makeWindow()
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.loadViewIfNeeded()
        await Self.waitUntil { !Self.alternativesRecords().isEmpty }
        try? await Task.sleep(for: .milliseconds(100))
        controller.view.layoutIfNeeded()
        let labels = Self.labels(in: controller.view)
        #expect(labels.contains("Couldn’t load this show."))
        #expect(labels.contains("This feed may no longer work."))
        #expect(!labels.contains("Other sources for this show"))
        let collection = Self.collectionView(in: controller.view)
        #expect(collection?.numberOfSections ?? 0 <= 2)
        window.isHidden = true
    }

    // MARK: - URL boundary and dynamic country

    @Test("Boundary addresses never request resolve, previews, or alternatives and keep Retry")
    func boundaryAddressesSkipDiscoveryAndPool() async throws {
        let addresses = [
            "http://localhost/feed.xml",
            "http://127.0.0.1:8080/feed.xml",
            "http://192.168.1.20/feed.xml",
            "http://user:pass@example.com/feed.xml",
        ]
        for signedIn in [false, true] {
            for address in addresses {
                let harness = try await makeHarness(url: address, signedIn: signedIn)
                FeedPoolWire.reset { record in
                    if record.path == "/api/v2/discovery/podcasts/alternatives" {
                        return .response(body: Self.alternativesBody(channels: [
                            Self.channelJSON(
                                feedURL: "https://alt.example/one.xml",
                                title: "Alt", author: "Alt Author"
                            ),
                        ]))
                    }
                    if record.path.hasPrefix("/api/v2/feeds/") {
                        return .text(500, "unexpected pool request")
                    }
                    return .text(404, "missing")
                }
                let model = makeModel(harness)
                await model.prepare()
                #expect(model.fetchFailed, "\(address) signedIn=\(signedIn)")
                #expect(model.episodes.isEmpty)
                #expect(model.alternatives.isEmpty)
                try? await Task.sleep(for: .milliseconds(60))
                #expect(model.alternatives.isEmpty)
                #expect(Self.alternativesRecords().isEmpty)
                let records = FeedPoolWire.records()
                #expect(!records.contains { $0.path == "/api/v2/discovery/resolve" })
                #expect(!records.contains { $0.path.hasPrefix("/api/v2/feeds/") })
                #expect(records.contains { $0.path == "/feed.xml" }, "direct RSS request still runs")
                cleanup(harness)
            }
        }

        // Boundary failure pages keep the Retry affordance and never render
        // the alternatives section, signed in or signed out.
        for signedIn in [false, true] {
            let box = try await FeedPoolTestSupport.makeContext(signedIn: signedIn)
            FeedPoolWire.reset { record in
                if record.path == "/api/v2/discovery/podcasts/alternatives" {
                    return .response(body: Self.alternativesBody(channels: [
                        Self.channelJSON(feedURL: "https://alt.example/one.xml", title: "Alt", author: "A"),
                    ]))
                }
                return .text(404, "missing")
            }
            let controller = ChannelViewController(
                context: box.context,
                rssFeedURL: "http://localhost/feed.xml",
                seed: SubscriptionRow(
                    rssFeedUrl: "http://localhost/feed.xml",
                    title: "Private Show", author: "Private Author"
                )
            )
            controller.prefetchesShortShareURL = false
            let window = Self.makeWindow()
            window.rootViewController = controller
            window.makeKeyAndVisible()
            controller.loadViewIfNeeded()
            await Self.waitUntil {
                Self.labels(in: controller.view).contains("Couldn’t load this show.")
                    && Self.button("channel-retry", in: controller.view) != nil
            }
            try? await Task.sleep(for: .milliseconds(80))
            let labels = Self.labels(in: controller.view)
            #expect(labels.contains("Couldn’t load this show."))
            #expect(labels.contains("This feed may no longer work."))
            #expect(!labels.contains("Other sources for this show"))
            #expect(Self.button("channel-retry", in: controller.view) != nil)
            #expect(Self.alternativesRecords().isEmpty)
            #expect(FeedPoolWire.records().filter { $0.path.hasPrefix("/api/v2/feeds/") }.isEmpty)
            window.isHidden = true
            box.close()
        }
    }

    @Test("Alternatives canonicalize unsupported country provider values")
    func alternativesCanonicalCountryProvider() async throws {
        let harness = try await makeHarness()
        defer { cleanup(harness) }
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/discovery/podcasts/alternatives" {
                return .response(body: Self.alternativesBody(channels: [
                    Self.channelJSON(
                        feedURL: "https://alt.example/canonical.xml",
                        title: "Canonical Alt", author: "Canonical Author"
                    ),
                ]))
            }
            if record.path == "/show.xml" { return .text(404, "missing") }
            return .text(500, "unexpected")
        }
        let model = makeModel(harness, country: "Hant")
        await model.prepare()
        await Self.waitUntil { !Self.alternativesRecords().isEmpty }
        let record = try #require(Self.alternativesRecords().first)
        #expect(record.queryItems.first { $0.name == "country" }?.value == "US")
    }

    @Test("Production session store passes the live country and Retry after a country switch uses it")
    func productionSessionStoreDynamicCountry() async throws {
        let box = try await FeedPoolTestSupport.makeContext(signedIn: false)
        defer {
            ChannelSessionStore.shared.remove(rssFeedURL: FeedPoolTestSupport.rssURL)
            box.close()
        }
        var settings = box.context.settingsBox.current
        settings.countryCode = "GB"
        box.context.settingsBox.update(settings)
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/discovery/podcasts/alternatives" {
                return .response(body: Self.alternativesBody(channels: [
                    Self.channelJSON(
                        feedURL: "https://alt.example/one.xml",
                        title: "Alt", author: "Alt Author"
                    ),
                ]))
            }
            if record.path == "/show.xml" { return .text(404, "missing") }
            return .text(500, "unexpected")
        }
        let entry = ChannelSessionStore.shared.entry(
            context: box.context,
            rssFeedURL: FeedPoolTestSupport.rssURL,
            seed: SubscriptionRow(
                rssFeedUrl: FeedPoolTestSupport.rssURL,
                title: "Stored Show", author: "Stored Author"
            )
        )
        #expect(entry.isNew)
        let model = entry.model
        await model.prepare()
        await Self.waitUntil { !Self.alternativesRecords().isEmpty }
        let first = try #require(Self.alternativesRecords().first)
        #expect(first.queryItems.first { $0.name == "country" }?.value == "GB")

        var changed = box.context.settingsBox.current
        changed.countryCode = "DE"
        box.context.settingsBox.update(changed)
        await model.retryFetch()
        await Self.waitUntil { Self.alternativesRecords().count >= 2 }
        let records = Self.alternativesRecords()
        #expect(records.compactMap { $0.queryItems.first { $0.name == "country" }?.value } == ["GB", "DE"])
    }

    // MARK: - Helpers

    private static func percentEncodedQuery(_ record: FeedPoolWire.Recorded) -> String? {
        URLComponents(url: record.url, resolvingAgainstBaseURL: false)?.percentEncodedQuery
    }

    private static func alternativesRecords() -> [FeedPoolWire.Recorded] {
        FeedPoolWire.records().filter { $0.path == "/api/v2/discovery/podcasts/alternatives" }
    }

    private static func waitUntil(
        timeout: TimeInterval = 4,
        _ condition: @escaping @MainActor () async -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    private static func makeWindow() -> UIWindow {
        let frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            let window = UIWindow(windowScene: scene)
            window.frame = frame
            return window
        }
        return UIWindow(frame: frame)
    }

    private static func labels(in view: UIView) -> [String] {
        var result: [String] = []
        if let label = view as? UILabel, let text = label.text, !label.isHidden {
            result.append(text)
        }
        for subview in view.subviews {
            result.append(contentsOf: labels(in: subview))
        }
        return result
    }

    private static func collectionView(in view: UIView) -> UICollectionView? {
        if let collection = view as? UICollectionView { return collection }
        for subview in view.subviews {
            if let found = collectionView(in: subview) { return found }
        }
        return nil
    }

    private static func button(_ identifier: String, in view: UIView) -> UIButton? {
        if let button = view as? UIButton, button.accessibilityIdentifier == identifier {
            return button
        }
        for subview in view.subviews {
            if let found = button(identifier, in: subview) { return found }
        }
        return nil
    }
}
