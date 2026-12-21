import Foundation
import UIKit
import Testing
import AnycastKit
@testable import Anycast

private actor AddressGate {
    private var open = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if open { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() async {
        open = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

private nonisolated final class AddressLocked<Value>: @unchecked Sendable {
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

/// A pasted feed address in Search: which text counts as an address, and
/// what the one-row page shows while loading, when the feed is read, when it
/// is not a feed, and when Follow is tapped.
@Suite(.serialized)
@MainActor
struct SearchFeedAddressTests {

    // MARK: - Detecting an address

    @Test("Web addresses are fed, not searched; names and half addresses are searched")
    func detection() {
        #expect(FeedAddress.parse("https://feeds.npr.org/510289/podcast.xml") == "https://feeds.npr.org/510289/podcast.xml")
        #expect(FeedAddress.parse("  http://example.com/feed  ") == "http://example.com/feed")
        #expect(FeedAddress.parse("HTTPS://Example.com/Feed") == "HTTPS://Example.com/Feed")
        #expect(FeedAddress.parse("feed://example.com/rss") == "http://example.com/rss")
        #expect(FeedAddress.parse("itpc://example.com/rss") == "http://example.com/rss")
        #expect(FeedAddress.parse("pcast://example.com/rss") == "http://example.com/rss")

        #expect(FeedAddress.parse("planet money") == nil)
        #expect(FeedAddress.parse("feeds.npr.org/510289") == nil, "no scheme: a search")
        #expect(FeedAddress.parse("https://") == nil)
        #expect(FeedAddress.parse("https://exa mple.com") == nil, "spaces: a search")
        #expect(FeedAddress.parse("ftp://example.com/f") == nil)
        #expect(FeedAddress.parse("") == nil)
    }

    @Test("The hint line promises names and addresses")
    func hint() {
        #expect(SearchEntryViewController.hintText == "Search by name, or paste a feed address.")
        #expect(SearchFeedAddressViewController.notAFeedText == "That address isn\u{2019}t a podcast feed.")
        #expect(FeedAddress.host(of: "https://feeds.npr.org/510289/podcast.xml") == "feeds.npr.org")
    }

    // MARK: - The page

    private func podcast(_ url: String, title: String) -> PodcastImportData {
        PodcastImportData(
            subscription: SubscriptionRow(rssFeedUrl: url, title: title, description: "d"),
            feedEpisodes: []
        )
    }

    private func settle(_ page: SearchFeedAddressViewController) async {
        for _ in 0..<100 where page.phase == .loading {
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    @Test("Loading, then one row for the feed; Follow subscribes once")
    func loadsAndFollows() async {
        let address = "https://feeds.example.com/show.xml"
        let feed = podcast(address, title: "The Show")
        let calls = CallLog()
        let page = SearchFeedAddressViewController(
            context: nil,
            fetch: { _ in
                try? await Task.sleep(for: .milliseconds(100))
                return feed
            },
            followed: { [] },
            subscribe: { data in
                calls.record(data.subscription.title ?? "")
                return true
            }
        )
        page.loadViewIfNeeded()
        page.load(address: address)
        #expect(page.phase == .loading, "a skeleton row while the feed is read")

        await settle(page)
        #expect(page.phase == .loaded(feed))
        #expect(!page.isFollowing)

        let follow = Self.button("search-feed-follow", in: page.view)
        #expect(follow?.configuration?.title == "Follow")
        follow?.sendActions(for: .touchUpInside)
        #expect(page.isFollowing)
        #expect(follow?.configuration?.title == "Following")
        follow?.sendActions(for: .touchUpInside)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(calls.entries == ["The Show"], "a second tap does not subscribe again")
    }

    @Test("A followed show reads Following, matched by feed address")
    func alreadyFollowing() async {
        let page = SearchFeedAddressViewController(
            context: nil,
            fetch: { address in
                PodcastImportData(
                    subscription: SubscriptionRow(rssFeedUrl: address, title: "The Show"), feedEpisodes: []
                )
            },
            followed: { ["https://FEEDS.example.com/show.xml/"] },
            subscribe: { _ in true }
        )
        page.loadViewIfNeeded()
        page.load(address: "https://feeds.example.com/show.xml")
        await settle(page)
        #expect(page.isFollowing)
        #expect(Self.button("search-feed-follow", in: page.view)?.configuration?.title == "Following")
    }

    @Test("Not a feed: one line, no row")
    func notAFeed() async {
        let page = SearchFeedAddressViewController(
            context: nil, fetch: { _ in nil }, followed: { [] }, subscribe: { _ in true }
        )
        page.loadViewIfNeeded()
        page.load(address: "https://example.com/not-a-feed")
        await settle(page)
        #expect(page.phase == .notAFeed)
        let message = Self.label("search-feed-message", in: page.view)
        #expect(message?.text == "That address isn\u{2019}t a podcast feed.")
        #expect(message?.isHidden == false)
    }

    @Test("A write that fails puts the button back")
    func followFailure() async {
        let page = SearchFeedAddressViewController(
            context: nil,
            fetch: { address in
                PodcastImportData(
                    subscription: SubscriptionRow(rssFeedUrl: address, title: "The Show"), feedEpisodes: []
                )
            },
            followed: { [] },
            subscribe: { _ in false }
        )
        page.loadViewIfNeeded()
        page.load(address: "https://feeds.example.com/show.xml")
        await settle(page)
        Self.button("search-feed-follow", in: page.view)?.sendActions(for: .touchUpInside)
        try? await Task.sleep(for: .milliseconds(100))
        #expect(!page.isFollowing)
        #expect(Self.button("search-feed-follow", in: page.view)?.configuration?.title == "Follow")
    }

    // MARK: - Classification

    @Test("Past links classify strictly as Apple, Xiaoyuzhou, or RSS/other")
    func classification() {
        #expect(FeedAddress.kind(
            of: "https://podcasts.apple.com/us/podcast/show-name/id123456789?i=100"
        ) == .applePodcasts(id: 123_456_789))
        #expect(FeedAddress.kind(
            of: "https://PODCASTS.APPLE.COM/podcast/ID999/"
        ) == .applePodcasts(id: 999))
        #expect(FeedAddress.kind(
            of: "https://itunes.apple.com/us/podcast?id=321&foo=bar"
        ) == .applePodcasts(id: 321))
        #expect(FeedAddress.kind(
            of: "https://www.xiaoyuzhoufm.com/podcast/abc_123-XY"
        ) == .xiaoyuzhou)
        #expect(FeedAddress.kind(
            of: "https://xiaoyuzhoufm.com/episode/abc123/?utm_source=x"
        ) == .xiaoyuzhou)

        // Spoofed hosts, credentials, malformed paths, percent-encoded ids,
        // and ids outside JavaScript's safe integer range stay RSS/other.
        #expect(FeedAddress.kind(of: "https://podcasts.apple.com.evil.test/us/podcast/id1") == .rssOrOther)
        #expect(FeedAddress.kind(of: "https://evilpodcasts.apple.com/us/podcast/id1") == .rssOrOther)
        #expect(FeedAddress.kind(of: "https://user:pass@podcasts.apple.com/us/podcast/id1") == .rssOrOther)
        #expect(FeedAddress.kind(of: "https://podcasts.apple.com/us/podcast/not-an-id") == .rssOrOther)
        #expect(FeedAddress.kind(of: "https://podcasts.apple.com/us/podcast/idabc") == .rssOrOther)
        #expect(FeedAddress.kind(of: "https://podcasts.apple.com/us/podcast/id%31") == .rssOrOther)
        #expect(FeedAddress.kind(of: "https://podcasts.apple.com/us/podcast/id9007199254740992") == .rssOrOther)
        #expect(FeedAddress.kind(of: "https://xiaoyuzhoufm.com.evil.test/podcast/abc") == .rssOrOther)
        #expect(FeedAddress.kind(of: "https://evil.xiaoyuzhoufm.com/podcast/abc") == .rssOrOther)
        #expect(FeedAddress.kind(of: "https://xiaoyuzhoufm.com/podcast/") == .rssOrOther)
        #expect(FeedAddress.kind(of: "https://example.com/feed.xml") == .rssOrOther)
        #expect(FeedAddress.kind(of: "https://itunes.apple.com/us/podcast?id=+123") == .rssOrOther)
        #expect(FeedAddress.kind(of: "https://itunes.apple.com/us/podcast?id=00123") == .applePodcasts(id: 123))
        #expect(FeedAddress.kind(of: "https://itunes.apple.com/us/podcast?id=123%20") == .rssOrOther)
        #expect(FeedAddress.kind(of: "https://itunes.apple.com/us/podcast?id=9223372036854775807") == .rssOrOther)
    }

    // MARK: - Resolve

    @Test("Resolve ok preserves full descriptions, uses feed_url everywhere, and writes no sync state")
    func resolveOKUsesResolvedFeedURL() async throws {
        let description = "  <p>Every word &amp; <b>byte</b>\nkept.</p>  "
        let pasted = "https://podcasts.apple.com/us/podcast/show/id555"
        let resolvedFeed = "https://feeds.example/resolved.xml"
        let resolveCalls = AddressLocked<[(String, String)]>([])
        let fetchCalls = AddressLocked(0)
        let lookupCalls = AddressLocked(0)
        let subscribed = AddressLocked<[PodcastImportData]>([])
        let page = SearchFeedAddressViewController(
            context: nil,
            fetch: { _ in
                fetchCalls.withLock { $0 += 1 }
                return nil
            },
            followed: { [] },
            subscribe: { data in
                subscribed.withLock { $0.append(data) }
                return true
            },
            resolve: { url, country in
                resolveCalls.withLock { $0.append((url, country)) }
                return Self.resolveOK(
                    feedURL: resolvedFeed,
                    title: "Resolved Show",
                    description: description,
                    link: "https://example.test/resolved",
                    author: "Resolved Author",
                    categories: ["News", "Tech"],
                    email: "resolved@example.test",
                    imageURL: "https://cdn.example/resolved.jpg",
                    newestPubDate: 123_456
                )
            },
            appleLookup: { _, _ in
                lookupCalls.withLock { $0 += 1 }
                return nil
            },
            countryProvider: { "GB" },
            nowEpochMilliseconds: { 999_999 }
        )
        page.loadViewIfNeeded()
        page.load(address: pasted)
        await settle(page)
        guard case .loaded(let data) = page.phase else {
            Issue.record("expected loaded phase, got \(page.phase)")
            return
        }
        #expect(resolveCalls.current.count == 1)
        #expect(resolveCalls.current.first?.0 == pasted)
        #expect(resolveCalls.current.first?.1 == "GB")
        #expect(fetchCalls.current == 0)
        #expect(lookupCalls.current == 0)
        #expect(data.subscription.rssFeedUrl == resolvedFeed)
        #expect(data.subscription.description == description)
        #expect(data.subscription.lastUpdated == 123_456)
        #expect(data.feedId == nil)
        #expect(data.syncCursor == nil)
        #expect(data.feedEpisodes.count == 1)
        #expect(data.feedEpisodes.first?.description == "Newest notes kept")
        #expect(data.feedEpisodes.first?.rssFeedUrl == resolvedFeed)
        #expect(Self.labels(in: page.view).contains("feeds.example"))
        #expect(!Self.labels(in: page.view).contains("podcasts.apple.com"))

        // Follow uses the resolved address and passes no pool metadata.
        let follow = try #require(Self.button("search-feed-follow", in: page.view))
        follow.sendActions(for: .touchUpInside)
        #expect(page.isFollowing)
        await Self.waitUntil { subscribed.current.count == 1 }
        #expect(subscribed.current.count == 1)
        #expect(subscribed.current.first?.subscription.rssFeedUrl == resolvedFeed)
        #expect(subscribed.current.first?.subscription.description == description)
        #expect(subscribed.current.first?.feedId == nil)
        #expect(subscribed.current.first?.syncCursor == nil)

        // Opening the show hands the resolved feed URL and full seed.
        let plate = try #require(Self.control("search-feed-row", in: page.view))
        plate.sendActions(for: .touchUpInside)
        let opened = try #require(page.lastOpenedShow)
        #expect(opened.rssFeedURL == resolvedFeed)
        #expect(opened.seed.rssFeedUrl == resolvedFeed)
        #expect(opened.seed.description == description)
        #expect(opened.seed.author == "Resolved Author")
        #expect(opened.seed.link == "https://example.test/resolved")
        #expect(opened.seed.categories == "News,Tech")
        #expect(opened.seed.email == "resolved@example.test")
        #expect(opened.seed.imageUrl == "https://cdn.example/resolved.jpg")
        #expect(opened.seed.id == nil)
    }

    @Test("Resolve ok without an episode uses response time for lastUpdated")
    func resolveOKWithoutEpisodeUsesResponseTime() async {
        let page = SearchFeedAddressViewController(
            context: nil,
            fetch: { _ in nil },
            followed: { [] },
            subscribe: { _ in true },
            resolve: { _, _ in
                Self.resolveOK(
                    feedURL: "https://feeds.example/empty.xml",
                    title: "Empty Show", description: "d",
                    newestPubDate: nil, includeNewest: false
                )
            },
            nowEpochMilliseconds: { 777_000 }
        )
        page.loadViewIfNeeded()
        page.load(address: "https://example.com/feed")
        await settle(page)
        guard case .loaded(let data) = page.phase else {
            Issue.record("expected loaded phase")
            return
        }
        #expect(data.subscription.rssFeedUrl == "https://feeds.example/empty.xml")
        #expect(data.subscription.lastUpdated == 777_000)
        #expect(data.feedEpisodes.isEmpty)
    }

    @Test("Resolve and Apple Lookup receive canonical supported country codes")
    func canonicalCountryProvider() async {
        let feedURL = "https://lookup.example/canonical.xml"
        for invalidCountry in ["Hant", "TW", ""] {
            let resolveCalls = AddressLocked<[(String, String)]>([])
            let lookupCalls = AddressLocked<[(Int64, String)]>([])
            let page = SearchFeedAddressViewController(
                context: nil,
                fetch: { url in
                    PodcastImportData(
                        subscription: SubscriptionRow(
                            rssFeedUrl: url, title: "Canonical Show", description: "d"
                        ),
                        feedEpisodes: []
                    )
                },
                followed: { [] },
                subscribe: { _ in true },
                resolve: { url, country in
                    resolveCalls.withLock { $0.append((url, country)) }
                    return Self.resolveStatus("failed")
                },
                appleLookup: { id, country in
                    lookupCalls.withLock { $0.append((id, country)) }
                    return DiscoveryAppleLookupPodcast(
                        appleId: id, feedUrl: feedURL, title: "Canonical Show",
                        description: "", imageUrl: "", link: "", author: ""
                    )
                },
                countryProvider: { invalidCountry }
            )
            page.loadViewIfNeeded()
            page.load(address: "https://podcasts.apple.com/us/podcast/show/id555")
            await settle(page)
            #expect(resolveCalls.current.first?.1 == "US", "\(invalidCountry)")
            #expect(lookupCalls.current.first?.1 == "US", "\(invalidCountry)")
            guard case .loaded = page.phase else {
                Issue.record("expected loaded phase for \(invalidCountry)")
                continue
            }
        }
    }

    @Test("Apple links fall back to device Lookup only when resolve did not answer ok or not_a_feed")
    func appleLookupFallback() async {
        let lookupCalls = AddressLocked<[(Int64, String)]>([])
        let fetchCalls = AddressLocked<[String]>([])
        let pasted = "https://podcasts.apple.com/us/podcast/show/id555"
        let feedURL = "https://lookup.example/feed.xml"
        let page = SearchFeedAddressViewController(
            context: nil,
            fetch: { url in
                fetchCalls.withLock { $0.append(url) }
                return PodcastImportData(
                    subscription: SubscriptionRow(
                        rssFeedUrl: "https://wrong.example/feed.xml",
                        title: "Fetched Show", description: "fetched"
                    ),
                    feedEpisodes: []
                )
            },
            followed: { [] },
            subscribe: { _ in true },
            resolve: { _, _ in Self.resolveStatus("failed") },
            appleLookup: { id, country in
                lookupCalls.withLock { $0.append((id, country)) }
                return DiscoveryAppleLookupPodcast(
                    appleId: id, feedUrl: feedURL, title: "Lookup Show",
                    description: "lookup", imageUrl: "", link: "", author: ""
                )
            },
            countryProvider: { "GB" }
        )
        page.loadViewIfNeeded()
        page.load(address: pasted)
        await settle(page)
        guard case .loaded(let data) = page.phase else {
            Issue.record("expected loaded phase")
            return
        }
        #expect(lookupCalls.current.count == 1)
        #expect(lookupCalls.current.first?.0 == 555)
        #expect(lookupCalls.current.first?.1 == "GB")
        #expect(fetchCalls.current == [feedURL], "fallback reads the looked-up feed URL, not the pasted page")
        #expect(data.subscription.rssFeedUrl == feedURL)
        #expect(Self.labels(in: page.view).contains("lookup.example"))
        let plate = Self.control("search-feed-row", in: page.view)
        plate?.sendActions(for: .touchUpInside)
        #expect(page.lastOpenedShow?.rssFeedURL == feedURL)

        // A network/not_found/failed resolve outcome does the same lookup.
        for outcome in ["not_found", "failed", "network"] {
            let calls = AddressLocked<[Int64]>([])
            let fallback = SearchFeedAddressViewController(
                context: nil,
                fetch: { url in
                    PodcastImportData(subscription: SubscriptionRow(rssFeedUrl: url, title: "T"), feedEpisodes: [])
                },
                followed: { [] },
                subscribe: { _ in true },
                resolve: { _, _ in outcome == "network" ? nil : Self.resolveStatus(outcome) },
                appleLookup: { id, _ in
                    calls.withLock { $0.append(id) }
                    return DiscoveryAppleLookupPodcast(
                        appleId: id, feedUrl: "https://lookup.example/\(outcome).xml",
                        title: "T", description: "", imageUrl: "", link: "", author: ""
                    )
                }
            )
            fallback.loadViewIfNeeded()
            fallback.load(address: pasted)
            await settle(fallback)
            guard case .loaded(let loaded) = fallback.phase else {
                Issue.record("expected loaded for \(outcome)")
                continue
            }
            #expect(calls.current == [555])
            #expect(loaded.subscription.rssFeedUrl == "https://lookup.example/\(outcome).xml")
        }
    }

    @Test("Apple not_a_feed keeps not-a-feed; Lookup without feedUrl also keeps not-a-feed")
    func appleNotAFeedAndMissingLookupFeed() async {
        let lookupCalls = AddressLocked(0)
        let page = SearchFeedAddressViewController(
            context: nil,
            fetch: { _ in
                Issue.record("not_a_feed must not fetch")
                return nil
            },
            followed: { [] },
            subscribe: { _ in true },
            resolve: { _, _ in Self.resolveStatus("not_a_feed") },
            appleLookup: { _, _ in
                lookupCalls.withLock { $0 += 1 }
                return nil
            }
        )
        page.loadViewIfNeeded()
        page.load(address: "https://podcasts.apple.com/us/podcast/id555")
        await settle(page)
        #expect(page.phase == .notAFeed)
        #expect(lookupCalls.current == 0)
        #expect(Self.label("search-feed-message", in: page.view)?.text == SearchFeedAddressViewController.notAFeedText)

        let noFeed = SearchFeedAddressViewController(
            context: nil,
            fetch: { _ in
                Issue.record("no feedUrl must not fetch")
                return nil
            },
            followed: { [] },
            subscribe: { _ in true },
            resolve: { _, _ in Self.resolveStatus("not_found") },
            appleLookup: { id, _ in
                DiscoveryAppleLookupPodcast(
                    appleId: id, feedUrl: nil, title: "No Feed",
                    description: "", imageUrl: "", link: "", author: ""
                )
            }
        )
        noFeed.loadViewIfNeeded()
        noFeed.load(address: "https://podcasts.apple.com/us/podcast/id555")
        await settle(noFeed)
        #expect(noFeed.phase == .notAFeed)
        #expect(Self.label("search-feed-message", in: noFeed.view)?.text == SearchFeedAddressViewController.notAFeedText)
    }

    @Test("Xiaoyuzhou unresolved outcomes show the exact prompt and never fetch the page or run Lookup")
    func xiaoyuzhouUnresolvedPrompt() async {
        for outcome in ["not_found", "failed", "network"] {
            let fetchCalls = AddressLocked(0)
            let lookupCalls = AddressLocked(0)
            let page = SearchFeedAddressViewController(
                context: nil,
                fetch: { _ in
                    fetchCalls.withLock { $0 += 1 }
                    return nil
                },
                followed: { [] },
                subscribe: { _ in true },
                resolve: { _, _ in outcome == "network" ? nil : Self.resolveStatus(outcome) },
                appleLookup: { _, _ in
                    lookupCalls.withLock { $0 += 1 }
                    return nil
                }
            )
            page.loadViewIfNeeded()
            page.load(address: "https://www.xiaoyuzhoufm.com/episode/abc123")
            await settle(page)
            #expect(page.phase == .message(SearchFeedAddressViewController.xiaoyuzhouUnresolvedText), "outcome \(outcome)")
            let message = Self.label("search-feed-message", in: page.view)
            #expect(message?.text == "Couldn\u{2019}t find this show\u{2019}s RSS address. Paste an RSS address instead.")
            #expect(message?.isHidden == false)
            #expect(fetchCalls.current == 0)
            #expect(lookupCalls.current == 0)
        }

        // not_a_feed keeps the existing sentence and still does not fetch.
        let fetchCalls = AddressLocked(0)
        let notAFeed = SearchFeedAddressViewController(
            context: nil,
            fetch: { _ in
                fetchCalls.withLock { $0 += 1 }
                return nil
            },
            followed: { [] },
            subscribe: { _ in true },
            resolve: { _, _ in Self.resolveStatus("not_a_feed") }
        )
        notAFeed.loadViewIfNeeded()
        notAFeed.load(address: "https://xiaoyuzhoufm.com/podcast/abc")
        await settle(notAFeed)
        #expect(notAFeed.phase == .notAFeed)
        #expect(Self.label("search-feed-message", in: notAFeed.view)?.text == SearchFeedAddressViewController.notAFeedText)
        #expect(fetchCalls.current == 0)
    }

    @Test("RSS and other links fall back to the existing feed read after an unresolved POST")
    func rssFallback() async {
        let address = "https://feeds.example/show.xml"
        let calls = AddressLocked<[String]>([])
        let subscribed = AddressLocked<PodcastImportData?>(nil)
        let page = SearchFeedAddressViewController(
            context: nil,
            fetch: { url in
                calls.withLock { $0.append(url) }
                return PodcastImportData(
                    subscription: SubscriptionRow(rssFeedUrl: url, title: "RSS Show"),
                    feedEpisodes: []
                )
            },
            followed: { [] },
            subscribe: { data in
                subscribed.withLock { $0 = data }
                return true
            },
            resolve: { _, _ in Self.resolveStatus("not_found") }
        )
        page.loadViewIfNeeded()
        page.load(address: address)
        await settle(page)
        guard case .loaded(let data) = page.phase else {
            Issue.record("expected RSS fallback loaded")
            return
        }
        #expect(calls.current == [address])
        #expect(data.subscription.rssFeedUrl == address)
        #expect(!page.isFollowing)
        Self.button("search-feed-follow", in: page.view)?.sendActions(for: .touchUpInside)
        await Self.waitUntil { subscribed.current != nil }
        #expect(subscribed.current?.subscription.rssFeedUrl == address)
    }

    @Test("An expired address response never replaces a newer load")
    func staleLoadIsDropped() async {
        let gate = AddressGate()
        let calls = AddressLocked<[String]>([])
        let page = SearchFeedAddressViewController(
            context: nil,
            fetch: { _ in nil },
            followed: { [] },
            subscribe: { _ in true },
            resolve: { url, _ in
                calls.withLock { $0.append(url) }
                if url.contains("first.example") {
                    await gate.wait()
                    return Self.resolveOK(
                        feedURL: "https://feeds.example/first.xml",
                        title: "First", description: "first"
                    )
                }
                return Self.resolveOK(
                    feedURL: "https://feeds.example/second.xml",
                    title: "Second", description: "second"
                )
            }
        )
        page.loadViewIfNeeded()
        page.load(address: "https://first.example/feed.xml")
        while calls.current.isEmpty {
            try? await Task.sleep(for: .milliseconds(10))
        }
        page.load(address: "https://second.example/feed.xml")
        await settle(page)
        guard case .loaded(let second) = page.phase else {
            Issue.record("expected second loaded")
            return
        }
        #expect(second.subscription.rssFeedUrl == "https://feeds.example/second.xml")
        await gate.open()
        try? await Task.sleep(for: .milliseconds(80))
        guard case .loaded(let final) = page.phase else {
            Issue.record("expected second retained")
            return
        }
        #expect(final.subscription.rssFeedUrl == "https://feeds.example/second.xml")
    }

    // MARK: - Database writes for resolved, pool, and direct data

    @Test("Resolved and direct results write subscription without sync state; pool data writes it atomically")
    func followWritesSyncStateOnlyForPoolData() async throws {
        let resolvedBox = try await FeedPoolTestSupport.makeContext(signedIn: true)
        defer { resolvedBox.close() }
        let resolvedURL = "https://feeds.example/resolved.xml"
        let resolvedPage = SearchFeedAddressViewController(
            context: resolvedBox.context,
            resolve: { _, _ in
                Self.resolveOK(
                    feedURL: resolvedURL, title: "Resolved Show", description: "resolved description"
                )
            }
        )
        resolvedPage.loadViewIfNeeded()
        resolvedPage.load(address: "https://podcasts.apple.com/us/podcast/id555")
        await settle(resolvedPage)
        Self.button("search-feed-follow", in: resolvedPage.view)?.sendActions(for: .touchUpInside)
        await Self.waitUntil {
            (try? await resolvedBox.context.database.subscriptionRepository()
                .get(byRSSFeedURL: resolvedURL)) != nil
        }
        let resolvedSub = try await resolvedBox.context.database.subscriptionRepository()
            .get(byRSSFeedURL: resolvedURL)
        #expect(resolvedSub?.title == "Resolved Show")
        #expect(resolvedSub?.description == "resolved description")
        let resolvedState = try await resolvedBox.context.database.feedSyncStateRepository()
            .get(rssFeedURL: resolvedURL)
        #expect(resolvedState == nil, "discovery-resolved follow writes no sync state")

        let directBox = try await FeedPoolTestSupport.makeContext(signedIn: true)
        defer { directBox.close() }
        let directURL = "https://direct.example/feed.xml"
        let directPage = SearchFeedAddressViewController(
            context: directBox.context,
            fetch: { url in
                PodcastImportData(
                    subscription: SubscriptionRow(rssFeedUrl: url, title: "Direct Show"),
                    feedEpisodes: [], feedId: nil, syncCursor: nil
                )
            },
            resolve: { _, _ in Self.resolveStatus("not_found") }
        )
        directPage.loadViewIfNeeded()
        directPage.load(address: directURL)
        await settle(directPage)
        Self.button("search-feed-follow", in: directPage.view)?.sendActions(for: .touchUpInside)
        await Self.waitUntil {
            (try? await directBox.context.database.subscriptionRepository()
                .get(byRSSFeedURL: directURL)) != nil
        }
        #expect(try await directBox.context.database.feedSyncStateRepository()
            .get(rssFeedURL: directURL) == nil, "direct follow writes no sync state")

        let poolBox = try await FeedPoolTestSupport.makeContext(signedIn: true)
        defer { poolBox.close() }
        let poolURL = "https://pool.example/feed.xml"
        let poolPage = SearchFeedAddressViewController(
            context: poolBox.context,
            fetch: { url in
                PodcastImportData(
                    subscription: SubscriptionRow(rssFeedUrl: url, title: "Pool Show"),
                    feedEpisodes: [], feedId: "feed-77", syncCursor: "cursor-77"
                )
            },
            resolve: { _, _ in Self.resolveStatus("not_found") }
        )
        poolPage.loadViewIfNeeded()
        poolPage.load(address: poolURL)
        await settle(poolPage)
        Self.button("search-feed-follow", in: poolPage.view)?.sendActions(for: .touchUpInside)
        await Self.waitUntil {
            (try? await poolBox.context.database.subscriptionRepository()
                .get(byRSSFeedURL: poolURL)) != nil
        }
        let poolState = try await poolBox.context.database.feedSyncStateRepository()
            .get(rssFeedURL: poolURL)
        #expect(poolState?.feedId == "feed-77")
        #expect(poolState?.syncCursor == "cursor-77")
        let poolSub = try await poolBox.context.database.subscriptionRepository()
            .get(byRSSFeedURL: poolURL)
        #expect(poolSub?.title == "Pool Show")
    }

    // MARK: - URL boundary and returned feed URL validation

    @Test("Boundary pasted addresses bypass resolve and pool and read RSS directly for signed-in and signed-out users")
    func boundaryAddressesDirectOnly() async throws {
        let addresses = [
            "http://localhost/feed.xml",
            "http://127.0.0.1:8080/feed.xml",
            "http://10.0.0.5/feed.xml",
            "http://user:pass@example.com/feed.xml",
        ]
        for signedIn in [false, true] {
            let box = try await FeedPoolTestSupport.makeContext(signedIn: signedIn)
            for address in addresses {
                FeedPoolWire.reset { record in
                    if record.path == "/feed.xml" {
                        return .response(body: FeedPoolTestSupport.rssXML(
                            title: "Direct Local",
                            episodes: [("Local Ep", "https://cdn.example/local.mp3")]
                        ))
                    }
                    return .text(500, "unexpected")
                }
                let page = SearchFeedAddressViewController(context: box.context)
                page.loadViewIfNeeded()
                page.load(address: address)
                await settle(page)
                guard case .loaded(let data) = page.phase else {
                    Issue.record("expected direct load for \(address) signedIn=\(signedIn)")
                    continue
                }
                #expect(data.subscription.rssFeedUrl == address)
                #expect(data.subscription.title == "Direct Local")
                let records = FeedPoolWire.records()
                #expect(!records.contains { $0.path == "/api/v2/discovery/resolve" })
                #expect(!records.contains { $0.path.hasPrefix("/api/v2/feeds/") })
                #expect(!records.contains { $0.path.contains("discovery") })
                let host = URLComponents(string: address)?.host
                #expect(records.contains { $0.path == "/feed.xml" && $0.url.host == host })
            }
            box.close()
        }

        // A failed boundary read still makes no discovery or pool request.
        let box = try await FeedPoolTestSupport.makeContext(signedIn: true)
        defer { box.close() }
        FeedPoolWire.reset { record in
            if record.path == "/missing.xml" { return .text(404, "missing") }
            return .text(500, "unexpected")
        }
        let failed = SearchFeedAddressViewController(context: box.context)
        failed.loadViewIfNeeded()
        failed.load(address: "http://localhost/missing.xml")
        await settle(failed)
        #expect(failed.phase == .notAFeed)
        let failedRecords = FeedPoolWire.records()
        #expect(failedRecords.contains { $0.path == "/missing.xml" })
        #expect(!failedRecords.contains { $0.path == "/api/v2/discovery/resolve" })
        #expect(!failedRecords.contains { $0.path.hasPrefix("/api/v2/feeds/") })
    }

    @Test("Invalid or directory resolve and Lookup feed URLs fall back by original link kind")
    func invalidReturnedFeedURLsFallback() async throws {
        let applePageURL = "https://podcasts.apple.com/us/podcast/show/id555"
        let xiaoyuzhouURL = "https://www.xiaoyuzhoufm.com/episode/abc123"

        // Server resolve returns the pasted Apple directory page as feed_url:
        // decoding rejects it and Apple falls back to device Lookup.
        let appleBox = try await FeedPoolTestSupport.makeContext(signedIn: true)
        defer { appleBox.close() }
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/discovery/resolve" {
                return .response(body: Self.jsonData([
                    "status": "ok",
                    "feed_url": applePageURL,
                    "channel": [
                        "title": "Bad", "description": "", "image_url": "",
                        "link": "", "categories": [], "author": "",
                    ],
                    "newest_episode": NSNull(),
                ]))
            }
            if record.path == "/lookup" {
                return .response(body: Self.jsonData([
                    "results": [[
                        "trackId": 555, "trackName": "Lookup", "description": "",
                        "feedUrl": "https://feeds.example/recovered.xml",
                        "artistName": "Author",
                    ]],
                ]))
            }
            return .text(500, "unexpected")
        }
        let appleFetches = AddressLocked<[String]>([])
        let applePage = SearchFeedAddressViewController(
            context: appleBox.context,
            fetch: { url in
                appleFetches.withLock { $0.append(url) }
                return PodcastImportData(
                    subscription: SubscriptionRow(rssFeedUrl: url, title: "Recovered"),
                    feedEpisodes: []
                )
            },
            followed: { [] },
            subscribe: { _ in true }
        )
        applePage.loadViewIfNeeded()
        applePage.load(address: applePageURL)
        await settle(applePage)
        guard case .loaded(let recovered) = applePage.phase else {
            Issue.record("expected Apple Lookup fallback after invalid server feed_url")
            return
        }
        #expect(appleFetches.current == ["https://feeds.example/recovered.xml"])
        #expect(recovered.subscription.rssFeedUrl == "https://feeds.example/recovered.xml")
        #expect(recovered.subscription.rssFeedUrl != applePageURL)
        #expect(FeedPoolWire.records().contains { $0.path == "/lookup" })

        // Server resolve returns the pasted Xiaoyuzhou page: decoding rejects
        // it and the page shows the unresolved prompt without fetching.
        let xyzBox = try await FeedPoolTestSupport.makeContext(signedIn: true)
        defer { xyzBox.close() }
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/discovery/resolve" {
                return .response(body: Self.jsonData([
                    "status": "ok",
                    "feed_url": xiaoyuzhouURL,
                    "channel": [
                        "title": "Bad", "description": "", "image_url": "",
                        "link": "", "categories": [], "author": "",
                    ],
                    "newest_episode": NSNull(),
                ]))
            }
            return .text(500, "unexpected")
        }
        let xyzFetches = AddressLocked(0)
        let xyzPage = SearchFeedAddressViewController(
            context: xyzBox.context,
            fetch: { _ in
                xyzFetches.withLock { $0 += 1 }
                return nil
            },
            followed: { [] },
            subscribe: { _ in true }
        )
        xyzPage.loadViewIfNeeded()
        xyzPage.load(address: xiaoyuzhouURL)
        await settle(xyzPage)
        #expect(xyzPage.phase == .message(SearchFeedAddressViewController.xiaoyuzhouUnresolvedText))
        #expect(xyzFetches.current == 0)
        #expect(FeedPoolWire.records().filter { $0.path != "/api/v2/discovery/resolve" }.isEmpty)

        // Server resolve returns an invalid directory feed_url for a plain
        // RSS link: fallback reads the pasted RSS address, never the returned page.
        let rssBox = try await FeedPoolTestSupport.makeContext(signedIn: true)
        defer { rssBox.close() }
        let rssAddress = "https://feeds.example/show.xml"
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/discovery/resolve" {
                return .response(body: Self.jsonData([
                    "status": "ok",
                    "feed_url": "https://www.xiaoyuzhoufm.com/podcast/abc",
                    "channel": [
                        "title": "Bad", "description": "", "image_url": "",
                        "link": "", "categories": [], "author": "",
                    ],
                    "newest_episode": NSNull(),
                ]))
            }
            return .text(500, "unexpected")
        }
        let rssFetches = AddressLocked<[String]>([])
        let rssPage = SearchFeedAddressViewController(
            context: rssBox.context,
            fetch: { url in
                rssFetches.withLock { $0.append(url) }
                return PodcastImportData(
                    subscription: SubscriptionRow(rssFeedUrl: url, title: "RSS Direct"),
                    feedEpisodes: []
                )
            },
            followed: { [] },
            subscribe: { _ in true }
        )
        rssPage.loadViewIfNeeded()
        rssPage.load(address: rssAddress)
        await settle(rssPage)
        guard case .loaded(let rssLoaded) = rssPage.phase else {
            Issue.record("expected RSS fallback after invalid server feed_url")
            return
        }
        #expect(rssFetches.current == [rssAddress])
        #expect(rssLoaded.subscription.rssFeedUrl == rssAddress)

        // Device Lookup returning blank, invalid, or directory feed URLs
        // never loads, fetches, or backfills that page address.
        let invalidLookupURLs: [String?] = [
            nil,
            "   ",
            "not-a-url",
            "ftp://feeds.example/x.xml",
            "https://",
            "https://user:pass@feeds.example/x.xml",
            applePageURL,
            xiaoyuzhouURL,
        ]
        for invalid in invalidLookupURLs {
            let fetchCalls = AddressLocked(0)
            let page = SearchFeedAddressViewController(
                context: nil,
                fetch: { _ in
                    fetchCalls.withLock { $0 += 1 }
                    return PodcastImportData(
                        subscription: SubscriptionRow(rssFeedUrl: applePageURL, title: "Bad"),
                        feedEpisodes: []
                    )
                },
                followed: { [] },
                subscribe: { _ in true },
                resolve: { _, _ in Self.resolveStatus("not_found") },
                appleLookup: { id, _ in
                    DiscoveryAppleLookupPodcast(
                        appleId: id, feedUrl: invalid, title: "Lookup",
                        description: "", imageUrl: "", link: "", author: ""
                    )
                }
            )
            page.loadViewIfNeeded()
            page.load(address: applePageURL)
            await settle(page)
            #expect(page.phase == .notAFeed, "invalid Lookup feedUrl: \(invalid ?? "nil")")
            #expect(fetchCalls.current == 0)
            Self.control("search-feed-row", in: page.view)?.sendActions(for: .touchUpInside)
            #expect(page.lastOpenedShow == nil)
        }

        // An RSS/other pasted directory page itself never loads or fetches.
        let directoryFetches = AddressLocked(0)
        let directoryPage = SearchFeedAddressViewController(
            context: nil,
            fetch: { _ in
                directoryFetches.withLock { $0 += 1 }
                return PodcastImportData(
                    subscription: SubscriptionRow(rssFeedUrl: xiaoyuzhouURL, title: "Bad"),
                    feedEpisodes: []
                )
            },
            followed: { [] },
            subscribe: { _ in true },
            resolve: { _, _ in Self.resolveStatus("not_found") }
        )
        directoryPage.loadViewIfNeeded()
        directoryPage.load(address: "https://podcasts.apple.com/not-a-podcast-page")
        await settle(directoryPage)
        #expect(directoryPage.phase == .notAFeed)
        #expect(directoryFetches.current == 0)
    }

    // MARK: - Helpers

    nonisolated private static func jsonData(_ object: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    nonisolated private static func resolveStatus(_ status: String) -> DiscoveryResolveResponse {
        var object: [String: Any] = ["status": status]
        if status == "failed" {
            object["retry_after_ms"] = 60_000
        }
        return try! JSONDecoder().decode(
            DiscoveryResolveResponse.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
    }

    nonisolated private static func resolveOK(
        feedURL: String,
        title: String,
        description: String,
        link: String = "https://example.test/show",
        author: String = "Author",
        categories: [String] = ["Tech"],
        email: String? = nil,
        imageURL: String = "https://cdn.example/show.jpg",
        newestPubDate: Int64? = 123_456,
        includeNewest: Bool = true
    ) -> DiscoveryResolveResponse {
        var channel: [String: Any] = [
            "title": title,
            "description": description,
            "image_url": imageURL,
            "link": link,
            "categories": categories,
            "author": author,
        ]
        if let email { channel["email"] = email }
        var object: [String: Any] = [
            "status": "ok",
            "feed_url": feedURL,
            "channel": channel,
            "newest_episode": NSNull(),
        ]
        if includeNewest {
            object["newest_episode"] = [
                "guid": NSNull(),
                "enclosure_url": "https://cdn.example/newest.mp3",
                "title": "Newest Episode",
                "description": "Newest notes kept",
                "duration_ms": 180_000,
                "pub_date_ms": newestPubDate.map { $0 as Any } ?? NSNull(),
                "image_url": NSNull(),
            ] as [String: Any]
        }
        return try! JSONDecoder().decode(
            DiscoveryResolveResponse.self,
            from: JSONSerialization.data(withJSONObject: object)
        )
    }

    private static func waitUntil(
        timeout: TimeInterval = 3,
        _ condition: @escaping @MainActor () async -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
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

    private static func control(_ identifier: String, in view: UIView) -> UIControl? {
        if let control = view as? UIControl, control.accessibilityIdentifier == identifier {
            return control
        }
        for subview in view.subviews {
            if let found = control(identifier, in: subview) { return found }
        }
        return nil
    }

    // MARK: - Helpers

    private final class CallLog: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: [String] = []
        func record(_ value: String) { lock.lock(); stored.append(value); lock.unlock() }
        var entries: [String] { lock.lock(); defer { lock.unlock() }; return stored }
    }

    private static func button(_ identifier: String, in view: UIView) -> UIButton? {
        if let button = view as? UIButton, button.accessibilityIdentifier == identifier { return button }
        for subview in view.subviews {
            if let found = button(identifier, in: subview) { return found }
        }
        return nil
    }

    private static func label(_ identifier: String, in view: UIView) -> UILabel? {
        if let label = view as? UILabel, label.accessibilityIdentifier == identifier { return label }
        for subview in view.subviews {
            if let found = label(identifier, in: subview) { return found }
        }
        return nil
    }
}
