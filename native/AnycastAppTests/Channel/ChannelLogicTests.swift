import UIKit
import Testing
import AnycastKit
@testable import Anycast

/// Channel page pure logic: compact-bar and header geometry,
/// OrderChooser mapping, subscription tristate, the channel-page
/// inPlaylist guard, search filter, playlist insertion semantics, and the
/// K34 session store (hit / miss / invalidation).
@MainActor
struct ChannelLogicTests {

    @Test("The bar tracks its placeholders at rest and docks without a header cell")
    func barEndpoints() {
        let slots = ChannelHeaderLayout.measure(width: 390, title: "Test show", author: "Author", category: .large)
        let geo = ChannelBarGeometry(safeAreaTop: 59, titleHeight: slots.titleHeight)
        let cover = slots.cover.offsetBy(dx: 0, dy: 59)
        let title = slots.titleBlock.offsetBy(dx: 0, dy: 59)
        let rest = geo.placement(cover: cover, titleBlock: title)
        #expect(rest.progress == 0)
        #expect(rest.scale == 1)
        #expect(rest.cover == cover)
        #expect(rest.titleBlock == title)
        let docked = geo.placement(cover: nil, titleBlock: title)
        #expect(docked.progress == 1)
        #expect(abs(docked.scale - 0.65) < 0.0001)
        #expect(abs(docked.cover.minY - (geo.safeAreaTop + 8)) < 0.0001)
        #expect(abs(docked.titleBlock.minY + slots.titleHeight * 0.65 / 2 - (geo.safeAreaTop + geo.barContentHeight / 2)) < 0.0001)
        #expect(docked.cover.minX == Spacing.pageH)
    }

    @Test("Docking progress rises and both nodes share a monotonic scale from 1 to 0.65")
    func barInterpolation() {
        let geo = ChannelBarGeometry(safeAreaTop: 59, titleHeight: 60)
        let title = CGRect(x: 100, y: 90, width: 220, height: 60)
        var lastScale: CGFloat = 1
        var lastProgress: CGFloat = 0
        var lastCoverY: CGFloat = .greatestFiniteMagnitude
        for offset in stride(from: CGFloat(-40), through: 200, by: 2) {
            let cover = CGRect(x: Spacing.pageH, y: 83 - offset, width: 72, height: 72)
            let result = geo.placement(cover: cover, titleBlock: title.offsetBy(dx: 0, dy: -offset))
            #expect(result.progress >= lastProgress)
            #expect(result.cover.minY <= lastCoverY + 0.0001)
            #expect(result.scale <= lastScale)
            #expect(result.scale >= 0.65)
            #expect(abs(result.cover.width / 72 - result.titleBlock.width / title.width) < 0.0001)
            lastScale = result.scale
            lastProgress = result.progress
            lastCoverY = result.cover.minY
        }
        #expect(lastProgress == 1)
    }

    @Test("Accessibility text grows the bar instead of scaling below 0.65")
    func accessibilityBarHeight() {
        let normal = ChannelBarGeometry(safeAreaTop: 59, titleHeight: 50)
        let large = ChannelBarGeometry(safeAreaTop: 59, titleHeight: 200)
        #expect(abs(normal.barContentHeight - 62.8) < 0.0001)
        #expect(large.barContentHeight > normal.barContentHeight)
        let docked = large.placement(cover: nil, titleBlock: CGRect(x: 100, y: 0, width: 220, height: 200))
        #expect(abs(docked.scale - 0.65) < 0.0001)
        #expect(docked.titleBlock.minY >= large.safeAreaTop + ChannelBarGeometry.verticalPadding)
        #expect(docked.titleBlock.maxY <= large.bottom - ChannelBarGeometry.verticalPadding)
    }

