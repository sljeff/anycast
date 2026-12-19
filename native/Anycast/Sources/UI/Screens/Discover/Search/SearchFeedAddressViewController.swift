import UIKit
import AnycastKit

/// A pasted feed address in Search. When the submitted text is a web
/// address, Search does not run a text search: it reads that feed and shows
/// one row with the show's title and host. Tapping the row opens the show's
/// page; Follow subscribes right here.
nonisolated enum FeedAddress {

    /// The address to fetch when `text` is a web address (a scheme and a
    /// host, no spaces); nil for anything that should be searched by name.
    /// `feed://`, `itpc://` and `pcast://` are the podcast apps' own
    /// schemes for the same http address.
    static func parse(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let schemeEnd = trimmed.range(of: "://")
        else { return nil }
        let scheme = trimmed[..<schemeEnd.lowerBound].lowercased()
        let rest = String(trimmed[schemeEnd.upperBound...])
        let normalized: String
        switch scheme {
        case "http", "https": normalized = trimmed
        case "feed", "itpc", "pcast": normalized = "http://" + rest
        default: return nil
        }
        guard let host = URLComponents(string: normalized)?.host, !host.isEmpty else { return nil }
        return normalized
    }

    /// The host shown under the title.
    static func host(of address: String) -> String {
        URLComponents(string: address)?.host ?? address
    }

    /// Strict classification of an already-normalized web address. Spoofed
    /// hosts or malformed paths stay in the RSS/other bucket.
    static func kind(of address: String) -> FeedAddressKind {
        guard let components = URLComponents(string: address),
              let host = components.host?.lowercased(),
              components.user == nil, components.password == nil
        else { return .rssOrOther }
        let path = components.percentEncodedPath
        if host == "podcasts.apple.com" || host == "itunes.apple.com" {
            if let id = applePodcastID(path: path, components: components, host: host) {
                return .applePodcasts(id: id)
            }
        }
        if host == "xiaoyuzhoufm.com" || host == "www.xiaoyuzhoufm.com",
           path.range(
               of: #"^/(podcast|episode)/[A-Za-z0-9_-]{1,128}/?$"#,
               options: .regularExpression
           ) != nil {
            return .xiaoyuzhou
        }
        return .rssOrOther
    }

    private static func applePodcastID(
        path: String, components: URLComponents, host: String
    ) -> Int64? {
        if let regex = try? NSRegularExpression(
            pattern: #"^(?:/[a-z]{2})?/podcast/(?:[^/]+/)?id(\d+)/?$"#,
            options: [.caseInsensitive]
        ) {
            let range = NSRange(path.startIndex..<path.endIndex, in: path)
            if let match = regex.firstMatch(in: path, options: [], range: range),
               match.numberOfRanges > 1,
               let idRange = Range(match.range(at: 1), in: path),
               let id = safeAppleID(String(path[idRange])) {
                return id
            }
        }
        if host == "itunes.apple.com",
           path.range(
               of: #"^(?:/[a-z]{2})?/podcast/?$"#,
               options: [.regularExpression, .caseInsensitive]
           ) != nil,
           let raw = components.queryItems?.first(where: { $0.name == "id" })?.value,
           let id = safeAppleID(raw) {
            return id
        }
        return nil
    }

    private static func safeAppleID(_ raw: String) -> Int64? {
        guard !raw.isEmpty,
              raw.utf8.allSatisfy({ $0 >= 48 && $0 <= 57 }),
              let id = Int64(raw),
              id > 0,
              id <= 9_007_199_254_740_991
        else { return nil }
        return id
    }
}

nonisolated enum FeedAddressKind: Equatable, Sendable {
    case applePodcasts(id: Int64)
    case xiaoyuzhou
    case rssOrOther
}

/// What the feed-address page is showing.
nonisolated enum FeedAddressPhase: Equatable {
    case loading
    case loaded(PodcastImportData)
    case notAFeed
    case message(String)
}

