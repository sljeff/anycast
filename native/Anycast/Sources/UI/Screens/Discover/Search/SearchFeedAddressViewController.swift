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
}

/// What the feed-address page is showing.
nonisolated enum FeedAddressPhase: Equatable {
    case loading
    case loaded(PodcastImportData)
    case notAFeed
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

    /// Reads the feed (newest episode only); nil when nothing that parses
    /// as a feed came back.
    typealias Fetch = @Sendable (String) async -> PodcastImportData?

    private let context: UIContext?
    private let loadGate = SearchLoadTokenGate()
    private let fetch: Fetch?
    private let followed: () async -> [String]
    private let subscribe: ((PodcastImportData) async -> Bool)?
    private var loadedSnapshot: SearchLoadSnapshot?

    private(set) var phase: FeedAddressPhase = .loading
    private(set) var address = ""
    private(set) var isFollowing = false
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
        subscribe: ((PodcastImportData) async -> Bool)? = nil
    ) {
        self.context = context
        self.fetch = fetch
        self.followed = followed ?? {
            guard let context else { return [] }
            return ((try? await context.database.subscriptionRepository().listAll()) ?? []).compactMap(\.rssFeedUrl)
        }
        self.subscribe = subscribe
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
        let pin = makeFeedPoolSessionPin(
            auth: context?.auth,
            featureFlags: context?.feedSync.featureFlags,
            contextID: context.map { ObjectIdentifier($0) }
        )
        let snapshot = SearchLoadSnapshot(pin: pin, loadToken: loadGate.begin())
        if isViewLoaded { render() }
        loadTask = Task { [weak self] in
            guard let self else { return }
            let fetched: PodcastImportData?
            if let fetch = self.fetch {
                fetched = await fetch(address)
            } else {
                fetched = await Self.fetchAddress(
                    context: self.context, address: address, pin: snapshot.pin
                )
            }
            guard !Task.isCancelled,
                  self.address == address,
                  self.loadGate.isCurrent(snapshot.loadToken) else { return }
            guard Self.sessionMatches(context: self.context, pin: snapshot.pin) else {
                self.loadedSnapshot = nil
                self.phase = .notAFeed
                if self.isViewLoaded { self.render() }
                return
            }
            if let fetched {
                let key = ImportPlan.feedKey(address)
                let followedURLs = await self.followed()
                guard !Task.isCancelled,
                      self.address == address,
                      self.loadGate.isCurrent(snapshot.loadToken) else { return }
                guard Self.sessionMatches(context: self.context, pin: snapshot.pin) else {
                    self.loadedSnapshot = nil
                    self.phase = .notAFeed
                    if self.isViewLoaded { self.render() }
                    return
                }
                self.isFollowing = followedURLs.contains { ImportPlan.feedKey($0) == key }
                self.loadedSnapshot = snapshot
                self.phase = .loaded(fetched)
            } else {
                self.loadedSnapshot = nil
                self.phase = .notAFeed
            }
            if self.isViewLoaded { self.render() }
        }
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
        guard case .loaded = phase else { return }
        let key = ImportPlan.feedKey(address)
        Task { [weak self] in
            guard let self else { return }
            let now = await self.followed().contains { ImportPlan.feedKey($0) == key }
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
            UIAccessibility.post(notification: .announcement, argument: Self.notAFeedText)
        case .loaded(let data):
            plate.isHidden = false
            messageLabel.isHidden = true
            plate.isUserInteractionEnabled = true
            let title = data.subscription.title ?? ""
            titleLabel.text = title
            hostLabel.text = FeedAddress.host(of: address)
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
            plate.accessibilityLabel = "\(title), \(FeedAddress.host(of: address))"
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
        guard case .loaded(let data) = phase, let context else { return }
        ChannelViewController.present(
            from: self, context: context, rssFeedURL: address, seed: data.subscription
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