    @Test("Header slots are deterministic and center short titles but top-align tall titles")
    func headerSlots() {
        let short = ChannelHeaderLayout.measure(width: 390, title: "Show", author: nil, category: .large)
        #expect(short.cover.size == CGSize(width: 72, height: 72))
        #expect(short.titleBlock.minX == short.cover.maxX + 12)
        #expect(short.titleBlock.midY == short.cover.midY)
        #expect(short == ChannelHeaderLayout.measure(width: 390, title: "Show", author: nil, category: .large))
        let tall = ChannelHeaderLayout.measure(width: 320, title: "A long title that fills two lines",
                                              author: "Author", category: .accessibilityExtraExtraExtraLarge)
        #expect(tall.titleBlock.height > 72)
        #expect(tall.titleBlock.minY == tall.cover.minY)
        #expect(tall.titleBlock.maxX == 320 - Spacing.pageH)
        #expect(ChannelHeaderLayout.author(title: " The Show ", author: "the show") == nil)
        #expect(ChannelHeaderLayout.author(title: "Show", author: "  ") == nil)
    }

    @Test("The resting bar ignores node hits; travelling nodes and the opaque backdrop accept taps")
    func barHitTesting() {
        let slots = ChannelHeaderLayout.measure(width: 390, title: "Show", author: nil, category: .large)
        let geometry = ChannelBarGeometry(safeAreaTop: 59, titleHeight: slots.titleHeight)
        let bar = ChannelCompactBar(frame: CGRect(x: 0, y: 0, width: 390, height: geometry.bottom))
        bar.configure(channel: SubscriptionRow(title: "Show"))
        let cover = slots.cover.offsetBy(dx: 0, dy: 59)
        let title = slots.titleBlock.offsetBy(dx: 0, dy: 59)
        bar.apply(geometry.placement(cover: cover, titleBlock: title), slots: slots)
        #expect(bar.hitTest(CGPoint(x: 380, y: 20), with: nil) == nil)
        #expect(bar.hitTest(CGPoint(x: cover.midX, y: cover.maxY - 1), with: nil) == nil)
        #expect(bar.hitTest(CGPoint(x: title.midX, y: title.midY), with: nil) == nil)
        let travelling = geometry.placement(
            cover: cover.offsetBy(dx: 0, dy: -20), titleBlock: title.offsetBy(dx: 0, dy: -20)
        )
        #expect(travelling.progress > 0 && travelling.progress < 0.5)
        bar.apply(travelling, slots: slots)
        #expect(bar.hitTest(CGPoint(x: travelling.cover.midX, y: travelling.cover.midY), with: nil) === bar)
        #expect(bar.hitTest(CGPoint(x: 380, y: 20), with: nil) == nil)
        bar.apply(geometry.placement(cover: nil, titleBlock: title), slots: slots)
        #expect(bar.hitTest(CGPoint(x: 380, y: 20), with: nil) === bar)
        #expect(bar.hitTest(CGPoint(x: 380, y: geometry.bottom + 20), with: nil) == nil)
    }

    @Test("The author fades with smoothstep from 0.3 to 0.7 and the backdrop fades from 0.5 to 1")
    func authorAndBackdropCurves() {
        let geometry = ChannelBarGeometry(safeAreaTop: 59, titleHeight: 56)
        var placement = geometry.placement(cover: nil, titleBlock: .zero)
        let samples: [(CGFloat, CGFloat)] = [(0, 1), (0.3, 1), (0.4, 0.84375), (0.5, 0.5), (0.6, 0.15625), (0.7, 0), (1, 0)]
        for (progress, alpha) in samples {
            placement.progress = progress
            #expect(abs(placement.authorAlpha - alpha) < 0.0001)
        }
        for (progress, alpha): (CGFloat, CGFloat) in [(0, 0), (0.5, 0), (0.7, 0.4), (0.75, 0.5), (1, 1)] {
            placement.progress = progress
            #expect(abs(placement.backdropAlpha - alpha) < 0.0001)
        }
    }

    @Test("Docked titles center by their own height at default and accessibility sizes; covers stay top-anchored")
    func dockedTitleCentering() {
        for category in [UIContentSizeCategory.large, .extraExtraExtraLarge, .accessibilityExtraExtraExtraLarge] {
            let slots = ChannelHeaderLayout.measure(width: 320, title: "A show title that fills two lines",
                                                   author: "An author", category: category)
            let geometry = ChannelBarGeometry(safeAreaTop: 59, titleHeight: slots.titleHeight)
            let docked = geometry.placement(cover: nil, titleBlock: slots.titleBlock)
            let titleCenter = docked.titleBlock.minY + slots.titleHeight * docked.scale / 2
            #expect(abs(titleCenter - (geometry.safeAreaTop + geometry.barContentHeight / 2)) < 0.0001)
            #expect(abs(docked.cover.minY - (geometry.safeAreaTop + 8)) < 0.0001)
            #expect(docked.authorAlpha == 0)
            #expect(slots.authorHeight > 0)
        }
    }

