import UIKit
import Observation
import AnycastKit

// MARK: - Compact bar geometry

/// Inputs and results are in the overlay's coordinates. No cell is needed:
/// scrolling the header offscreen does not require a live cell.
nonisolated struct ChannelBarGeometry: Equatable {
    static let coverSize: CGFloat = 72
    static let minimumScale: CGFloat = 0.65
    static let verticalPadding: CGFloat = 8
    static let dockingTravel = coverSize * (1 - minimumScale)

    var safeAreaTop: CGFloat
    var titleHeight: CGFloat

    /// The title alone determines the docked height; the author fades away.
    var barContentHeight: CGFloat {
        max(Self.coverSize, titleHeight) * Self.minimumScale + 2 * Self.verticalPadding
    }
    var bottom: CGFloat { safeAreaTop + barContentHeight }

    struct Placement: Equatable {
        var progress: CGFloat
        var scale: CGFloat
        var cover: CGRect
        var titleBlock: CGRect

        var authorAlpha: CGFloat {
            let t = min(1, max(0, (progress - 0.3) / 0.4))
            return 1 - t * t * (3 - 2 * t)
        }

        var backdropAlpha: CGFloat { min(1, max(0, (progress - 0.5) / 0.5)) }
    }

    func placement(cover: CGRect?, titleBlock: CGRect) -> Placement {
        let progress = cover.map {
            min(1, max(0, (safeAreaTop + Self.verticalPadding - $0.minY) / Self.dockingTravel))
        } ?? 1
        let scale = 1 - (1 - Self.minimumScale) * progress
        let source = cover ?? .zero
        // Once the nodes enter the bar, consume further scroll as scaling.
        // Cancelling that travel avoids dipping above the slot and returning.
        let consumedTravel = progress * Self.dockingTravel
        let coverOrigin = source.origin.applying(CGAffineTransform(translationX: 0, y: consumedTravel))
        let titleOrigin = titleBlock.origin.applying(CGAffineTransform(translationX: 0, y: consumedTravel))
        let coverSide = Self.coverSize * scale
        let dockedCover = CGPoint(
            x: Spacing.pageH,
            y: safeAreaTop + Self.verticalPadding
        )
        let dockedTitle = CGPoint(
            x: Spacing.pageH + (Self.coverSize + 12) * Self.minimumScale,
            y: safeAreaTop + (barContentHeight - titleHeight * Self.minimumScale) / 2
        )
        func interpolate(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
            CGPoint(x: a.x + (b.x - a.x) * progress, y: a.y + (b.y - a.y) * progress)
        }
        return Placement(
            progress: progress, scale: scale,
            cover: CGRect(origin: interpolate(coverOrigin, dockedCover),
                          size: CGSize(width: coverSide, height: coverSide)),
            titleBlock: CGRect(origin: interpolate(titleOrigin, dockedTitle),
                               size: CGSize(width: titleBlock.width * scale, height: titleBlock.height * scale))
        )
    }
}

// MARK: - Pure reducers (channel.dart / 05 §11)

/// Subscription capsule tristate (channel.dart:558-592).
enum ChannelSubscriptionDisplay: Equatable {
    case loading
    case subscribe
    case unsubscribe

    /// Loading ONLY while the subscription status itself is unknown (the
    /// local DB exists-check) or the channel title is missing. Deliberate
    /// divergence from Dart, which gates on the full feed `isLoading` —
    /// here the capsule shows the locally-known state immediately instead
    /// of spinning through the network fetch.
    static func display(subscribed: Bool, subscriptionChecked: Bool, hasTitle: Bool) -> ChannelSubscriptionDisplay {
        guard subscriptionChecked, hasTitle else {
            return .loading
        }
        return subscribed ? .unsubscribe : .subscribe
    }
}

/// What the Channel body shows under the header while its feed loads (P1.4
/// loading rule): rows when there are any, a skeleton only after the wait
/// passes 300 ms and only once the page has its title (before that the
/// in-flow spinner owns loading).
enum ChannelBodyDisplay: Equatable {
    case rows
    case skeleton
    case blank
    case empty
}