/// One immutable load identity: account uid/generation, the preview flag at
/// load start, and a monotonically increasing load token. Follow captures the
/// whole snapshot synchronously at tap time and revalidates it before and
/// inside the database transaction.
nonisolated struct SearchLoadSnapshot: Equatable, Sendable {
    let pin: FeedPoolSessionPin
    let loadToken: UInt64
}

nonisolated final class SearchLoadTokenGate: @unchecked Sendable {
    private let lock = NSLock()
    private var current: UInt64 = 0

    func begin() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        current &+= 1
        return current
    }

    func isCurrent(_ token: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return current == token
    }
}

@MainActor
final class SearchFeedAddressViewController: UIViewController {

    static let notAFeedText = "That address isn\u{2019}t a podcast feed."
    static let xiaoyuzhouUnresolvedText =
        "Couldn\u{2019}t find this show\u{2019}s RSS address. Paste an RSS address instead."

    /// Reads the feed (newest episode only); nil when nothing that parses
    /// as a feed came back.
    typealias Fetch = @Sendable (String) async -> PodcastImportData?
    typealias ResolveLink = @Sendable (String, String) async -> DiscoveryResolveResponse?
    typealias AppleLookup = @Sendable (Int64, String) async -> DiscoveryAppleLookupPodcast?

    private let context: UIContext?
    private let loadGate = SearchLoadTokenGate()
    private let fetch: Fetch?
    private let resolve: ResolveLink?
    private let appleLookup: AppleLookup?
    private let followed: () async -> [String]
    private let subscribe: ((PodcastImportData) async -> Bool)?
    private let countryProvider: @MainActor () -> String
    private let nowEpochMilliseconds: () -> Int64
    private var loadedSnapshot: SearchLoadSnapshot?

    private(set) var phase: FeedAddressPhase = .loading
    private(set) var address = ""
    private(set) var isFollowing = false
    /// The last resolved show the row opened (rss address and full seed).
    private(set) var lastOpenedShow: (rssFeedURL: String, seed: SubscriptionRow)?
    private var loadTask: Task<Void, Never>?
    private var observer: NSObjectProtocol?

    /// Where the content starts, under the header (and the field on iOS 18).
    var topInset: CGFloat = 0 {
        didSet { topConstraint?.constant = topInset + Spacing.gap }
    }
    private var topConstraint: NSLayoutConstraint?

    private let plate = UIControl()
    /// The loading rule: the skeleton row shows only past 300 ms.
    private let skeletonDelay = LoadingDelay()
    private var skeletonView: SkeletonBlocksView?
    private let coverView = UIImageView()
    private let titleLabel = UILabel()
    private let hostLabel = UILabel()
    private let followButton = UIButton(type: .system)
    private let messageLabel = UILabel()