    @Test("Bar height follows the title at every size and excludes author height")
    func barHeightUsesTitleOnly() {
        for height: CGFloat in [28, 56, 72, 90, 200] {
            let geometry = ChannelBarGeometry(safeAreaTop: 59, titleHeight: height)
            #expect(abs(geometry.barContentHeight - (max(72, height) * 0.65 + 16)) < 0.0001)
        }
        let slots = ChannelHeaderLayout.measure(width: 320, title: "A show title that fills two lines",
                                               author: "An author", category: .large)
        let normal = ChannelBarGeometry(safeAreaTop: 59, titleHeight: slots.titleHeight)
        #expect(abs(normal.barContentHeight - 62.8) < 0.0001)
    }

    @Test("Author accessibility follows the fade and the header reading order stays current")
    func authorAccessibility() throws {
        let slots = ChannelHeaderLayout.measure(width: 390, title: "Show", author: "Author", category: .large)
        let geometry = ChannelBarGeometry(safeAreaTop: 59, titleHeight: slots.titleHeight)
        let bar = ChannelCompactBar(frame: CGRect(x: 0, y: 0, width: 390, height: geometry.bottom))
        bar.configure(channel: SubscriptionRow(title: "Show", author: "Author"))
        let header = ChannelHeaderCell()
        header.configure(channel: SubscriptionRow(title: "Show"), expanded: false, subscription: .subscribe, loading: false)
        header.headerAccessibilityElements = { bar.headerAccessibilityElements }
        let author = try #require(bar.headerAccessibilityElements.last as? UILabel)
        var placement = geometry.placement(cover: nil, titleBlock: slots.titleBlock)
        placement.progress = 0.3
        bar.apply(placement, slots: slots)
        #expect(author.alpha == 1)
        #expect(!author.accessibilityElementsHidden)
        #expect(header.accessibilityElements?.count == 5)
        placement.progress = 0.7
        bar.apply(placement, slots: slots)
        #expect(author.alpha == 0)
        #expect(author.accessibilityElementsHidden)
        #expect(header.accessibilityElements?.count == 4)
        placement.progress = 0
        bar.apply(placement, slots: slots)
        #expect(header.accessibilityElements?.count == 5)
        bar.configure(channel: SubscriptionRow(title: "Show", author: "Show"))
        #expect(header.accessibilityElements?.count == 4)
        #expect(header.descriptionText.accessibilityIdentifier == "channel-description")
    }

    @Test("Title paragraphs wrap; the label alone truncates the last line")
    func titleParagraphWraps() {
        let attributes = ChannelHeaderLayout.titleAttributes(traits: UITraitCollection(preferredContentSizeCategory: .large))
        let paragraph = attributes[.paragraphStyle] as? NSParagraphStyle
        #expect(paragraph?.lineBreakMode != .byTruncatingTail)
    }

    @Test("Header author: seed first, then the feed, nil when both are blank")
    func headerAuthor() {
        #expect(ChannelHeaderLogic.author(seed: "NPR", feed: "Other") == "NPR")
        #expect(ChannelHeaderLogic.author(seed: nil, feed: "The Moth") == "The Moth")
        #expect(ChannelHeaderLogic.author(seed: "  ", feed: " The Moth ") == "The Moth")
        #expect(ChannelHeaderLogic.author(seed: "", feed: nil) == nil)
    }

    // MARK: - Subscribe toggle presentation

    @Test("Subscribe toggle icon and label per display state")
    func subscribeToggle() {
        #expect(ChannelSubscriptionDisplay.subscribe.toggleIcon === AppIcons.subscribe)
        #expect(ChannelSubscriptionDisplay.subscribe.toggleAccessibilityLabel == "Follow")
        #expect(ChannelSubscriptionDisplay.unsubscribe.toggleIcon === AppIcons.subscribed)
        #expect(ChannelSubscriptionDisplay.unsubscribe.toggleAccessibilityLabel == "Following")
        #expect(ChannelSubscriptionDisplay.loading.toggleIcon === AppIcons.subscribe)
        #expect(ChannelSubscriptionDisplay.loading.toggleAccessibilityLabel == "Checking follow status")
    }