enum ChannelBodyReducer {
    static func display(
        hasEpisodes: Bool, isLoading: Bool, hasTitle: Bool, skeletonDue: Bool
    ) -> ChannelBodyDisplay {
        if hasEpisodes { return .rows }
        if isLoading { return hasTitle && skeletonDue ? .skeleton : .blank }
        return .empty
    }
}

/// Header byline: a search-result seed often has no author, so the feed's
/// `itunes:author` fills it; nil (no line shown) when neither has one.
enum ChannelHeaderLogic {
    static func author(seed: String?, feed: String?) -> String? {
        for candidate in [seed, feed] {
            if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
                return trimmed
            }
        }
        return nil
    }
}

/// The Newest/Oldest OrderChooser ↔ isReversed mapping
/// (channel.dart:71-92: Newest = !isReversed).
enum ChannelOrderMapping {
    static func isReversed(selectedIndex: Int) -> Bool { selectedIndex == 1 }
    static func selectedIndex(isReversed: Bool) -> Int { isReversed ? 1 : 0 }
    /// showEpisodes = isReversed ? episodes.reversed() : episodes.
    static func showEpisodes(_ episodes: [FeedEpisodeRow], isReversed: Bool) -> [FeedEpisodeRow] {
        isReversed ? episodes.reversed() : episodes
    }
}

/// In-channel search filter (channel.dart:781-785): case-insensitive
/// `contains` over the title; a nil title contributes "" instead of
/// crashing (K4 family — `e.title!`).
enum ChannelSearchFilter {
    static func apply(_ query: String, to episodes: [FeedEpisodeRow]) -> [FeedEpisodeRow] {
        // Dart `contains("")` is true — an empty needle matches everything.
        let needle = query.lowercased()
        if needle.isEmpty { return episodes }
        return episodes.filter { ($0.title ?? "").lowercased().contains(needle) }
    }
}

/// Channel-page add-to-playlist gate (channel.dart:152-155 / 831-834): the
/// `if (inPlaylist) return` guard exists ONLY on Channel + ChannelSearch
/// (03 §2.6 correction) — the icon shows the check variant and taps no-op.
enum ChannelPlaylistGate {
    enum Action: Equatable { case flyInAndInsert, blocked }
    static func action(inPlaylist: Bool) -> Action {
        inPlaylist ? .blocked : .flyInAndInsert
    }
}

enum ChannelPlaylistLogic {
    static let defaultPlaylistID: Int64 = 1

    /// feed2playlist (states/feed_episode.dart:59-77).
    static func playlistRow(from episode: FeedEpisodeRow, playlistId: Int64) -> PlaylistEpisodeRow {
        PlaylistEpisodeRow(
            title: episode.title,
            description: episode.description,
            duration: episode.duration,
            enclosureUrl: episode.enclosureUrl,
            pubDate: episode.pubDate,
            imageUrl: episode.imageUrl,
            channelTitle: episode.channelTitle,
            rssFeedUrl: episode.rssFeedUrl,
            playlistId: playlistId,
            // feed2playlist explicitly maps 'playedDuration': 0
            // (states/feed_episode.dart:74) — a fresh queue row stores a
            // non-NULL zero, not NULL.
            playedDuration: 0
        )
    }

    /// addToPlaylist insertion slot (states/feed_episode.dart:87-100):
    /// target list is the current playlist and the episode IS the current
    /// episode → nil (no-op, keep the existing row); current playlist but a
    /// different episode → 1 (below the queue head); otherwise → 0 (top).
    static func addToPlaylistIndex(
        currentPlaylistId: Int64?,
        targetPlaylistId: Int64,
        currentEnclosureURL: String?,
        episodeEnclosureURL: String?
    ) -> Int? {
        guard currentPlaylistId == targetPlaylistId else { return 0 }
        if let current = currentEnclosureURL, !current.isEmpty,
           current == episodeEnclosureURL {
            return nil
        }
        return 1
    }
}

// MARK: - View model (lib/states/channel.dart)