    init(
        context: UIContext?,
        fetch: Fetch? = nil,
        followed: (() async -> [String])? = nil,
        subscribe: ((PodcastImportData) async -> Bool)? = nil,
        resolve: ResolveLink? = nil,
        appleLookup: AppleLookup? = nil,
        countryProvider: (@MainActor () -> String)? = nil,
        nowEpochMilliseconds: (() -> Int64)? = nil
    ) {
        self.context = context
        self.fetch = fetch
        self.resolve = resolve
        self.appleLookup = appleLookup
        self.followed = followed ?? {
            guard let context else { return [] }
            return ((try? await context.database.subscriptionRepository().listAll()) ?? []).compactMap(\.rssFeedUrl)
        }
        self.subscribe = subscribe
        self.countryProvider = countryProvider ?? {
            context?.settingsBox.current.countryCode ?? "US"
        }
        self.nowEpochMilliseconds = nowEpochMilliseconds ?? {
            Int64((Date().timeIntervalSince1970 * 1_000).rounded())
        }
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit {
        MainActor.assumeIsolated {
            if let observer { NotificationCenter.default.removeObserver(observer) }
        }
    }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        build()
        render()
        observer = NotificationCenter.default.addObserver(
            forName: ShowsShelfLayout.subscriptionsDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshFollowing() }
        }
    }

    /// Reads `address` and shows what came of it. Captures the account
    /// identity once at operation start and drops the result if it changes
    /// before it can be displayed.
    func load(address: String) {
        loadTask?.cancel()
        self.address = address
        phase = .loading
        isFollowing = false
        loadedSnapshot = nil
        messageLabel.text = Self.notAFeedText
        let pin = makeFeedPoolSessionPin(
            auth: context?.auth,
            featureFlags: context?.feedSync.featureFlags,
            contextID: context.map { ObjectIdentifier($0) }
        )
        let snapshot = SearchLoadSnapshot(pin: pin, loadToken: loadGate.begin())
        if isViewLoaded { render() }
        loadTask = Task { [weak self] in
            guard let self, !Task.isCancelled, self.loadGate.isCurrent(snapshot.loadToken) else { return }
            let country = self.countryProvider()
            let kind = FeedAddress.kind(of: address)
            let directOnly = FeedSyncURLBoundary.requiresDirectFetch(address)
            let outcome = directOnly
                ? nil
                : await self.resolveOutcome(address: address, country: country)
            guard !Task.isCancelled,
                  self.address == address,
                  self.loadGate.isCurrent(snapshot.loadToken) else { return }
            guard Self.sessionMatches(context: self.context, pin: snapshot.pin) else {
                self.finishSessionMismatch(snapshot: snapshot, address: address)
                return
            }

            var fetched = outcome?.podcastImportData(nowEpochMilliseconds: self.nowEpochMilliseconds())
            var finalPhase: FeedAddressPhase = .notAFeed
            if fetched == nil, outcome?.status != .notAFeed {
                switch kind {
                case .xiaoyuzhou:
                    finalPhase = .message(Self.xiaoyuzhouUnresolvedText)
                case .applePodcasts(let appleID):
                    fetched = await self.readAppleFallback(
                        appleID: appleID, country: country, snapshot: snapshot
                    )
                case .rssOrOther:
                    fetched = await self.readFeed(address, snapshot: snapshot)
                }
            }
            guard !Task.isCancelled,
                  self.address == address,
                  self.loadGate.isCurrent(snapshot.loadToken) else { return }
            guard Self.sessionMatches(context: self.context, pin: snapshot.pin) else {
                self.finishSessionMismatch(snapshot: snapshot, address: address)
                return
            }

            if let loaded = fetched, let feedURL = loaded.subscription.rssFeedUrl, !feedURL.isEmpty {
                let key = ImportPlan.feedKey(feedURL)
                let followedURLs = await self.followed()
                guard !Task.isCancelled,
                      self.address == address,
                      self.loadGate.isCurrent(snapshot.loadToken) else { return }
                guard Self.sessionMatches(context: self.context, pin: snapshot.pin) else {
                    self.finishSessionMismatch(snapshot: snapshot, address: address)
                    return
                }
                self.isFollowing = followedURLs.contains { ImportPlan.feedKey($0) == key }
                self.loadedSnapshot = snapshot
                self.phase = .loaded(loaded)
            } else {
                self.loadedSnapshot = nil
                self.phase = finalPhase
            }
            if self.isViewLoaded { self.render() }
        }
    }

    private func finishSessionMismatch(
        snapshot: SearchLoadSnapshot, address: String
    ) {
        guard self.address == address, self.loadGate.isCurrent(snapshot.loadToken) else { return }
        loadedSnapshot = nil
        phase = .notAFeed
        if isViewLoaded { render() }
    }

    private func resolveOutcome(
        address: String, country: String
    ) async -> DiscoveryResolveResponse? {
        if let resolve {
            return await resolve(address, country)
        }
        guard let context else { return nil }
        do {
            return try await context.api.discoveryResolveV2(url: address, country: country)
        } catch {
            return nil
        }
    }

    private func readAppleFallback(
        appleID: Int64, country: String, snapshot: SearchLoadSnapshot
    ) async -> PodcastImportData? {
        let lookup: DiscoveryAppleLookupPodcast?
        if let appleLookup {
            lookup = await appleLookup(appleID, country)
        } else {
            let client = DiscoveryAppleLookupClient(
                client: context?.api.client ?? HTTPClient()
            )
            lookup = try? await client.lookupPodcast(appleID: appleID, country: country)
        }
        guard !Task.isCancelled, makeSnapshotGuard(snapshot)(),
              let feedURL = DiscoveryFeedURLPolicy.validatedFeedURL(lookup?.feedUrl) else {
            return nil
        }
        return await readFeed(feedURL, snapshot: snapshot)
    }

    private func readFeed(
        _ url: String, snapshot: SearchLoadSnapshot
    ) async -> PodcastImportData? {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty,
              !DiscoveryFeedURLPolicy.isDirectoryHost(host)
        else { return nil }
        let directOnly = FeedSyncURLBoundary.requiresDirectFetch(trimmed)
        let validatedURL: String
        if directOnly {
            validatedURL = trimmed
        } else {
            guard let validated = DiscoveryFeedURLPolicy.validatedFeedURL(trimmed) else {
                return nil
            }
            validatedURL = validated
        }
        var data: PodcastImportData?
        if let fetch {
            data = await fetch(validatedURL)
        } else if directOnly {
            data = await Self.fetchDirectAddress(
                context: context, address: validatedURL, pin: snapshot.pin
            )
        } else {
            data = await Self.fetchAddress(
                context: context, address: validatedURL, pin: snapshot.pin
            )
        }
        guard let data else { return nil }
        return Self.replacingFeedURL(in: data, with: validatedURL)
    }

    private static func replacingFeedURL(
        in data: PodcastImportData, with feedURL: String
    ) -> PodcastImportData {
        var copy = data
        copy.subscription.rssFeedUrl = feedURL
        copy.feedEpisodes = copy.feedEpisodes.map { episode in
            var row = episode
            row.rssFeedUrl = feedURL
            return row
        }
        return copy
    }

    private var resolvedFeedAddress: String {
        if case .loaded(let data) = phase,
           let url = data.subscription.rssFeedUrl,
           !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return url
        }
        return address
    }

    private static func sessionMatches(
        context: UIContext?,
        pin: FeedPoolSessionPin
    ) -> Bool {
        guard let context else { return true }
        return feedPoolSessionMatches(
            auth: context.auth,
            pin: pin,
            featureFlags: context.feedSync.featureFlags
        )
    }

    private static func fetchDirectAddress(
        context: UIContext?,
        address: String,
        pin: FeedPoolSessionPin?
    ) async -> PodcastImportData? {
        if let context {
            let sessionPin = pin ?? makeFeedPoolSessionPin(
                auth: context.auth,
                featureFlags: context.feedSync.featureFlags
            )
            let matches = makeFeedPoolSessionGuard(
                auth: context.auth,
                pin: sessionPin,
                featureFlags: context.feedSync.featureFlags
            )
            guard matches() else { return nil }
            let fetcher = RSSFetcher(
                client: context.api.client,
                userAgent: AppConfiguration.rssUserAgent
            )
            let results = await fetcher.fetchPodcasts(
                urls: [address], onlyFirstEpisode: true, onBatch: nil
            )
            guard matches() else { return nil }
            return results.first
        }
        let fetcher = RSSFetcher(client: HTTPClient(), userAgent: AppConfiguration.rssUserAgent)
        return await fetcher.fetchPodcasts(
            urls: [address], onlyFirstEpisode: true, onBatch: nil
        ).first
    }

    private static func fetchAddress(
        context: UIContext?,
        address: String,
        pin: FeedPoolSessionPin?
    ) async -> PodcastImportData? {
        if let context {
            let sessionPin = pin ?? makeFeedPoolSessionPin(
                auth: context.auth,
                featureFlags: context.feedSync.featureFlags
            )
            let matches = makeFeedPoolSessionGuard(
                auth: context.auth,
                pin: sessionPin,
                featureFlags: context.feedSync.featureFlags
            )
            guard matches() else { return nil }
            let fetcher = FeedPoolFetcher(context: context)
            let results = await fetcher.fetchPodcasts(
                urls: [address], onlyFirstEpisode: true, onBatch: nil
            )
            guard matches() else { return nil }
            return results.first
        }
        let fetcher = RSSFetcher(client: HTTPClient(), userAgent: AppConfiguration.rssUserAgent)
        return await fetcher.fetchPodcasts(
            urls: [address], onlyFirstEpisode: true, onBatch: nil
        ).first
    }

    private static func follow(
        context: UIContext?,
        data: PodcastImportData,
        pin: FeedPoolSessionPin?,
        authGuard: (@Sendable () -> Bool)? = nil
    ) async -> Bool {
        guard let context else { return false }
        let sessionPin = pin ?? makeFeedPoolSessionPin(
            auth: context.auth,
            featureFlags: context.feedSync.featureFlags
        )
        let identityGuard = makeFeedPoolSessionGuard(
            auth: context.auth,
            pin: sessionPin,
            featureFlags: context.feedSync.featureFlags
        )
        let guardSession: @Sendable () -> Bool = {
            (authGuard?() ?? true) && identityGuard()
        }
        guard guardSession() else { return false }
        var channel = data.subscription
        let newest = data.feedEpisodes.first
        if let newest {
            channel.lastUpdated = newest.pubDate
        }
        let feedId = data.feedId.flatMap { $0.isEmpty ? nil : $0 }
        let cursor = data.syncCursor.flatMap { $0.isEmpty ? nil : $0 }
        let hasPoolMetadata = feedId != nil || cursor != nil
        let syncState: FeedSyncStateRow?
        if hasPoolMetadata {
            guard sessionPin.previewEnabled == true,
                  let url = channel.rssFeedUrl, !url.isEmpty,
                  let feedId, let cursor,
                  context.feedSync.featureFlags.isEnabled(FeedPoolFetcher.featureFlag)
            else { return false }
            syncState = FeedSyncStateRow(
                rssFeedUrl: url,
                feedId: feedId,
                syncCursor: cursor,
                syncedAt: Int64((Date().timeIntervalSince1970 * 1_000).rounded())
            )
        } else {
            syncState = nil
        }
        do {
            _ = try await context.database.feedRepository().applyFollow(
                subscription: channel,
                newestEpisode: newest,
                syncState: syncState,
                authGuard: guardSession
            )
        } catch {
            return false
        }
        guard guardSession() else { return false }
        NotificationCenter.default.post(name: ShowsShelfLayout.subscriptionsDidChange, object: nil)
        return true
    }

    private func makeSnapshotGuard(_ snapshot: SearchLoadSnapshot) -> @Sendable () -> Bool {
        let gate = loadGate
        let token = snapshot.loadToken
        if let context {
            let identityGuard = makeFeedPoolSessionGuard(
                auth: context.auth,
                pin: snapshot.pin,
                featureFlags: context.feedSync.featureFlags
            )
            return { gate.isCurrent(token) && identityGuard() }
        }
        return { gate.isCurrent(token) }
    }

    private func refreshFollowing() {
        guard case .loaded = phase, let snapshot = loadedSnapshot else { return }
        let key = ImportPlan.feedKey(resolvedFeedAddress)
        let token = snapshot.loadToken
        Task { [weak self] in
            guard let self else { return }
            let now = await self.followed().contains { ImportPlan.feedKey($0) == key }
            guard !Task.isCancelled,
                  self.loadGate.isCurrent(token),
                  self.loadedSnapshot?.loadToken == token,
                  case .loaded = self.phase
            else { return }
            guard now != self.isFollowing else { return }
            self.isFollowing = now
            self.render()
        }
    }

    // MARK: - Build

    private func build() {
        plate.backgroundColor = Theme.surface
        plate.layer.cornerRadius = Radius.card
        plate.layer.cornerCurve = .continuous
        plate.accessibilityIdentifier = "search-feed-row"
        plate.addAction(UIAction { [weak self] _ in self?.openShow() }, for: .touchUpInside)

        coverView.contentMode = .scaleAspectFill
        coverView.clipsToBounds = true
        coverView.layer.cornerRadius = Radius.artwork
        coverView.layer.cornerCurve = .continuous

        titleLabel.font = TypographyV2.emphasis.font()
        titleLabel.textColor = Theme.onSurface
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 2
        hostLabel.font = TypographyV2.meta.font()
        hostLabel.textColor = Theme.onSurfaceVariant
        hostLabel.adjustsFontForContentSizeCategory = true
        hostLabel.numberOfLines = 1

        followButton.accessibilityIdentifier = "search-feed-follow"
        followButton.setContentHuggingPriority(.required, for: .horizontal)
        followButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        followButton.addAction(UIAction { [weak self] _ in self?.followTapped() }, for: .touchUpInside)

        let texts = UIStackView(arrangedSubviews: [titleLabel, hostLabel])
        texts.axis = .vertical
        texts.spacing = Spacing.xxs
        let row = UIStackView(arrangedSubviews: [coverView, texts, followButton])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = Spacing.gap
        row.isUserInteractionEnabled = true
        row.translatesAutoresizingMaskIntoConstraints = false
        plate.addSubview(row)
        // Touches on the labels fall through to the plate; the button keeps its own.
        for item in [coverView, texts] { item.isUserInteractionEnabled = false }

        messageLabel.text = Self.notAFeedText
        messageLabel.font = TypographyV2.body.font()
        messageLabel.textColor = Theme.onSurfaceVariant
        messageLabel.adjustsFontForContentSizeCategory = true
        messageLabel.numberOfLines = 0
        messageLabel.accessibilityIdentifier = "search-feed-message"

        for item in [plate, messageLabel] {
            item.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(item)
        }
        let top = plate.topAnchor.constraint(equalTo: view.topAnchor, constant: topInset + Spacing.gap)
        topConstraint = top
        NSLayoutConstraint.activate([
            top,
            plate.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: Spacing.pageH),
            plate.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -Spacing.pageH),

            coverView.widthAnchor.constraint(equalToConstant: PodcastCardCell.coverSide),
            coverView.heightAnchor.constraint(equalToConstant: PodcastCardCell.coverSide),
            row.topAnchor.constraint(equalTo: plate.topAnchor, constant: Spacing.gap),
            row.bottomAnchor.constraint(equalTo: plate.bottomAnchor, constant: -Spacing.gap),
            row.leadingAnchor.constraint(equalTo: plate.leadingAnchor, constant: Spacing.gap),
            row.trailingAnchor.constraint(equalTo: plate.trailingAnchor, constant: -Spacing.gap),

            messageLabel.topAnchor.constraint(equalTo: plate.topAnchor, constant: Spacing.gap),
            messageLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: Spacing.pageH + Spacing.gap),
            messageLabel.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -(Spacing.pageH + Spacing.gap)),
        ])
    }

    // MARK: - Render

    private func render() {
        let isLoading: Bool
        if case .loading = phase { isLoading = true } else { isLoading = false }
        let showsSkeleton = skeletonDelay.update(isLoading: isLoading) { [weak self] in self?.render() }
        if !isLoading { endSkeleton() }
        switch phase {
        case .loading:
            plate.isHidden = !showsSkeleton
            messageLabel.isHidden = true
            plate.isUserInteractionEnabled = false
            followButton.isHidden = true
            coverView.kf.cancelDownloadTask()
            coverView.image = nil
            titleLabel.text = "Placeholder show title"
            hostLabel.text = "placeholder.example"
            beginSkeleton()
            plate.isAccessibilityElement = showsSkeleton
            plate.accessibilityLabel = "Loading"
        case .notAFeed:
            plate.isHidden = true
            messageLabel.isHidden = false
            messageLabel.text = Self.notAFeedText
            UIAccessibility.post(notification: .announcement, argument: Self.notAFeedText)
        case .message(let text):
            plate.isHidden = true
            messageLabel.isHidden = false
            messageLabel.text = text
            UIAccessibility.post(notification: .announcement, argument: text)
        case .loaded(let data):
            plate.isHidden = false
            messageLabel.isHidden = true
            plate.isUserInteractionEnabled = true
            let title = data.subscription.title ?? ""
            let shownFeed = resolvedFeedAddress
            titleLabel.text = title
            hostLabel.text = FeedAddress.host(of: shownFeed)
            coverView.setArtwork(
                data.subscription.imageUrl.flatMap(URL.init(string:)), title: title, side: PodcastCardCell.coverSide
            )
            followButton.isHidden = false
            var configuration = AnycastButton.configuration(isFollowing ? .secondary : .primary, title: isFollowing ? "Following" : "Follow")
            configuration.contentInsets = NSDirectionalEdgeInsets(
                top: Spacing.md, leading: Spacing.cardInner, bottom: Spacing.md, trailing: Spacing.cardInner
            )
            followButton.configuration = configuration
            followButton.isEnabled = !isFollowing
            plate.isAccessibilityElement = true
            plate.accessibilityLabel = "\(title), \(FeedAddress.host(of: shownFeed))"
            plate.accessibilityTraits = .button
            plate.accessibilityHint = "Opens the show"
            plate.accessibilityCustomActions = isFollowing ? [] : [
                UIAccessibilityCustomAction(name: "Follow") { [weak self] _ in
                    self?.followTapped()
                    return true
                },
            ]
        }
    }

    // MARK: - Skeleton

    /// The row's cover and two text lines as shared skeleton blocks; the
    /// real views stay in place (invisible) so the row keeps its size.
    private func beginSkeleton() {
        for view in [coverView, titleLabel, hostLabel] { view.alpha = 0 }
        let overlay = skeletonView ?? plate.installSkeletonOverlay()
        skeletonView = overlay
        overlay.shapes = [.cover(coverView), .lines(titleLabel, [0.6]), .lines(hostLabel, [0.4])]
        overlay.isHidden = false
    }

    private func endSkeleton() {
        skeletonView?.isHidden = true
        for view in [coverView, titleLabel, hostLabel] { view.alpha = 1 }
    }

    // MARK: - Actions

    private func openShow() {
        guard case .loaded(let data) = phase else { return }
        let feedURL = resolvedFeedAddress
        var seed = data.subscription
        seed.rssFeedUrl = feedURL
        lastOpenedShow = (feedURL, seed)
        guard let context else { return }
        ChannelViewController.present(
            from: self, context: context, rssFeedURL: feedURL, seed: seed
        )
    }

    private func followTapped() {
        guard case .loaded(let data) = phase, !isFollowing,
              let snapshot = loadedSnapshot,
              loadGate.isCurrent(snapshot.loadToken) else { return }
        isFollowing = true
        render()
        let guardSession = makeSnapshotGuard(snapshot)
        let subscribe = self.subscribe
        Task { [weak self] in
            guard let self else { return }
            let ok: Bool
            if guardSession() {
                if let subscribe {
                    let result = await subscribe(data)
                    ok = result && guardSession()
                } else {
                    ok = await Self.follow(
                        context: self.context,
                        data: data,
                        pin: snapshot.pin,
                        authGuard: guardSession
                    )
                }
            } else {
                ok = false
            }
            guard self.loadGate.isCurrent(snapshot.loadToken) else { return }
            if !ok {
                self.isFollowing = false
                self.render()
                if let window = self.view.window {
                    ToastPresenter.shared.show("Couldn\u{2019}t save. Try again.", in: window, duration: 3)
                }
            }
        }
    }
}