    // MARK: - OrderChooser (channel.dart:199-246 / 71-92)

    @Test("Newest/Oldest selection maps to isReversed and back")
    func orderMapping() {
        #expect(!ChannelOrderMapping.isReversed(selectedIndex: 0))
        #expect(ChannelOrderMapping.isReversed(selectedIndex: 1))
        #expect(ChannelOrderMapping.selectedIndex(isReversed: false) == 0)
        #expect(ChannelOrderMapping.selectedIndex(isReversed: true) == 1)
    }

    @Test("showEpisodes: Newest keeps order, Oldest reverses")
    func showEpisodesOrdering() {
        let episodes = [
            FeedEpisodeRow(enclosureUrl: "a"),
            FeedEpisodeRow(enclosureUrl: "b"),
            FeedEpisodeRow(enclosureUrl: "c"),
        ]
        #expect(ChannelOrderMapping.showEpisodes(episodes, isReversed: false).map(\.enclosureUrl) == ["a", "b", "c"])
        #expect(ChannelOrderMapping.showEpisodes(episodes, isReversed: true).map(\.enclosureUrl) == ["c", "b", "a"])
    }

    // MARK: - Subscription tristate (channel.dart:558-592)

    @Test("Subscription display tristate reducer")
    func subscriptionDisplay() {
        // Loading ONLY while the local exists-check is unsettled or the
        // title is unknown — an in-flight feed fetch (the old isLoading
        // gate) must NOT keep the capsule spinning.
        #expect(ChannelSubscriptionDisplay.display(subscribed: false, subscriptionChecked: false, hasTitle: true) == .loading)
        #expect(ChannelSubscriptionDisplay.display(subscribed: true, subscriptionChecked: false, hasTitle: true) == .loading)
        #expect(ChannelSubscriptionDisplay.display(subscribed: false, subscriptionChecked: true, hasTitle: false) == .loading)
        #expect(ChannelSubscriptionDisplay.display(subscribed: true, subscriptionChecked: true, hasTitle: false) == .loading)
        // Settled states.
        #expect(ChannelSubscriptionDisplay.display(subscribed: false, subscriptionChecked: true, hasTitle: true) == .subscribe)
        #expect(ChannelSubscriptionDisplay.display(subscribed: true, subscriptionChecked: true, hasTitle: true) == .unsubscribe)
    }

    // MARK: - inPlaylist guard (channel.dart:152-155 / 831-834)

    @Test("Channel-page add gate: check icon and no-op when already in a playlist")
    func playlistGate() {
        #expect(ChannelPlaylistGate.action(inPlaylist: true) == .blocked)
        #expect(ChannelPlaylistGate.action(inPlaylist: false) == .flyInAndInsert)
    }

    // MARK: - Channel search filter (channel.dart:781-785)

    @Test("In-channel filter: case-insensitive contains over titles")
    func searchFilter() {
        let episodes = [
            FeedEpisodeRow(title: "Deep Work", enclosureUrl: "a"),
            FeedEpisodeRow(title: "deep dive", enclosureUrl: "b"),
            FeedEpisodeRow(title: nil, enclosureUrl: "c"),   // K4: nil title never crashes
            FeedEpisodeRow(title: "Unrelated", enclosureUrl: "d"),
        ]
        let filtered = ChannelSearchFilter.apply("deep", to: episodes)
        #expect(filtered.map(\.enclosureUrl) == ["a", "b"])

        // Empty needle matches everything (contains("")); nil-title rows
        // participate as "".
        #expect(ChannelSearchFilter.apply("", to: episodes).count == 4)
        #expect(ChannelSearchFilter.apply("work", to: episodes).map(\.enclosureUrl) == ["a"])
    }

    // MARK: - Playlist insertion semantics (states/feed_episode.dart:80-105)