/// Channel page state. Same-session reuse WITHOUT refetch is the K34 ruling
/// (05 §11: the Dart channel view model is cached by URL and retained across
/// sheet closes — replicate that exactly) — instances live in
/// `ChannelSessionStore` and survive sheet close for the whole session; only
/// a cache miss constructs and prepares one.
@MainActor
@Observable
final class ChannelViewModel {

    let rssFeedURL: String

    /// The seed subscription (PodcastCard / Detail reference); replaced
    /// wholesale by the fetched feed's subscription while the seed has no
    /// image URL (states/channel.dart:49-51).
    private(set) var channel: SubscriptionRow
    private(set) var episodes: [FeedEpisodeRow] = []
    private(set) var isLoading = true
    /// The last feed fetch returned nothing (offline, a dead address, a feed
    /// that does not parse). Distinct from a feed that loaded with no episodes.
    private(set) var fetchFailed = false
    private(set) var subscribed = false
    /// Whether the local DB exists-check has settled — the subscription
    /// capsule can render before the network fetch finishes (it used to
    /// spin through the whole feed load).
    private(set) var subscriptionChecked = false
    var isReversed = false

    /// The share short link, fetched once per session entry in the
    /// background so Share can present at once. nil until (unless) it
    /// arrives; a failed fetch keeps nil and the long URL is shared.
    @ObservationIgnored private(set) var shortShareURL: URL?
    @ObservationIgnored private var shortShareFetchStarted = false

    private let fetcher: RSSFetcher
    private let subscriptions: SubscriptionRepository
    private let feeds: FeedRepository

    init(
        rssFeedURL: String,
        seed: SubscriptionRow,
        fetcher: RSSFetcher,
        subscriptions: SubscriptionRepository,
        feeds: FeedRepository
    ) {
        self.rssFeedURL = rssFeedURL
        self.channel = seed
        self.fetcher = fetcher
        self.subscriptions = subscriptions
        self.feeds = feeds
    }

    var showEpisodes: [FeedEpisodeRow] {
        ChannelOrderMapping.showEpisodes(episodes, isReversed: isReversed)
    }

    var hasTitle: Bool { channel.title != nil }

    /// onInit → load(): exists-check, then the full single-URL RSS fetch
    /// (`listAllEpisodes`, onlyFirstEpisode: false — the P1 "always newest"
    /// behavior, 08 §11.2).
    func prepare() async {
        do {
            subscribed = try await subscriptions.get(byRSSFeedURL: rssFeedURL) != nil
            subscriptionChecked = true
        } catch {
            // A failed exists-check keeps the previous/unknown state: the
            // Dart constructor reads the in-memory SubscriptionController
            // (states/channel.dart:31-32 — no failure path), so a transient
            // read error must not render as "not subscribed".
        }
        // Rows this show already has in the inbox appear at once; the
        // network fetch below replaces them with the full list.
        if episodes.isEmpty,
           let local = try? await feeds.list(byRSSFeedURL: rssFeedURL), !local.isEmpty {
            episodes = local
        }
        await fetchFeed()
    }

    /// Starts the background short-link fetch once per entry.
    func prefetchShortShareURL(_ fetch: @escaping () async -> URL?) {
        guard !shortShareFetchStarted else { return }
        shortShareFetchStarted = true
        Task { [weak self] in
            if let url = await fetch() {
                self?.shortShareURL = url
            } else {
                // A failed fetch may be retried on the next appearance.
                self?.shortShareFetchStarted = false
            }
        }
    }

    /// The Retry under "Couldn’t load this show.": the same fetch again.
    func retryFetch() async {
        fetchFailed = false
        isLoading = true
        await fetchFeed()
    }

    private func fetchFeed() async {
        let podcasts = await fetcher.fetchPodcasts(urls: [rssFeedURL], onlyFirstEpisode: false)
        if let podcast = podcasts.first {
            episodes = podcast.feedEpisodes
            if (channel.imageUrl ?? "").isEmpty {
                channel = podcast.subscription
            }
            channel.author = ChannelHeaderLogic.author(seed: channel.author, feed: podcast.subscription.author)
            fetchFailed = false
        } else {
            fetchFailed = true
        }
        isLoading = false
    }

