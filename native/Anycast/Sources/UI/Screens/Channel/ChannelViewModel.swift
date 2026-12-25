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
/// Merges a successfully read feed subscription into the channel screen's
/// seed. Existing artwork rule: without a seed image the fetched row replaces
/// the seed metadata; with a seed image the seed stays. In both cases missing
/// description/author/link/categories/email are filled from the feed, and an
/// empty fetched value never erases a non-empty seed value.
enum ChannelMetadataMerge {
    private static func fill(_ preferred: String?, _ fallback: String?) -> String? {
        if let preferred, !preferred.isEmpty { return preferred }
        if let fallback, !fallback.isEmpty { return fallback }
        return preferred ?? fallback
    }

    static func merged(seed: SubscriptionRow, fetched: SubscriptionRow) -> SubscriptionRow {
        let seedHasArtwork = !(seed.imageUrl ?? "").isEmpty
        var merged: SubscriptionRow
        if seedHasArtwork {
            merged = seed
            merged.description = fill(seed.description, fetched.description)
            merged.author = ChannelHeaderLogic.author(seed: seed.author, feed: fetched.author)
            merged.link = fill(seed.link, fetched.link)
            merged.categories = fill(seed.categories, fetched.categories)
            merged.email = fill(seed.email, fetched.email)
        } else {
            merged = fetched
            merged.rssFeedUrl = fetched.rssFeedUrl ?? seed.rssFeedUrl
            merged.title = fill(fetched.title, seed.title)
            merged.description = fill(fetched.description, seed.description)
            merged.author = ChannelHeaderLogic.author(seed: fetched.author, feed: seed.author)
            merged.imageUrl = fill(fetched.imageUrl, seed.imageUrl)
            merged.link = fill(fetched.link, seed.link)
            merged.categories = fill(fetched.categories, seed.categories)
            merged.email = fill(fetched.email, seed.email)
            merged.lastUpdated = fetched.lastUpdated ?? seed.lastUpdated
        }
        return merged
    }
}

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
    /// The feed host refused the app's request (403/block page) or the shared
    /// preview service reported the feed as blocked.
    private(set) var accessRestricted = false
    /// Healthy replacements for an empty failed show. Populated only after a
    /// failed load; normal opens never request alternatives.
    private(set) var alternatives: [SubscriptionRow] = []
    private(set) var subscribed = false
    /// Whether the local DB exists-check has settled — the subscription
    /// capsule can render before the network fetch finishes (it used to
    /// spin through the whole feed load).
    private(set) var subscriptionChecked = false
    private(set) var isLoadingMore = false
    var isReversed = false {
        didSet {
            guard oldValue != isReversed else { return }
            orderDidChange()
        }
    }

    /// The share short link, fetched once per session entry in the
    /// background so Share can present at once. nil until (unless) it
    /// arrives; a failed fetch keeps nil and the long URL is shared.
    @ObservationIgnored private(set) var shortShareURL: URL?
    @ObservationIgnored private var shortShareFetchStarted = false

    private let fetcher: RSSFetcher
    private let subscriptions: SubscriptionRepository
    private let feeds: FeedRepository
    private let api: APIClient?
    private let auth: AuthController?
    private let contextID: ObjectIdentifier?
    private let nowEpochMilliseconds: () -> Int64
    private let countryProvider: @MainActor () -> String
    @ObservationIgnored private var alternativesTask: Task<Void, Never>?
    @ObservationIgnored private var alternativesGeneration: UInt64 = 0

    @ObservationIgnored private var didPrepare = false
    @ObservationIgnored private var poolActive = false
    @ObservationIgnored private var poolChannel: FeedSyncChannel?
    @ObservationIgnored private var poolFeedId: String?
    @ObservationIgnored private var poolIdentityMode: FeedSyncIdentityMode?
    @ObservationIgnored private var poolSyncCursor: String?
    @ObservationIgnored private var poolHistoryComplete = true
    @ObservationIgnored private var poolNewestEpisode: FeedEpisodeRow?
    @ObservationIgnored private var poolSubscription: SubscriptionRow?
    @ObservationIgnored private var newestEpisodes: [FeedEpisodeRow] = []
    @ObservationIgnored private var newestNextCursor: String?
    @ObservationIgnored private var oldestEpisodes: [FeedEpisodeRow] = []
    @ObservationIgnored private var oldestNextCursor: String?
    @ObservationIgnored private var oldestLoaded = false
    @ObservationIgnored private var seenNewestCursors: Set<String> = []
    @ObservationIgnored private var seenOldestCursors: Set<String> = []
    @ObservationIgnored private var allEpisodesComplete = false
    @ObservationIgnored private var completeNewestEpisodes: [FeedEpisodeRow] = []
    @ObservationIgnored private var loadGeneration: UInt64 = 0
    @ObservationIgnored private var pageFetchInFlight = false
    @ObservationIgnored private var oldestFetchInFlight = false
    @ObservationIgnored private var historyFallbackStarted = false
    @ObservationIgnored private var historyFallbackTask: Task<Void, Never>?
    @ObservationIgnored private var activeSessionPin: FeedPoolSessionPin?
    @ObservationIgnored private var sessionInvalidated = false
    @ObservationIgnored private let sessionInvalidation = FeedPoolSessionInvalidation()
    @ObservationIgnored private var initialLoadInProgress = false
    @ObservationIgnored private var loadAttemptToken: UInt64 = 0
    @ObservationIgnored private var initialLoadWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var activePageRequests: [UUID: Task<FeedPoolEpisodesResponse, Error>] = [:]
    @ObservationIgnored private var activePreviewRequests: [UUID: Task<FeedPoolPreviewResponse, Error>] = [:]
    @ObservationIgnored private var activeDirectRequests: [UUID: Task<RSSFetchOutcome, Never>] = [:]
    @ObservationIgnored private var previewBlocked = false
    @ObservationIgnored private var subscribeInFlight: Task<Bool, Never>?
    @ObservationIgnored private var subscribeToken: UUID?
    private struct TrustedPoolPreview {
        let feedId: String
        let syncCursor: String
        let newestEpisode: FeedEpisodeRow?
    }
    @ObservationIgnored private var directFallbackInFlight = false
    @ObservationIgnored private var directFallbackToken: UInt64 = 0
    @ObservationIgnored private var directFallbackFailed = false
    @ObservationIgnored private var directFallbackWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var directFallbackTask: Task<Void, Never>?
    @ObservationIgnored private var fallbackTrustedPreview: TrustedPoolPreview?
    @ObservationIgnored private var searchFillGeneration: UInt64 = 0
    @ObservationIgnored private var deepLinkLookupGeneration: UInt64 = 0
    @ObservationIgnored private var activeDeepLinkLookupTask: Task<FeedEpisodeRow?, Never>?

    /// Search results while the in-channel search is loading newest pages.
    /// Kept independent from the channel's Oldest/Newest display order so an
    /// Oldest page can never overwrite the search list.
    private(set) var searchResultsActive = false
    private(set) var searchResultEpisodes: [FeedEpisodeRow] = []

    init(
        rssFeedURL: String,
        seed: SubscriptionRow,
        fetcher: RSSFetcher,
        subscriptions: SubscriptionRepository,
        feeds: FeedRepository,
        api: APIClient? = nil,
        auth: AuthController? = nil,
        contextID: ObjectIdentifier? = nil,
        nowEpochMilliseconds: @escaping () -> Int64 = {
            Int64((Date().timeIntervalSince1970 * 1_000).rounded())
        },
        countryProvider: (@MainActor () -> String)? = nil
    ) {
        self.rssFeedURL = rssFeedURL
        self.channel = seed
        self.fetcher = fetcher
        self.subscriptions = subscriptions
        self.feeds = feeds
        self.api = api
        self.auth = auth
        self.contextID = contextID
        self.nowEpochMilliseconds = nowEpochMilliseconds
        let rawCountryProvider = countryProvider ?? { "US" }
        self.countryProvider = {
            SettingsCodec.discoveryCountryCode(for: rawCountryProvider())
        }
    }

    convenience init(
        context: UIContext,
        rssFeedURL: String,
        seed: SubscriptionRow? = nil,
        fetcher: RSSFetcher? = nil
    ) {
        self.init(
            rssFeedURL: rssFeedURL,
            seed: seed ?? SubscriptionRow(rssFeedUrl: rssFeedURL),
            fetcher: fetcher ?? RSSFetcher(
                client: context.api.client,
                userAgent: AppConfiguration.rssUserAgent
            ),
            subscriptions: context.database.subscriptionRepository(),
            feeds: context.database.feedRepository(),
            api: context.api,
            auth: context.auth,
            contextID: ObjectIdentifier(context),
            countryProvider: { [settingsBox = context.settingsBox] in settingsBox.current.countryCode }
        )
    }

    convenience init(
        rssFeedURL: String,
        seed: SubscriptionRow,
        fetcher: RSSFetcher,
        subscriptions: SubscriptionRepository,
        feeds: FeedRepository,
        api: APIClient? = nil,
        auth: AuthController? = nil,
        now: @escaping @MainActor () -> Date
    ) {
        self.init(
            rssFeedURL: rssFeedURL,
            seed: seed,
            fetcher: fetcher,
            subscriptions: subscriptions,
            feeds: feeds,
            api: api,
            auth: auth,
            nowEpochMilliseconds: {
                Int64((now().timeIntervalSince1970 * 1_000).rounded())
            }
        )
    }

    var showEpisodes: [FeedEpisodeRow] {
        ChannelOrderMapping.showEpisodes(episodes, isReversed: isReversed)
    }

    var hasTitle: Bool { channel.title != nil }

    /// The true newest episode regardless of the selected display order.
    var latestEpisode: FeedEpisodeRow? {
        if poolActive {
            return poolNewestEpisode ?? newestEpisodes.first ?? episodes.first
        }
        return episodes.first
    }

    var searchEpisodes: [FeedEpisodeRow] {
        searchResultsActive ? searchResultEpisodes : showEpisodes
    }

    private func captureSessionPin() -> FeedPoolSessionPin {
        makeFeedPoolSessionPin(
            auth: auth,
            contextID: contextID
        )
    }

    private func sessionMatches(_ pin: FeedPoolSessionPin) -> Bool {
        guard activeSessionPin == pin, !sessionInvalidated else { return false }
        return feedPoolSessionMatches(
            auth: auth,
            pin: pin
        )
    }

    private func makeSessionGuard(_ pin: FeedPoolSessionPin) -> @Sendable () -> Bool {
        let identityGuard = makeFeedPoolSessionGuard(
            auth: auth,
            pin: pin
        )
        let invalidation = sessionInvalidation
        return {
            !invalidation.isInvalid && identityGuard()
        }
    }

    private func requireCurrentSession(_ pin: FeedPoolSessionPin) -> Bool {
        guard sessionMatches(pin) else {
            if activeSessionPin == pin {
                invalidateSession(pin)
            }
            return false
        }
        return true
    }

    private func invalidateSession(_ pin: FeedPoolSessionPin) {
        guard activeSessionPin == pin, !sessionInvalidated else { return }
        sessionInvalidated = true
        sessionInvalidation.invalidate()
        loadGeneration &+= 1
        cancelActivePageRequests()
        historyFallbackTask?.cancel()
        historyFallbackTask = nil
        resetDirectFallbackState()
        clearPoolState()
        searchFillGeneration &+= 1
        searchResultsActive = false
        searchResultEpisodes = []
        cancelAlternatives(clear: true)
        isLoading = false
        isLoadingMore = false
    }

    /// Store invalidation hook: cancel all in-flight work and drop cached pool
    /// state without touching any database rows.
    func cancelPendingWork() {
        loadGeneration &+= 1
        loadAttemptToken &+= 1
        initialLoadInProgress = false
        sessionInvalidated = true
        sessionInvalidation.invalidate()
        activeSessionPin = nil
        cancelActivePageRequests()
        historyFallbackTask?.cancel()
        historyFallbackTask = nil
        resetDirectFallbackState()
        clearPoolState()
        searchFillGeneration &+= 1
        searchResultsActive = false
        searchResultEpisodes = []
        cancelAlternatives(clear: true)
        accessRestricted = false
        previewBlocked = false
        isLoading = false
        isLoadingMore = false
        let waiters = initialLoadWaiters
        initialLoadWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func cancelActivePageRequests() {
        let tasks = activePageRequests.values
        activePageRequests.removeAll()
        for task in tasks { task.cancel() }
        let previewTasks = activePreviewRequests.values
        activePreviewRequests.removeAll()
        for task in previewTasks { task.cancel() }
        let directTasks = activeDirectRequests.values
        activeDirectRequests.removeAll()
        for task in directTasks { task.cancel() }
    }

    private func waitForInitialLoad() async {
        while initialLoadInProgress {
            let token = loadAttemptToken
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if initialLoadInProgress, loadAttemptToken == token {
                    initialLoadWaiters.append(continuation)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    private func waitForDirectFallback() async {
        while directFallbackInFlight {
            let token = directFallbackToken
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if directFallbackInFlight, directFallbackToken == token {
                    directFallbackWaiters.append(continuation)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    private func resetDirectFallbackState() {
        directFallbackTask?.cancel()
        directFallbackTask = nil
        directFallbackToken &+= 1
        directFallbackInFlight = false
        directFallbackFailed = false
        fallbackTrustedPreview = nil
        let waiters = directFallbackWaiters
        directFallbackWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func resumeInitialLoadWaiters() {
        let waiters = initialLoadWaiters
        initialLoadWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func finishInitialLoad(_ token: UInt64) {
        guard loadAttemptToken == token else { return }
        initialLoadInProgress = false
        resumeInitialLoadWaiters()
    }

    /// onInit → load(): exists-check, then the shared feed pool first page
    /// for a signed-in non-local address (preview → newest page) with direct
    /// RSS fallback, or the direct RSS fetch otherwise.
    func prepare() async {
        if didPrepare {
            await waitForInitialLoad()
            return
        }
        didPrepare = true
        loadAttemptToken &+= 1
        let token = loadAttemptToken
        initialLoadInProgress = true
        accessRestricted = false
        previewBlocked = false
        sessionInvalidated = false
        sessionInvalidation.reset()
        let pin = captureSessionPin()
        activeSessionPin = pin
        defer { finishInitialLoad(token) }

        do {
            let exists = try await subscriptions.get(byRSSFeedURL: rssFeedURL) != nil
            guard loadAttemptToken == token, !Task.isCancelled else { return }
            guard requireCurrentSession(pin) else { return }
            subscribed = exists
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
            guard loadAttemptToken == token, !Task.isCancelled else { return }
            guard requireCurrentSession(pin) else { return }
            episodes = local
        }
        guard loadAttemptToken == token, !Task.isCancelled else { return }
        guard requireCurrentSession(pin) else { return }
        await loadInitial(generation: loadGeneration, pin: pin)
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

    /// The Retry under "Couldn’t load this show.": the same flow again.
    func retryFetch() async {
        fetchFailed = false
        accessRestricted = false
        previewBlocked = false
        isLoading = true
        loadGeneration &+= 1
        cancelActivePageRequests()
        historyFallbackTask?.cancel()
        historyFallbackTask = nil
        resetDirectFallbackState()
        clearPoolState()
        searchFillGeneration &+= 1
        searchResultsActive = false
        searchResultEpisodes = []
        sessionInvalidated = false
        sessionInvalidation.reset()
        cancelAlternatives(clear: true)
        loadAttemptToken &+= 1
        let token = loadAttemptToken
        initialLoadInProgress = true
        resumeInitialLoadWaiters()
        let pin = captureSessionPin()
        activeSessionPin = pin
        defer { finishInitialLoad(token) }
        await loadInitial(generation: loadGeneration, pin: pin)
    }

    private func clearPoolState() {
        poolActive = false
        poolChannel = nil
        poolFeedId = nil
        poolIdentityMode = nil
        poolSyncCursor = nil
        poolHistoryComplete = true
        poolNewestEpisode = nil
        poolSubscription = nil
        newestEpisodes = []
        newestNextCursor = nil
        oldestEpisodes = []
        oldestNextCursor = nil
        oldestLoaded = false
        seenNewestCursors = []
        seenOldestCursors = []
        allEpisodesComplete = false
        completeNewestEpisodes = []
        pageFetchInFlight = false
        oldestFetchInFlight = false
        isLoadingMore = false
        historyFallbackStarted = false
        directFallbackFailed = false
        fallbackTrustedPreview = nil
    }

    private func loadInitial(generation: UInt64, pin: FeedPoolSessionPin) async {
        guard loadGeneration == generation, !Task.isCancelled else { return }
        guard requireCurrentSession(pin) else { return }
        if FeedSyncURLBoundary.requiresDirectFetch(rssFeedURL) {
            // Local/private boundary addresses keep the local RSS reader.
            clearPoolState()
            await fetchFeed(generation: generation, pin: pin)
            return
        }
        guard let api else {
            clearPoolState()
            await failWithoutDirectFetch(generation: generation, pin: pin)
            return
        }
        do {
            let response = try await fetchPreview(
                api: api,
                expectedUID: pin.uid,
                expectedGeneration: pin.generation
            )
            guard !Task.isCancelled, loadGeneration == generation else { return }
            guard requireCurrentSession(pin) else { return }
            guard let feeds = response.feeds,
                  feeds.count == 1,
                  let answer = feeds.first,
                  answer.url == rssFeedURL
            else {
                previewBlocked = false
                await failWithoutDirectFetch(generation: generation, pin: pin)
                return
            }
            previewBlocked = answer.status == .blocked
            guard answer.status == .ok,
                  let feedId = answer.feedId,
                  let channel = answer.channel,
                  let syncCursor = answer.syncCursor,
                  let historyComplete = answer.historyComplete
            else {
                await failWithoutDirectFetch(generation: generation, pin: pin)
                return
            }
            applyPreviewOk(
                answer,
                channel: channel,
                feedId: feedId,
                syncCursor: syncCursor,
                historyComplete: historyComplete
            )
            await loadNewestFirstPage(generation: generation, pin: pin)
        } catch {
            guard loadGeneration == generation, !Task.isCancelled else { return }
            guard requireCurrentSession(pin) else { return }
            previewBlocked = false
            await failWithoutDirectFetch(generation: generation, pin: pin)
        }
    }

    private func applyPreviewOk(
        _ answer: FeedPoolPreviewAnswer,
        channel poolChannel: FeedSyncChannel,
        feedId: String,
        syncCursor: String,
        historyComplete: Bool
    ) {
        let mappedSubscription = FeedEpisodeMapping.poolSubscription(
            channel: poolChannel,
            rssFeedUrl: rssFeedURL,
            newestEpisode: answer.newestEpisode,
            nowEpochMilliseconds: nowEpochMilliseconds()
        )
        let mappedNewest = answer.newestEpisode.map {
            FeedEpisodeMapping.poolEpisode($0, channel: poolChannel, rssFeedUrl: rssFeedURL)
        }
        poolActive = true
        self.poolChannel = poolChannel
        poolFeedId = feedId
        poolIdentityMode = answer.identityMode
        poolSyncCursor = syncCursor
        poolHistoryComplete = historyComplete
        poolNewestEpisode = mappedNewest
        poolSubscription = mappedSubscription
        directFallbackFailed = false
        fallbackTrustedPreview = nil
        newestEpisodes = []
        newestNextCursor = nil
        oldestEpisodes = []
        oldestNextCursor = nil
        oldestLoaded = false
        seenNewestCursors = []
        seenOldestCursors = []
        allEpisodesComplete = false
        completeNewestEpisodes = []
        self.channel = ChannelMetadataMerge.merged(
            seed: self.channel,
            fetched: mappedSubscription
        )
        self.channel.lastUpdated = mappedSubscription.lastUpdated
    }

    private func mapPoolEpisodes(
        _ wireEpisodes: [FeedPoolEpisode],
        channel: FeedSyncChannel
    ) -> [FeedEpisodeRow] {
        wireEpisodes.map {
            FeedEpisodeMapping.poolEpisode($0, channel: channel, rssFeedUrl: rssFeedURL)
        }
    }

    private func fetchPreview(
        api: APIClient,
        expectedUID: String?,
        expectedGeneration: UInt64
    ) async throws -> FeedPoolPreviewResponse {
        let id = UUID()
        let url = rssFeedURL
        let task = Task {
            try await api.previewFeedsOptionalAuthV2(
                expectedUID: expectedUID,
                expectedGeneration: expectedGeneration,
                urls: [url]
            )
        }
        activePreviewRequests[id] = task
        defer { activePreviewRequests.removeValue(forKey: id) }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func fetchEpisodes(
        api: APIClient,
        feedId: String,
        order: FeedPoolEpisodesOrder,
        cursor: String?
    ) async throws -> FeedPoolEpisodesResponse {
        let id = UUID()
        let task = Task { try await api.feedEpisodesV2(feedId: feedId, order: order, cursor: cursor) }
        activePageRequests[id] = task
        defer { activePageRequests.removeValue(forKey: id) }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func markEpisodesComplete(_ newestOrder: [FeedEpisodeRow]) {
        completeNewestEpisodes = newestOrder
        allEpisodesComplete = true
        newestNextCursor = nil
        oldestNextCursor = nil
        episodes = newestOrder
        if searchResultsActive {
            searchResultEpisodes = newestOrder
        }
    }

    private func loadNewestFirstPage(
        generation: UInt64,
        pin: FeedPoolSessionPin
    ) async {
        guard poolActive,
              let api,
              let feedId = poolFeedId,
              let channel = poolChannel,
              loadGeneration == generation,
              requireCurrentSession(pin)
        else {
            if loadGeneration == generation, requireCurrentSession(pin) {
                await fallbackDirect(generation: generation, pin: pin)
            }
            return
        }
        pageFetchInFlight = true
        defer {
            if loadGeneration == generation, poolActive {
                pageFetchInFlight = false
            }
        }
        do {
            let response = try await fetchEpisodes(
                api: api, feedId: feedId, order: .newest, cursor: nil
            )
            guard !Task.isCancelled, loadGeneration == generation, poolActive else { return }
            guard requireCurrentSession(pin) else { return }
            guard let wireEpisodes = response.episodes,
                  let pageHistoryComplete = response.historyComplete
            else {
                await fallbackDirect(generation: generation, pin: pin)
                return
            }
            let mapped = mapPoolEpisodes(wireEpisodes, channel: channel)
            newestEpisodes = mapped
            newestNextCursor = response.nextCursor
            oldestEpisodes = []
            oldestNextCursor = nil
            oldestLoaded = false
            poolHistoryComplete = poolHistoryComplete && pageHistoryComplete
            fetchFailed = false
            isLoading = false
            let completeNow = response.nextCursor == nil && poolHistoryComplete
            if completeNow {
                markEpisodesComplete(mapped)
            } else {
                if !isReversed || !oldestLoaded {
                    episodes = mapped
                }
                if searchResultsActive {
                    searchResultEpisodes = mapped
                }
            }
            if !poolHistoryComplete {
                startHistoryDirectFallback(generation: generation, pin: pin)
            }
            if isReversed, !allEpisodesComplete, !searchResultsActive {
                await loadOldestFirstPageIfNeeded(generation: generation, pin: pin)
            }
        } catch {
            guard !Task.isCancelled, loadGeneration == generation, poolActive else { return }
            guard requireCurrentSession(pin) else { return }
            await fallbackDirect(generation: generation, pin: pin)
        }
    }

    private func fallbackDirect(
        generation: UInt64,
        pin: FeedPoolSessionPin
    ) async {
        guard loadGeneration == generation, !Task.isCancelled else { return }
        guard requireCurrentSession(pin) else { return }
        if FeedSyncURLBoundary.requiresDirectFetch(rssFeedURL) {
            // Only explicit local/private boundary addresses retain the local
            // direct reader.
            resetDirectFallbackState()
            clearPoolState()
            _ = await fetchFeed(generation: generation, pin: pin)
            return
        }
        await failWithoutDirectFetch(generation: generation, pin: pin)
    }

    /// Backend failure for a public source: keep local/pool rows visible,
    /// cancel stale page work, and expose the retryable failed state.
    private func failWithoutDirectFetch(
        generation: UInt64,
        pin: FeedPoolSessionPin
    ) async {
        guard loadGeneration == generation, !Task.isCancelled else { return }
        guard requireCurrentSession(pin) else { return }
        loadGeneration &+= 1
        cancelActivePageRequests()
        historyFallbackTask?.cancel()
        historyFallbackTask = nil
        historyFallbackStarted = false
        resetDirectFallbackState()
        pageFetchInFlight = false
        oldestFetchInFlight = false
        isLoading = false
        isLoadingMore = false
        fetchFailed = true
        accessRestricted = previewBlocked
        previewBlocked = false
        if episodes.isEmpty {
            startAlternativesIfNeeded()
        }
    }

    private func fetchDirectOutcome() async -> RSSFetchOutcome {
        let id = UUID()
        let url = rssFeedURL
        let fetcher = self.fetcher
        let task = Task {
            await fetcher.fetchPodcastOutcome(url: url, onlyFirstEpisode: false)
        }
        activeDirectRequests[id] = task
        defer { activeDirectRequests.removeValue(forKey: id) }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    @discardableResult
    private func fetchFeed(generation: UInt64, pin: FeedPoolSessionPin) async -> Bool {
        guard loadGeneration == generation, !Task.isCancelled else { return false }
        guard requireCurrentSession(pin) else { return false }
        let outcome = await fetchDirectOutcome()
        guard !Task.isCancelled, loadGeneration == generation else { return false }
        guard requireCurrentSession(pin) else { return false }
        let wasPreviewBlocked = previewBlocked
        previewBlocked = false
        if case .success(let podcast) = outcome {
            episodes = podcast.feedEpisodes
            channel = ChannelMetadataMerge.merged(
                seed: channel,
                fetched: podcast.subscription
            )
            if searchResultsActive {
                searchResultEpisodes = podcast.feedEpisodes
            }
            fetchFailed = false
            accessRestricted = false
            cancelAlternatives(clear: true)
        } else {
            fetchFailed = true
            if case .accessRestricted = outcome {
                accessRestricted = true
            } else {
                accessRestricted = wasPreviewBlocked
            }
        }
        isLoading = false
        isLoadingMore = false
        if fetchFailed { startAlternativesIfNeeded() }
        return if case .success = outcome { true } else { false }
    }

    /// After an empty failed show, asks for healthy alternatives without
    /// blocking or changing the page's own Retry. Normal opens never call it.
    private func startAlternativesIfNeeded() {
        guard episodes.isEmpty, fetchFailed, let api,
              !FeedSyncURLBoundary.requiresDirectFetch(rssFeedURL)
        else { return }
        let feedURL = rssFeedURL
        let title = channel.title ?? ""
        let author = channel.author ?? ""
        let country = countryProvider()
        guard let pin = activeSessionPin else { return }
        alternativesGeneration &+= 1
        let generation = alternativesGeneration
        alternativesTask?.cancel()
        alternatives = []
        alternativesTask = Task { [weak self] in
            var rows: [SubscriptionRow] = []
            do {
                let response = try await api.discoveryAlternativesV2(
                    feedURL: feedURL, title: title, author: author, country: country
                )
                if response.status.isData, let channels = response.channels {
                    var seen = Set<String>()
                    rows = channels.compactMap { channel in
                        guard channel.health == .healthy else { return nil }
                        let row = channel.subscriptionRow
                        guard let url = row.rssFeedUrl, !url.isEmpty,
                              seen.insert(url).inserted else { return nil }
                        return row
                    }
                }
            } catch {
                rows = []
            }
            guard !Task.isCancelled, let self else { return }
            guard self.alternativesGeneration == generation,
                  self.fetchFailed, self.episodes.isEmpty,
                  self.sessionMatches(pin) else {
                if self.alternativesGeneration == generation {
                    self.alternativesTask = nil
                }
                return
            }
            self.alternatives = rows
            self.alternativesTask = nil
        }
    }

    /// Cancels an in-flight alternatives request (retry, leaving the page,
    /// session invalidation). Already loaded alternatives stay unless
    /// `clear` is requested.
    func cancelAlternatives(clear: Bool) {
        alternativesGeneration &+= 1
        alternativesTask?.cancel()
        alternativesTask = nil
        if clear { alternatives = [] }
    }

    private func startHistoryDirectFallback(
        generation: UInt64,
        pin: FeedPoolSessionPin
    ) {
        guard !historyFallbackStarted, poolActive else { return }
        guard loadGeneration == generation, requireCurrentSession(pin) else { return }
        historyFallbackStarted = true
        guard FeedSyncURLBoundary.requiresDirectFetch(rssFeedURL) else {
            // Public sources keep the pool pages they have; never fill an
            // incomplete history by silently fetching the RSS feed direct.
            return
        }
        historyFallbackTask?.cancel()
        historyFallbackTask = Task { [weak self] in
            guard let self else { return }
            guard !Task.isCancelled, self.loadGeneration == generation,
                  self.requireCurrentSession(pin) else { return }
            let podcasts = await self.fetcher.fetchPodcasts(
                urls: [self.rssFeedURL],
                onlyFirstEpisode: false
            )
            guard !Task.isCancelled, self.loadGeneration == generation,
                  self.requireCurrentSession(pin) else { return }
            guard let podcast = podcasts.first else { return }
            self.applyDirectHistoryFallback(podcast, generation: generation, pin: pin)
        }
    }

    private func applyDirectHistoryFallback(
        _ podcast: PodcastImportData,
        generation: UInt64,
        pin: FeedPoolSessionPin
    ) {
        guard !Task.isCancelled, loadGeneration == generation else { return }
        guard requireCurrentSession(pin) else { return }
        // Direct replacement invalidates every in-flight pool page.
        loadGeneration &+= 1
        cancelActivePageRequests()
        historyFallbackStarted = false
        historyFallbackTask = nil
        clearPoolState()
        directFallbackFailed = false
        fallbackTrustedPreview = nil
        episodes = podcast.feedEpisodes
        channel = ChannelMetadataMerge.merged(
            seed: channel,
            fetched: podcast.subscription
        )
        if searchResultsActive {
            searchResultEpisodes = podcast.feedEpisodes
        }
        fetchFailed = false
        accessRestricted = false
        previewBlocked = false
        cancelAlternatives(clear: true)
        isLoading = false
        isLoadingMore = false
    }

    private func orderDidChange() {
        guard poolActive else { return }
        if let pin = activeSessionPin, !requireCurrentSession(pin) { return }
        if allEpisodesComplete {
            episodes = completeNewestEpisodes
            if searchResultsActive { searchResultEpisodes = completeNewestEpisodes }
        } else if isReversed {
            if oldestLoaded {
                episodes = Array(oldestEpisodes.reversed())
            } else {
                episodes = newestEpisodes
                guard let pin = activeSessionPin else { return }
                let generation = loadGeneration
                Task { [weak self] in
                    await self?.loadOldestFirstPageIfNeeded(generation: generation, pin: pin)
                }
            }
            if searchResultsActive { searchResultEpisodes = newestEpisodes }
        } else {
            episodes = newestEpisodes
            if searchResultsActive { searchResultEpisodes = newestEpisodes }
        }
    }

    private func loadOldestFirstPageIfNeeded(
        generation: UInt64,
        pin: FeedPoolSessionPin
    ) async {
        guard poolActive,
              !allEpisodesComplete,
              !oldestLoaded,
              !oldestFetchInFlight,
              loadGeneration == generation,
              let api,
              let feedId = poolFeedId,
              let channel = poolChannel,
              requireCurrentSession(pin)
        else { return }
        oldestFetchInFlight = true
        defer {
            if loadGeneration == generation, poolActive {
                oldestFetchInFlight = false
            }
        }
        do {
            let response = try await fetchEpisodes(
                api: api, feedId: feedId, order: .oldest, cursor: nil
            )
            guard !Task.isCancelled, loadGeneration == generation, poolActive else { return }
            guard requireCurrentSession(pin) else { return }
            guard !allEpisodesComplete, !searchResultsActive else { return }
            guard let wireEpisodes = response.episodes,
                  let pageHistoryComplete = response.historyComplete
            else {
                await fallbackDirect(generation: generation, pin: pin)
                return
            }
            let mapped = mapPoolEpisodes(wireEpisodes, channel: channel)
            oldestEpisodes = mapped
            oldestNextCursor = response.nextCursor
            oldestLoaded = true
            poolHistoryComplete = poolHistoryComplete && pageHistoryComplete
            let completeNow = response.nextCursor == nil && poolHistoryComplete
            if completeNow {
                markEpisodesComplete(Array(oldestEpisodes.reversed()))
            } else if isReversed {
                episodes = Array(oldestEpisodes.reversed())
            }
            if !poolHistoryComplete {
                startHistoryDirectFallback(generation: generation, pin: pin)
            }
        } catch {
            guard !Task.isCancelled, loadGeneration == generation, poolActive else { return }
            guard requireCurrentSession(pin) else { return }
            guard !allEpisodesComplete, !searchResultsActive else { return }
            await fallbackDirect(generation: generation, pin: pin)
        }
    }

    /// Loads the next episode page for the currently selected order. Called
    /// when scrolling near the bottom; no-op when no cursor remains or the
    /// complete list is already local.
    func loadMoreIfNeeded() async {
        guard !isLoading, !isLoadingMore, !fetchFailed, poolActive else { return }
        guard let pin = activeSessionPin, requireCurrentSession(pin) else { return }
        guard !allEpisodesComplete else { return }
        let generation = loadGeneration
        if isReversed {
            if searchResultsActive { return }
            if oldestLoaded {
                if let cursor = oldestNextCursor {
                    await loadOldestNextPage(
                        cursor, generation: generation, pin: pin
                    )
                }
            } else if !oldestFetchInFlight {
                await loadOldestFirstPageIfNeeded(generation: generation, pin: pin)
            }
        } else if let cursor = newestNextCursor {
            await loadNewestNextPage(cursor, generation: generation, pin: pin)
        }
    }

    private func loadNewestNextPage(
        _ cursor: String,
        generation: UInt64,
        pin: FeedPoolSessionPin
    ) async {
        guard !pageFetchInFlight,
              poolActive,
              !allEpisodesComplete,
              loadGeneration == generation,
              let api,
              let feedId = poolFeedId,
              let channel = poolChannel,
              requireCurrentSession(pin)
        else { return }
        guard !seenNewestCursors.contains(cursor) else {
            await fallbackDirect(generation: generation, pin: pin)
            return
        }
        pageFetchInFlight = true
        isLoadingMore = true
        defer {
            if loadGeneration == generation, poolActive {
                pageFetchInFlight = false
                isLoadingMore = false
            }
        }
        do {
            let response = try await fetchEpisodes(
                api: api, feedId: feedId, order: .newest, cursor: cursor
            )
            guard !Task.isCancelled, loadGeneration == generation, poolActive else { return }
            guard requireCurrentSession(pin) else { return }
            guard !allEpisodesComplete else { return }
            guard let wireEpisodes = response.episodes,
                  let pageHistoryComplete = response.historyComplete
            else {
                await fallbackDirect(generation: generation, pin: pin)
                return
            }
            seenNewestCursors.insert(cursor)
            newestEpisodes.append(contentsOf: mapPoolEpisodes(wireEpisodes, channel: channel))
            newestNextCursor = response.nextCursor
            poolHistoryComplete = poolHistoryComplete && pageHistoryComplete
            let completeNow = response.nextCursor == nil && poolHistoryComplete
            if completeNow {
                markEpisodesComplete(newestEpisodes)
            } else {
                if !isReversed {
                    episodes = newestEpisodes
                } else if !oldestLoaded, !searchResultsActive {
                    episodes = newestEpisodes
                }
                if searchResultsActive {
                    searchResultEpisodes = newestEpisodes
                }
            }
            if !poolHistoryComplete {
                startHistoryDirectFallback(generation: generation, pin: pin)
            }
        } catch {
            guard !Task.isCancelled, loadGeneration == generation, poolActive else { return }
            guard requireCurrentSession(pin) else { return }
            guard !allEpisodesComplete else { return }
            await fallbackDirect(generation: generation, pin: pin)
        }
    }

    private func loadOldestNextPage(
        _ cursor: String,
        generation: UInt64,
        pin: FeedPoolSessionPin
    ) async {
        guard !oldestFetchInFlight,
              poolActive,
              !allEpisodesComplete,
              loadGeneration == generation,
              let api,
              let feedId = poolFeedId,
              let channel = poolChannel,
              requireCurrentSession(pin)
        else { return }
        guard !seenOldestCursors.contains(cursor) else {
            await fallbackDirect(generation: generation, pin: pin)
            return
        }
        oldestFetchInFlight = true
        isLoadingMore = true
        defer {
            if loadGeneration == generation, poolActive {
                oldestFetchInFlight = false
                isLoadingMore = false
            }
        }
        do {
            let response = try await fetchEpisodes(
                api: api, feedId: feedId, order: .oldest, cursor: cursor
            )
            guard !Task.isCancelled, loadGeneration == generation, poolActive else { return }
            guard requireCurrentSession(pin) else { return }
            guard !allEpisodesComplete, !searchResultsActive else { return }
            guard let wireEpisodes = response.episodes,
                  let pageHistoryComplete = response.historyComplete
            else {
                await fallbackDirect(generation: generation, pin: pin)
                return
            }
            seenOldestCursors.insert(cursor)
            oldestEpisodes.append(contentsOf: mapPoolEpisodes(wireEpisodes, channel: channel))
            oldestNextCursor = response.nextCursor
            oldestLoaded = true
            poolHistoryComplete = poolHistoryComplete && pageHistoryComplete
            let completeNow = response.nextCursor == nil && poolHistoryComplete
            if completeNow {
                markEpisodesComplete(Array(oldestEpisodes.reversed()))
            } else if isReversed {
                episodes = Array(oldestEpisodes.reversed())
            }
            if !poolHistoryComplete {
                startHistoryDirectFallback(generation: generation, pin: pin)
            }
        } catch {
            guard !Task.isCancelled, loadGeneration == generation, poolActive else { return }
            guard requireCurrentSession(pin) else { return }
            guard !allEpisodesComplete, !searchResultsActive else { return }
            await fallbackDirect(generation: generation, pin: pin)
        }
    }

    /// In-channel search asks once for every remaining newest page, in order,
    /// refreshing search results after each page. Once either direction has a
    /// complete list, switching order and filtering stay local.
    func loadAllNewestForSearch(deepLinkGeneration: UInt64? = nil) async {
        func stillCurrent() -> Bool {
            guard let deepLinkGeneration else { return true }
            return deepLinkLookupGeneration == deepLinkGeneration && !Task.isCancelled
        }
        let requestGeneration = searchFillGeneration
        if !didPrepare {
            await prepare()
        } else {
            while (isLoading || pageFetchInFlight) && !Task.isCancelled && stillCurrent() {
                try? await Task.sleep(for: .milliseconds(10))
            }
        }
        guard !Task.isCancelled, stillCurrent(),
              searchFillGeneration == requestGeneration else { return }
        guard poolActive, let pin = activeSessionPin,
              requireCurrentSession(pin) else { return }
        searchFillGeneration &+= 1
        let fillGeneration = searchFillGeneration
        searchResultsActive = true
        if allEpisodesComplete {
            searchResultEpisodes = completeNewestEpisodes
            return
        }
        searchResultEpisodes = newestEpisodes
        var seenCursors: Set<String> = []
        while poolActive, !Task.isCancelled, stillCurrent(), !allEpisodesComplete,
              searchFillGeneration == fillGeneration {
            guard let cursor = newestNextCursor else { break }
            if !seenCursors.insert(cursor).inserted {
                // A repeated cursor is a cycle: stop paging and use the
                // direct RSS reader for the full list.
                let generation = loadGeneration
                await fallbackDirect(generation: generation, pin: pin)
                return
            }
            while pageFetchInFlight && !Task.isCancelled && stillCurrent() {
                try? await Task.sleep(for: .milliseconds(10))
            }
            guard poolActive, !allEpisodesComplete, !Task.isCancelled, stillCurrent(),
                  searchFillGeneration == fillGeneration,
                  requireCurrentSession(pin) else { return }
            let generation = loadGeneration
            await loadNewestNextPage(cursor, generation: generation, pin: pin)
            if !poolActive { return }
            if loadGeneration != generation { return }
            if searchFillGeneration != fillGeneration || !stillCurrent() { return }
        }
        if poolActive, !Task.isCancelled, stillCurrent(), searchFillGeneration == fillGeneration,
           newestNextCursor == nil {
            if poolHistoryComplete {
                if !allEpisodesComplete {
                    markEpisodesComplete(newestEpisodes)
                }
            } else {
                let generation = loadGeneration
                startHistoryDirectFallback(generation: generation, pin: pin)
                searchResultEpisodes = newestEpisodes
            }
            if searchResultsActive {
                searchResultEpisodes = allEpisodesComplete
                    ? completeNewestEpisodes
                    : newestEpisodes
            }
        }
    }

    /// Finds an episode for a shared Player link after loading as much of the
    /// feed as needed. A newer resolution/cancellation supersedes older
    /// lookup/paging work and releases search-only state. Returns nil when the
    /// address failed, the episode is not present, or the intent was
    /// superseded; the shared model's load runs in its own task so cancelling
    /// the link task cannot poison the session entry's prepared state.
    func resolveEpisodeForDeepLink(enclosureURL targetEnclosureURL: String) async -> FeedEpisodeRow? {
        deepLinkLookupGeneration &+= 1
        let generation = deepLinkLookupGeneration
        activeDeepLinkLookupTask?.cancel()
        activeDeepLinkLookupTask = nil
        if searchResultsActive { endSearch() }
        let loadTask: Task<FeedEpisodeRow?, Never> = Task { [weak self] in
            guard let self else { return nil }
            return await self.loadAndFindEpisodeForDeepLink(
                enclosureURL: targetEnclosureURL,
                generation: generation
            )
        }
        activeDeepLinkLookupTask = loadTask
        let found = await withTaskCancellationHandler {
            await loadTask.value
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.supersedeDeepLinkLookup(generation)
            }
        }
        if deepLinkLookupGeneration == generation {
            activeDeepLinkLookupTask = nil
        }
        guard !Task.isCancelled, deepLinkLookupGeneration == generation else { return nil }
        return found
    }

    /// Cancels any in-flight shared deep-link lookup/paging. Called when a
    /// share controller is dismissed or superseded by a newer share link.
    func cancelDeepLinkLookup() {
        supersedeDeepLinkLookup(deepLinkLookupGeneration)
    }

    private func supersedeDeepLinkLookup(_ generation: UInt64) {
        guard deepLinkLookupGeneration == generation else { return }
        deepLinkLookupGeneration &+= 1
        activeDeepLinkLookupTask?.cancel()
        activeDeepLinkLookupTask = nil
        if searchResultsActive { endSearch() }
    }

    private func isCurrentDeepLinkLookup(_ generation: UInt64) -> Bool {
        deepLinkLookupGeneration == generation && !Task.isCancelled
    }

    private func loadAndFindEpisodeForDeepLink(
        enclosureURL targetEnclosureURL: String,
        generation: UInt64
    ) async -> FeedEpisodeRow? {
        if !didPrepare {
            // Keep the shared initial load alive even if this link lookup is
            // superseded/cancelled; only the lookup itself is cancelled.
            let prepareTask = Task { [weak self] in
                await self?.prepare()
            }
            await prepareTask.value
        } else {
            await waitForInitialLoad()
        }
        guard isCurrentDeepLinkLookup(generation) else { return nil }
        await waitForDirectFallback()
        guard isCurrentDeepLinkLookup(generation), !sessionInvalidated else { return nil }
        func find() -> FeedEpisodeRow? {
            episodes.first { $0.enclosureUrl == targetEnclosureURL }
                ?? searchResultEpisodes.first { $0.enclosureUrl == targetEnclosureURL }
                ?? completeNewestEpisodes.first { $0.enclosureUrl == targetEnclosureURL }
        }
        if let found = find() { return found }
        guard poolActive else { return nil }
        await loadAllNewestForSearch(deepLinkGeneration: generation)
        guard isCurrentDeepLinkLookup(generation) else { return nil }
        defer {
            if searchResultsActive, deepLinkLookupGeneration == generation {
                endSearch()
            }
        }
        if let found = find() { return found }
        if !allEpisodesComplete, !poolHistoryComplete, let historyTask = historyFallbackTask {
            await historyTask.value
            guard isCurrentDeepLinkLookup(generation) else { return nil }
            if let found = find() { return found }
        }
        return nil
    }

    /// Releases the search screen's exclusive display/paging state when the
    /// search sheet closes or exits. Any search-only fill task stops updating
    /// search results, and Oldest/Newest page loads may resume.
    func endSearch() {
        searchFillGeneration &+= 1
        searchResultsActive = false
        searchResultEpisodes = []
    }

    /// subscribe() (states/channel.dart:55-63): newest episode enters the
    /// inbox, lastUpdated tracks it, then the subscription row is written.
    /// Shared-pool follows add the sync state in the same transaction.
    ///
    /// Returns whether the newest episode was newly put into the inbox (false
    /// when there is none, it was already there, or the write failed).
    @discardableResult
    func subscribe() async -> Bool {
        if let inFlight = subscribeInFlight {
            _ = await inFlight.value
        }
        let token = UUID()
        let task = Task { [weak self] in
            await self?.performSubscribe() ?? false
        }
        subscribeInFlight = task
        subscribeToken = token
        let result = await task.value
        if subscribeToken == token {
            subscribeInFlight = nil
            subscribeToken = nil
        }
        return result
    }

    private func performSubscribe() async -> Bool {
        if !didPrepare {
            await prepare()
        } else {
            await waitForInitialLoad()
        }
        await waitForDirectFallback()
        guard !Task.isCancelled, !sessionInvalidated else { return false }
        let pin: FeedPoolSessionPin
        if let existing = activeSessionPin {
            pin = existing
        } else {
            sessionInvalidation.reset()
            sessionInvalidated = false
            let captured = captureSessionPin()
            activeSessionPin = captured
            pin = captured
        }
        guard requireCurrentSession(pin) else { return false }

        let trustedPreview: TrustedPoolPreview?
        if directFallbackFailed {
            guard let trusted = fallbackTrustedPreview else {
                // The direct fallback failed and no trustworthy preview
                // newest/cursor remains: never commit a partial page as newest.
                return false
            }
            trustedPreview = trusted
        } else if poolActive,
                  let feedId = poolFeedId, let cursor = poolSyncCursor {
            trustedPreview = TrustedPoolPreview(
                feedId: feedId,
                syncCursor: cursor,
                newestEpisode: poolNewestEpisode
            )
        } else {
            trustedPreview = nil
        }
        let newest: FeedEpisodeRow?
        var subscription = channel
        let syncState: FeedSyncStateRow?
        if let trusted = trustedPreview {
            newest = trusted.newestEpisode
            if let newest {
                subscription.lastUpdated = newest.pubDate
            }
            syncState = FeedSyncStateRow(
                rssFeedUrl: rssFeedURL,
                feedId: trusted.feedId,
                syncCursor: trusted.syncCursor,
                syncedAt: nowEpochMilliseconds()
            )
        } else {
            newest = episodes.first
            if let newest {
                subscription.lastUpdated = newest.pubDate
            }
            syncState = nil
        }
        let guardSession = makeSessionGuard(pin)
        guard guardSession() else {
            subscribed = false
            return false
        }
        subscribed = true
        do {
            let inserted = try await feeds.applyFollow(
                subscription: subscription,
                newestEpisode: newest,
                syncState: syncState,
                authGuard: guardSession
            )
            guard guardSession(), !sessionInvalidated else {
                subscribed = false
                return false
            }
            channel.lastUpdated = subscription.lastUpdated
            NotificationCenter.default.post(
                name: ShowsShelfLayout.subscriptionsDidChange, object: nil
            )
            return inserted
        } catch {
            subscribed = false
            return false
        }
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
        resetDirectFallbackState()
        clearPoolState()
        searchFillGeneration &+= 1
        searchResultsActive = false
        searchResultEpisodes = []
        sessionInvalidation.reset()
        sessionInvalidated = false
        activeSessionPin = captureSessionPin()
        didPrepare = true
        self.episodes = episodes
        isLoading = false
        isLoadingMore = false
        fetchFailed = false
        accessRestricted = false
        previewBlocked = false
        cancelAlternatives(clear: true)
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

    private struct SessionKey: Equatable {
        let contextID: ObjectIdentifier
        let uid: String
        let generation: UInt64
    }

    private var cache: [String: ChannelViewModel] = [:]
    private var activeSession: SessionKey?
    private let injectedFactory: (@MainActor (String, SubscriptionRow?) -> ChannelViewModel)?

    init(factory: (@MainActor (String, SubscriptionRow?) -> ChannelViewModel)? = nil) {
        self.injectedFactory = factory
    }

    private func sessionKey(for context: UIContext) -> SessionKey {
        SessionKey(
            contextID: ObjectIdentifier(context),
            uid: context.auth.currentUID ?? "",
            generation: context.auth.authGeneration
        )
    }

    private func invalidateCachedSession() {
        for model in cache.values {
            model.cancelPendingWork()
        }
        cache.removeAll()
    }

    /// Production entry: returns the cached model (isNew = false, NO
    /// prepare — no refetch on same-session reopen) or constructs the live
    /// one through the injected context (isNew = true — the caller drives
    /// `prepare()`). The cache is scoped to the exact context, account UID
    /// and auth generation; any change cancels old models and clears stale
    /// entries before constructing a fresh one.
    func entry(
        context: UIContext,
        rssFeedURL: String,
        seed: SubscriptionRow? = nil
    ) -> (model: ChannelViewModel, isNew: Bool) {
        let key = sessionKey(for: context)
        if activeSession != key {
            invalidateCachedSession()
            activeSession = key
        }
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
                fetcher: RSSFetcher(client: context.api.client, userAgent: AppConfiguration.rssUserAgent),
                subscriptions: context.database.subscriptionRepository(),
                feeds: context.database.feedRepository(),
                api: context.api,
                auth: context.auth,
                contextID: ObjectIdentifier(context),
                countryProvider: { [settingsBox = context.settingsBox] in settingsBox.current.countryCode }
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
        cache.removeValue(forKey: rssFeedURL)?.cancelPendingWork()
    }

    func removeAll() {
        invalidateCachedSession()
        activeSession = nil
    }
}