    @Test("addToPlaylistIndex: current-playlist special cases")
    func addToPlaylistIndex() {
        let target: Int64 = ChannelPlaylistLogic.defaultPlaylistID
        // Not the current playlist → top.
        #expect(ChannelPlaylistLogic.addToPlaylistIndex(
            currentPlaylistId: nil, targetPlaylistId: target,
            currentEnclosureURL: "x", episodeEnclosureURL: "y") == 0)
        #expect(ChannelPlaylistLogic.addToPlaylistIndex(
            currentPlaylistId: 7, targetPlaylistId: target,
            currentEnclosureURL: "x", episodeEnclosureURL: "y") == 0)
        // Current playlist, different episode → below the head (index 1).
        #expect(ChannelPlaylistLogic.addToPlaylistIndex(
            currentPlaylistId: target, targetPlaylistId: target,
            currentEnclosureURL: "x", episodeEnclosureURL: "y") == 1)
        // The current episode itself → no-op.
        #expect(ChannelPlaylistLogic.addToPlaylistIndex(
            currentPlaylistId: target, targetPlaylistId: target,
            currentEnclosureURL: "same", episodeEnclosureURL: "same") == nil)
        // Nil current enclosure behaves as "not the current episode".
        #expect(ChannelPlaylistLogic.addToPlaylistIndex(
            currentPlaylistId: target, targetPlaylistId: target,
            currentEnclosureURL: nil, episodeEnclosureURL: "y") == 1)
    }

    @Test("feed2playlist maps every field with the default playlist id")
    func playlistRowMapping() {
        let episode = FeedEpisodeRow(
            title: "t", description: "d", duration: 1000, enclosureUrl: "e",
            pubDate: 123, imageUrl: "i", channelTitle: "c", rssFeedUrl: "r"
        )
        let row = ChannelPlaylistLogic.playlistRow(from: episode, playlistId: 1)
        #expect(row.title == "t")
        #expect(row.description == "d")
        #expect(row.duration == 1000)
        #expect(row.enclosureUrl == "e")
        #expect(row.pubDate == 123)
        #expect(row.imageUrl == "i")
        #expect(row.channelTitle == "c")
        #expect(row.rssFeedUrl == "r")
        #expect(row.playlistId == 1)
    }

    // MARK: - K34 session store (same-session reuse without refetch)

    @Test("K34: hit/miss/invalidation over the rssFeedURL key")
    func sessionStoreReuse() async throws {
        // A throwaway database backs the repositories the view models hold.
        let database = try await AppDatabase.openAt(
            URL(fileURLWithPath: NSTemporaryDirectory())
                .appendingPathComponent("channel-store-\(UUID().uuidString).sqlite3")
        )
        let urlA = "https://example.com/a.rss"
        let urlB = "https://example.com/b.rss"
        var created = 0
        let store = ChannelSessionStore(factory: { url, seed in
            created += 1
            return ChannelViewModel(
                rssFeedURL: url,
                seed: seed ?? SubscriptionRow(rssFeedUrl: url, title: "S\(created)"),
                fetcher: RSSFetcher(client: HTTPClient(), userAgent: "test"),
                subscriptions: database.subscriptionRepository(),
                feeds: database.feedRepository()
            )
        })

        // Miss → creates (isNew — the caller drives prepare()).
        let first = store.entry(rssFeedURL: urlA)
        #expect(first.isNew)
        #expect(created == 1)

        // Hit → same instance, NOT new: no refetch on same-session reopen,
        // even with a different seed (the cache wins).
        let second = store.entry(rssFeedURL: urlA, seed: SubscriptionRow(rssFeedUrl: urlA, title: "other"))
        #expect(!second.isNew)
        #expect(second.model === first.model)
        #expect(created == 1)

        // A different URL is a separate entry.
        let other = store.entry(rssFeedURL: urlB)
        #expect(other.isNew)
        #expect(other.model !== first.model)
        #expect(created == 2)

        // Invalidation: after removal the next entry is a fresh model.
        store.remove(rssFeedURL: urlA)
        let third = store.entry(rssFeedURL: urlA)
        #expect(third.isNew)
        #expect(third.model !== first.model)
        #expect(created == 3)
    }
}