    /// subscribe() (states/channel.dart:55-63): newest episode enters the
    /// inbox, lastUpdated tracks it, then the subscription row is written.
    ///
    /// Returns whether the newest episode was newly put into the inbox (false
    /// when there is none, it was already there, or the write failed).
    @discardableResult
    func subscribe() async -> Bool {
        subscribed = true
        var insertedLatest = false
        if let newest = episodes.first {
            let existing = (try? await feeds.list(byRSSFeedURL: rssFeedURL)) ?? []
            let alreadyThere = newest.enclosureUrl.map { url in existing.contains { $0.enclosureUrl == url } } ?? false
            do {
                try await feeds.insertMany([newest])
                insertedLatest = !alreadyThere
            } catch {
                insertedLatest = false
            }
            channel.lastUpdated = newest.pubDate
        }
        try? await subscriptions.addMany([channel])
        NotificationCenter.default.post(name: ShowsShelfLayout.subscriptionsDidChange, object: nil)
        return insertedLatest
    }

    func unsubscribe() async {
        subscribed = false
        try? await subscriptions.remove(channel)
        NotificationCenter.default.post(name: ShowsShelfLayout.subscriptionsDidChange, object: nil)
    }
}

#if DEBUG
extension ChannelViewModel {
    /// Installs a loaded feed without the network (hosted list tests).
    func loadForTests(episodes: [FeedEpisodeRow]) {
        self.episodes = episodes
        isLoading = false
        fetchFailed = false
        subscriptionChecked = true
        shortShareFetchStarted = true
    }

    func setShortShareURLForTests(_ url: URL?) { shortShareURL = url }
}
#endif

// MARK: - Session store (K34)

/// rssFeedURL-keyed cache of channel view models, kept across sheet closes
/// for the whole session — the native form of the Dart `Get.lazyPut(tag)`
/// reuse quirk (K34: replicate, 05 §11 / 08 §12.2). The factory is injectable
/// so the K34 hit/miss/invalidation behavior is testable.
@MainActor
final class ChannelSessionStore {

    static let shared = ChannelSessionStore()

    private var cache: [String: ChannelViewModel] = [:]
    private let injectedFactory: (@MainActor (String, SubscriptionRow?) -> ChannelViewModel)?

    init(factory: (@MainActor (String, SubscriptionRow?) -> ChannelViewModel)? = nil) {
        self.injectedFactory = factory
    }

    /// Production entry: returns the cached model (isNew = false, NO
    /// prepare — no refetch on same-session reopen) or constructs the live
    /// one through the injected context (isNew = true — the caller drives
    /// `prepare()`).
    func entry(
        context: UIContext,
        rssFeedURL: String,
        seed: SubscriptionRow? = nil
    ) -> (model: ChannelViewModel, isNew: Bool) {
        if let cached = cache[rssFeedURL] {
            return (cached, false)
        }
        let model: ChannelViewModel
        if let injectedFactory {
            model = injectedFactory(rssFeedURL, seed)
        } else {
            model = ChannelViewModel(
                rssFeedURL: rssFeedURL,
                seed: seed ?? SubscriptionRow(rssFeedUrl: rssFeedURL),
                fetcher: RSSFetcher(client: HTTPClient(), userAgent: AppConfiguration.rssUserAgent),
                subscriptions: context.database.subscriptionRepository(),
                feeds: context.database.feedRepository()
            )
        }
        cache[rssFeedURL] = model
        return (model, true)
    }

    /// Context-free variant for injected-factory stores (unit tests).
    func entry(
        rssFeedURL: String,
        seed: SubscriptionRow? = nil
    ) -> (model: ChannelViewModel, isNew: Bool) {
        guard let injectedFactory else {
            preconditionFailure("context-free entry requires an injected factory")
        }
        if let cached = cache[rssFeedURL] {
            return (cached, false)
        }
        let model = injectedFactory(rssFeedURL, seed)
        cache[rssFeedURL] = model
        return (model, true)
    }

    /// Test/future invalidation point; production never removes (K34).
    func remove(rssFeedURL: String) {
        cache[rssFeedURL] = nil
    }

    func removeAll() {
        cache.removeAll()
    }
}
