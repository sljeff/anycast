import UIKit
import AnycastKit

/// Full-screen Listening statistics screen: four-way window selector,
/// signed-out local-only banner, truthful signed-in sync strip, hero total
/// and trend chart, completion/streak metric cards, 24-hour rhythm, and top
/// shows. Follows the Anycast 2.0 sand/gold design system in Light and Dark.
final class ListeningViewController: UIViewController {

    private enum Layout {
        static let horizontal: CGFloat = Spacing.pageH
        static let headerTop: CGFloat = Spacing.md
        static let headerBottom: CGFloat = Spacing.sm
        static let cardRadius: CGFloat = Radius.card
        static let artworkSide: CGFloat = 48
    }

    typealias StatsLoader = (String, ListeningStatsWindow) async throws -> ListeningStatsSnapshot
    typealias ArtworkLoader = (String) async -> UIImage?

    private let context: UIContext
    private let database: AppDatabase
    private let statsLoader: StatsLoader
    private let artworkLoader: ArtworkLoader
    private let now: @Sendable () -> Date
    private let gregorianCalendar: Calendar
    private let resolvedTimeZone: TimeZone
    private let onOpenSettings: (() -> Void)?

    private(set) var selectedWindow: ListeningStatsWindow = .month
    private(set) var displayedSnapshot: ListeningStatsSnapshot?
    private(set) var model: ListeningPageModel?
    private(set) var displayedOwnerScope: String = ""
    private(set) var isStatisticsEnabled = true
    private(set) var isLoadingStats = false
    private(set) var loadToken: Int = 0
    private(set) var loadCount: Int = 0

    private let titleLabel = UILabel()
    private let closeButton = AnycastIconButton(
        style: .tonal, icon: AppIcons.close, accessibilityLabel: "Close"
    )
    let shareButton = UIButton(type: .system)
    let windowControl = UISegmentedControl(items: ListeningStatsWindow.allCases.map(\.rawValue))
    private let scrollView = UIScrollView()
    private let contentStack = UIStackView()
    private let dynamicStack = UIStackView()
    private let observationLoop = ObservationLoop()
    private nonisolated(unsafe) var uidObserverToken: UUID?
    private nonisolated(unsafe) var repositoryObservers: [NSObjectProtocol] = []
    private var lastObservedDataRevision: Int?
    private var lastObservedStatisticsEnabled: Bool?
    private var lastObservedClearRevision: Int?
    private var coalescedReloadTask: Task<Void, Never>?

    private struct ResolvedSnapshotKey: Equatable {
        let ownerScope: String
        let authGeneration: UInt64
        let window: ListeningStatsWindow
    }
    private var resolvedKey: ResolvedSnapshotKey?

    // Top-shows artwork cache: bounded by count and decoded byte cost, and
    // cleared whenever the active owner scope changes.
    private let artworkCache = NSCache<NSString, UIImage>()
    private var artworkTasks: [String: Task<Void, Never>] = [:]
    private var visibleArtworkViews: [(url: String, view: ListeningShowArtworkView)] = []

    /// True only when a resolved snapshot exists for the current owner,
    /// auth generation and window (never a placeholder zero snapshot).
    var canShareCurrentSnapshot: Bool {
        guard isStatisticsEnabled,
              let key = resolvedKey,
              let snapshot = displayedSnapshot
        else { return false }
        return key.ownerScope == (context.auth.currentUID ?? "")
            && key.authGeneration == context.auth.authGeneration
            && key.window == selectedWindow
            && snapshot.window == selectedWindow
    }

    // Views exposed for hosted tests.
    private(set) var signedOutBanner: UIView?
    private(set) var syncStrip: UIView?
    private(set) var pausedState: UIView?
    private(set) var emptyState: UIView?
    let topShowsStack = UIStackView()

    init(
        context: UIContext,
        database: AppDatabase? = nil,
        statsLoader: StatsLoader? = nil,
        artworkLoader: ArtworkLoader? = nil,
        now: @escaping @Sendable () -> Date = Date.init,
        calendar: Calendar = .current,
        timeZone: TimeZone? = nil,
        onOpenSettings: (() -> Void)? = nil
    ) {
        self.context = context
        let resolvedDatabase = database ?? context.database
        self.database = resolvedDatabase
        self.now = now
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.locale = Locale(identifier: "en_US_POSIX")
        gregorian.timeZone = timeZone ?? calendar.timeZone
        self.gregorianCalendar = gregorian
        self.resolvedTimeZone = gregorian.timeZone
        self.artworkLoader = artworkLoader ?? { url in
            await QuoteShareArtworkLoader.load(urlString: url)
        }
        self.onOpenSettings = onOpenSettings
        if let statsLoader {
            self.statsLoader = statsLoader
        } else {
            let aggregator = ListeningStatsAggregator(
                database: resolvedDatabase,
                calendar: gregorian,
                timeZone: gregorian.timeZone,
                now: now
            )
            self.statsLoader = { scope, window in
                try await aggregator.aggregate(ownerScope: scope, window: window)
            }
        }
        self.displayedOwnerScope = context.auth.currentUID ?? ""
        self.artworkCache.countLimit = 40
        self.artworkCache.totalCostLimit = 32 * 1024 * 1024
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .fullScreen
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit {
        MainActor.assumeIsolated {
            for task in artworkTasks.values { task.cancel() }
            if let uidObserverToken {
                context.auth.removeUIDObserver(uidObserverToken)
            }
            for observer in repositoryObservers {
                NotificationCenter.default.removeObserver(observer)
            }
        }
    }

    static func present(from presenter: UIViewController, context: UIContext) {
        let controller = ListeningViewController(context: context)
        controller.modalPresentationStyle = .fullScreen
        presenter.present(controller, animated: true)
    }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        Theme.installPageBase(on: view)
        displayedOwnerScope = context.auth.currentUID ?? ""
        buildChrome()
        observeState()
        if let sync = context.listeningSync {
            isStatisticsEnabled = sync.statisticsEnabled
            lastObservedDataRevision = sync.dataRevision
            lastObservedStatisticsEnabled = sync.statisticsEnabled
            lastObservedClearRevision = sync.clearRevision
        } else {
            lastObservedClearRevision = nil
        }
        render()
        if context.listeningSync == nil {
            isLoadingStats = true
            render()
            Task { [weak self] in
                guard let self else { return }
                let enabled = (try? await self.database.listeningSessionRepository()
                    .isStatisticsEnabled()) ?? true
                guard !Task.isCancelled else { return }
                self.isStatisticsEnabled = enabled
                self.lastObservedStatisticsEnabled = enabled
                self.reloadStats()
            }
        } else {
            reloadStats()
        }
    }

    // MARK: - Chrome

    private func buildChrome() {
        titleLabel.text = "Listening"
        titleLabel.font = TypographyV2.headlineMedium.font()
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = Theme.onSurface
        titleLabel.numberOfLines = 1
        titleLabel.accessibilityTraits = .header

        closeButton.configuration?.baseBackgroundColor = Theme.surfaceContainer
        closeButton.configuration?.baseForegroundColor = Theme.onSurface
        closeButton.addAction(UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        }, for: .touchUpInside)

        var share = UIButton.Configuration.plain()
        share.title = "Share"
        share.image = AppIcons.share
        share.imagePadding = 5
        share.baseForegroundColor = Theme.primary
        share.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 8)
        share.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = TypographyV2.emphasis.font()
            return outgoing
        }
        shareButton.configuration = share
        shareButton.accessibilityLabel = "Share"
        shareButton.accessibilityIdentifier = "listening-share-button"
        shareButton.addPressFeedback()
        shareButton.addAction(UIAction { [weak self] _ in
            self?.shareTapped()
        }, for: .touchUpInside)

        windowControl.selectedSegmentIndex = ListeningStatsWindow.allCases.firstIndex(of: selectedWindow) ?? 1
        windowControl.selectedSegmentTintColor = Theme.primary
        windowControl.backgroundColor = Theme.surfaceContainer
        windowControl.setTitleTextAttributes([
            .foregroundColor: Theme.onSurfaceVariant,
            .font: TypographyV2.meta.font(maximumPointSize: 20),
        ], for: .normal)
        windowControl.setTitleTextAttributes([
            .foregroundColor: Theme.onPrimary,
            .font: TypographyV2.emphasis.font(maximumPointSize: 20),
        ], for: .selected)
        windowControl.accessibilityIdentifier = "listening-window-control"
        windowControl.accessibilityLabel = "Time window"
        windowControl.addAction(UIAction { [weak self] _ in
            self?.windowControlChanged()
        }, for: .valueChanged)
        windowControl.heightAnchor.constraint(greaterThanOrEqualToConstant: 36).isActive = true

        for view in [titleLabel, closeButton, shareButton, scrollView] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        view.addSubview(closeButton)
        view.addSubview(titleLabel)
        view.addSubview(shareButton)
        view.addSubview(scrollView)

        contentStack.axis = .vertical
        contentStack.spacing = Spacing.gap
        contentStack.alignment = .fill
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(contentStack)
        scrollView.alwaysBounceVertical = true
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never

        dynamicStack.axis = .vertical
        dynamicStack.spacing = Spacing.gap
        dynamicStack.alignment = .fill
        contentStack.addArrangedSubview(windowControl)
        contentStack.addArrangedSubview(dynamicStack)

        NSLayoutConstraint.activate([
            closeButton.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: Layout.horizontal),
            closeButton.topAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.topAnchor, constant: Layout.headerTop
            ),

            titleLabel.leadingAnchor.constraint(equalTo: closeButton.trailingAnchor, constant: Spacing.gap),
            titleLabel.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: shareButton.leadingAnchor, constant: -Spacing.sm),

            shareButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -Layout.horizontal),
            shareButton.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            shareButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),

            scrollView.topAnchor.constraint(equalTo: closeButton.bottomAnchor, constant: Layout.headerBottom),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            contentStack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: Spacing.md),
            contentStack.bottomAnchor.constraint(
                equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -Spacing.xxl
            ),
            contentStack.leadingAnchor.constraint(
                equalTo: scrollView.contentLayoutGuide.leadingAnchor, constant: Layout.horizontal
            ),
            contentStack.trailingAnchor.constraint(
                equalTo: scrollView.contentLayoutGuide.trailingAnchor, constant: -Layout.horizontal
            ),
            contentStack.widthAnchor.constraint(
                equalTo: scrollView.frameLayoutGuide.widthAnchor, constant: -2 * Layout.horizontal
            ),
        ])
    }

    // MARK: - Observation

    private func observeState() {
        uidObserverToken = context.auth.addUIDObserver { [weak self] _ in
            self?.ownerScopeDidChange()
        }
        let center = NotificationCenter.default
        let names: [Notification.Name] = [
            ListeningSessionRepository.didChangeNotification,
            ListeningSessionRepository.didClearNotification,
        ]
        for name in names {
            let token = center.addObserver(
                forName: name, object: nil, queue: nil
            ) { [weak self] note in
                let scope = note.userInfo?["ownerScope"] as? String
                let isClear = note.name == ListeningSessionRepository.didClearNotification
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.repositoryDidChange(ownerScope: scope, isClear: isClear)
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.repositoryDidChange(ownerScope: scope, isClear: isClear)
                    }
                }
            }
            repositoryObservers.append(token)
        }
        if let sync = context.listeningSync {
            observationLoop.track(
                read: {
                    _ = sync.status
                    _ = sync.statisticsEnabled
                    _ = sync.dataRevision
                    _ = sync.clearRevision
                },
                onChange: { [weak self] in
                    self?.syncStateDidChange()
                }
            )
        }
    }

    private func cancelCoalescedReload() {
        coalescedReloadTask?.cancel()
        coalescedReloadTask = nil
    }

    /// Immediately drops any displayed snapshot and invalidates in-flight
    /// loads so pre-clear or previous-account numbers can never linger.
    private func invalidateLoadsAndDropSnapshot() {
        loadToken &+= 1
        displayedSnapshot = nil
        model = nil
        resolvedKey = nil
        emptyState = nil
        pausedState = nil
        visibleArtworkViews = []
    }

    private func ownerScopeDidChange() {
        if let share = presentedViewController as? ListeningSummaryShareSheetViewController {
            share.invalidateAndDismiss()
        }
        cancelCoalescedReload()
        displayedOwnerScope = context.auth.currentUID ?? ""
        artworkCache.removeAllObjects()
        for task in artworkTasks.values { task.cancel() }
        artworkTasks.removeAll()
        invalidateLoadsAndDropSnapshot()
        isLoadingStats = true
        render()
        reloadStats()
    }

    private func syncStateDidChange() {
        guard let sync = context.listeningSync else { return }
        let revision = sync.dataRevision
        let clearRevision = sync.clearRevision
        let enabled = sync.statisticsEnabled
        let dataChanged = lastObservedDataRevision != revision
        let clearChanged = lastObservedClearRevision != clearRevision
        let enabledChanged = lastObservedStatisticsEnabled != enabled || isStatisticsEnabled != enabled
        lastObservedDataRevision = revision
        lastObservedClearRevision = clearRevision
        lastObservedStatisticsEnabled = enabled
        isStatisticsEnabled = enabled
        if clearChanged {
            scheduleCoalescedReload(clearFirst: true)
        } else if enabledChanged && !enabled {
            cancelCoalescedReload()
            invalidateLoadsAndDropSnapshot()
            isLoadingStats = false
            reloadStats()
        } else if dataChanged || enabledChanged {
            scheduleCoalescedReload(clearFirst: false)
        } else {
            render()
        }
    }

    private func repositoryDidChange(ownerScope: String?, isClear: Bool) {
        let current = context.auth.currentUID ?? ""
        if let ownerScope, !ownerScope.isEmpty, ownerScope != current {
            return
        }
        scheduleCoalescedReload(clearFirst: isClear)
    }

    /// Coalesces bursts of repository notifications and sync revisions into a
    /// single reload, after an immediate clear drop when appropriate.
    private func scheduleCoalescedReload(clearFirst: Bool) {
        if clearFirst {
            cancelCoalescedReload()
            invalidateLoadsAndDropSnapshot()
            isLoadingStats = true
            render()
        }
        coalescedReloadTask?.cancel()
        coalescedReloadTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(25))
            guard let self, !Task.isCancelled else { return }
            self.coalescedReloadTask = nil
            if self.context.listeningSync == nil {
                let enabled = (try? await self.database.listeningSessionRepository()
                    .isStatisticsEnabled()) ?? self.isStatisticsEnabled
                guard !Task.isCancelled else { return }
                self.isStatisticsEnabled = enabled
                self.lastObservedStatisticsEnabled = enabled
            }
            self.reloadStats()
        }
    }

    // MARK: - Data loading

    func selectWindow(_ window: ListeningStatsWindow) {
        guard window != selectedWindow else { return }
        Haptics.selection()
        selectedWindow = window
        if let index = ListeningStatsWindow.allCases.firstIndex(of: window) {
            windowControl.selectedSegmentIndex = index
        }
        cancelCoalescedReload()
        invalidateLoadsAndDropSnapshot()
        isLoadingStats = true
        render()
        reloadStats()
    }

    private func windowControlChanged() {
        let windows = ListeningStatsWindow.allCases
        let index = windowControl.selectedSegmentIndex
        guard windows.indices.contains(index) else { return }
        selectWindow(windows[index])
    }

    /// Reloads the current window/account off-main while preserving an
    /// existing snapshot until the fresh result lands (unless the request is
    /// for a new window/account/statistics state).
    func reloadStats() {
        cancelCoalescedReload()
        loadToken &+= 1
        let token = loadToken
        let scope = context.auth.currentUID ?? ""
        let generation = context.auth.authGeneration
        let window = selectedWindow
        let enabled = isStatisticsEnabled
        displayedOwnerScope = scope
        loadCount += 1

        guard enabled else {
            isLoadingStats = false
            displayedSnapshot = nil
            resolvedKey = nil
            model = ListeningPageModel(
                snapshot: .empty(window: window),
                now: now(),
                calendar: gregorianCalendar,
                timeZone: resolvedTimeZone,
                isStatisticsEnabled: false
            )
            render()
            return
        }

        isLoadingStats = true
        render()
        Task { [weak self] in
            guard let self else { return }
            do {
                let snapshot = try await self.statsLoader(scope, window)
                guard !Task.isCancelled else { return }
                guard token == self.loadToken,
                      scope == (self.context.auth.currentUID ?? ""),
                      generation == self.context.auth.authGeneration,
                      window == self.selectedWindow,
                      scope == self.displayedOwnerScope,
                      self.isStatisticsEnabled
                else { return }
                self.displayedSnapshot = snapshot
                self.resolvedKey = ResolvedSnapshotKey(
                    ownerScope: scope,
                    authGeneration: generation,
                    window: window
                )
                self.isLoadingStats = false
                self.model = ListeningPageModel(
                    snapshot: snapshot,
                    now: self.now(),
                    calendar: self.gregorianCalendar,
                    timeZone: self.resolvedTimeZone,
                    isStatisticsEnabled: true
                )
                self.render()
            } catch {
                guard !Task.isCancelled else { return }
                guard token == self.loadToken,
                      scope == (self.context.auth.currentUID ?? ""),
                      generation == self.context.auth.authGeneration,
                      window == self.selectedWindow,
                      scope == self.displayedOwnerScope,
                      self.isStatisticsEnabled
                else { return }
                self.isLoadingStats = false
                self.render()
            }
        }
    }

    // MARK: - Rendering

    private func render() {
        defer { updateShareButtonState() }
        dynamicStack.arrangedSubviews.forEach {
            dynamicStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        signedOutBanner = nil
        syncStrip = nil
        pausedState = nil
        emptyState = nil
        visibleArtworkViews = []

        if displayedOwnerScope.isEmpty {
            let banner = makeSignedOutBanner()
            signedOutBanner = banner
            dynamicStack.addArrangedSubview(banner)
        } else if let sync = context.listeningSync,
                  let text = ListeningPageModel.syncStripText(
                      status: sync.status,
                      statisticsEnabled: isStatisticsEnabled,
                      rejectedCount: sync.rejectedCount
                  ) {
            let strip = makeSyncStrip(
                text: text,
                needsRetry: ListeningPageModel.syncStripNeedsRetry(
                    status: sync.status,
                    statisticsEnabled: isStatisticsEnabled,
                    rejectedCount: sync.rejectedCount
                )
            )
            syncStrip = strip
            dynamicStack.addArrangedSubview(strip)
        }

        if !isStatisticsEnabled {
            let paused = makePausedState()
            pausedState = paused
            dynamicStack.addArrangedSubview(paused)
            return
        }

        guard let snapshot = displayedSnapshot, let model else {
            if isLoadingStats {
                dynamicStack.addArrangedSubview(makeLoadingState())
            } else {
                let empty = makeEmptyState()
                emptyState = empty
                dynamicStack.addArrangedSubview(empty)
            }
            return
        }

        guard !model.isEmpty else {
            let empty = makeEmptyState()
            emptyState = empty
            dynamicStack.addArrangedSubview(empty)
            return
        }

        dynamicStack.addArrangedSubview(makeHeroCard(model: model, snapshot: snapshot))
        dynamicStack.addArrangedSubview(makeMetricRow(model: model))
        dynamicStack.addArrangedSubview(makeRhythmCard(model: model, snapshot: snapshot))
        dynamicStack.addArrangedSubview(makeTopShowsCard(model: model))
    }

    // MARK: - State views

    private func makeSignedOutBanner() -> UIView {
        let banner = UIView()
        banner.accessibilityIdentifier = "listening-signed-out-banner"
        banner.backgroundColor = Theme.primaryContainer
        banner.layer.cornerRadius = Radius.md
        banner.layer.cornerCurve = .continuous

        let title = UILabel()
        title.text = "Saved on this iPhone only"
        title.font = TypographyV2.emphasis.font()
        title.adjustsFontForContentSizeCategory = true
        title.textColor = Theme.onSurface
        title.numberOfLines = 0

        let subtitle = UILabel()
        subtitle.text = "Sign in to back up your listening history and sync across devices."
        subtitle.font = TypographyV2.meta.font()
        subtitle.adjustsFontForContentSizeCategory = true
        subtitle.textColor = Theme.onSurfaceVariant
        subtitle.numberOfLines = 0

        let titles = UIStackView(arrangedSubviews: [title, subtitle])
        titles.axis = .vertical
        titles.spacing = Spacing.xxs
        titles.translatesAutoresizingMaskIntoConstraints = false

        var signInConfig = UIButton.Configuration.filled()
        signInConfig.title = "Sign In"
        signInConfig.baseBackgroundColor = Theme.primary
        signInConfig.baseForegroundColor = Theme.onPrimary
        signInConfig.cornerStyle = .capsule
        signInConfig.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 14, bottom: 8, trailing: 14)
        signInConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = TypographyV2.emphasis.font()
            return outgoing
        }
        let signIn = UIButton(configuration: signInConfig)
        signIn.accessibilityLabel = "Sign In"
        signIn.accessibilityIdentifier = "listening-sign-in"
        signIn.addPressFeedback()
        signIn.addAction(UIAction { [weak self] _ in
            self?.context.presentLogin()
        }, for: .touchUpInside)
        signIn.translatesAutoresizingMaskIntoConstraints = false

        banner.addSubview(titles)
        banner.addSubview(signIn)
        NSLayoutConstraint.activate([
            titles.topAnchor.constraint(equalTo: banner.topAnchor, constant: Spacing.gap),
            titles.leadingAnchor.constraint(equalTo: banner.leadingAnchor, constant: Spacing.gap),
            titles.trailingAnchor.constraint(equalTo: banner.trailingAnchor, constant: -Spacing.gap),
            signIn.topAnchor.constraint(equalTo: titles.bottomAnchor, constant: Spacing.md),
            signIn.leadingAnchor.constraint(equalTo: banner.leadingAnchor, constant: Spacing.gap),
            signIn.bottomAnchor.constraint(equalTo: banner.bottomAnchor, constant: -Spacing.gap),
            signIn.heightAnchor.constraint(greaterThanOrEqualToConstant: 36),
        ])
        return banner
    }

    private func makeSyncStrip(text: String, needsRetry: Bool) -> UIView {
        if needsRetry {
            let button = UIButton(type: .system)
            var configuration = UIButton.Configuration.plain()
            configuration.title = text
            configuration.baseForegroundColor = Theme.onSurfaceVariant
            configuration.contentInsets = NSDirectionalEdgeInsets(
                top: 8, leading: 12, bottom: 8, trailing: 12
            )
            configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var outgoing = incoming
                outgoing.font = TypographyV2.meta.font()
                return outgoing
            }
            button.configuration = configuration
            button.backgroundColor = Theme.surfaceContainer
            button.layer.cornerRadius = Radius.pill
            button.layer.cornerCurve = .continuous
            button.accessibilityLabel = text
            button.accessibilityIdentifier = "listening-sync-strip"
            button.accessibilityHint = "Retries sync"
            button.addAction(UIAction { [weak self] _ in
                Haptics.tap()
                self?.context.listeningSync?.requestSync()
            }, for: .touchUpInside)
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 32).isActive = true
            return button
        }
        let label = PaddedLabel()
        label.text = text
        label.font = TypographyV2.meta.font()
        label.adjustsFontForContentSizeCategory = true
        label.textColor = Theme.onSurfaceVariant
        label.numberOfLines = 0
        label.backgroundColor = Theme.surfaceContainer
        label.layer.cornerRadius = Radius.pill
        label.layer.cornerCurve = .continuous
        label.clipsToBounds = true
        label.accessibilityIdentifier = "listening-sync-strip"
        label.accessibilityLabel = text
        let container = UIStackView(arrangedSubviews: [label, UIView()])
        container.axis = .horizontal
        container.alignment = .center
        container.isAccessibilityElement = false
        return container
    }

    private func makePausedState() -> UIView {
        let card = makeCardView(identifier: "listening-paused-state")
        let title = UILabel()
        title.text = "Listening statistics are paused"
        title.font = TypographyV2.emphasis.font()
        title.adjustsFontForContentSizeCategory = true
        title.textColor = Theme.onSurface
        title.numberOfLines = 0
        title.accessibilityTraits = .header

        let subtitle = UILabel()
        subtitle.text = "Turn on Listening Statistics in Settings to record and view your listening time."
        subtitle.font = TypographyV2.meta.font()
        subtitle.adjustsFontForContentSizeCategory = true
        subtitle.textColor = Theme.onSurfaceVariant
        subtitle.numberOfLines = 0

        var config = UIButton.Configuration.filled()
        config.title = "Open Settings"
        config.baseBackgroundColor = Theme.primary
        config.baseForegroundColor = Theme.onPrimary
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = TypographyV2.emphasis.font()
            return outgoing
        }
        let button = UIButton(configuration: config)
        button.accessibilityLabel = "Open Settings"
        button.accessibilityIdentifier = "listening-open-settings"
        button.addPressFeedback()
        button.addAction(UIAction { [weak self] _ in
            self?.openSettings()
        }, for: .touchUpInside)
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true

        let stack = UIStackView(arrangedSubviews: [title, subtitle, button])
        stack.axis = .vertical
        stack.spacing = Spacing.gap
        stack.alignment = .leading
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: Spacing.cardInner),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -Spacing.cardInner),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: Spacing.cardInner),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -Spacing.cardInner),
        ])
        return card
    }

    private func makeEmptyState() -> UIView {
        let card = makeCardView(
            identifier: "listening-empty-state",
            accessibilityLabel: "Play an episode to see your listening stats here."
        )
        let label = UILabel()
        label.text = "Play an episode to see your listening stats here."
        label.font = TypographyV2.body.font()
        label.adjustsFontForContentSizeCategory = true
        label.textColor = Theme.onSurfaceVariant
        label.numberOfLines = 0
        label.textAlignment = .center
        label.accessibilityIdentifier = "listening-empty-label"
        label.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: card.topAnchor, constant: Spacing.xxl),
            label.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -Spacing.xxl),
            label.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: Spacing.cardInner),
            label.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -Spacing.cardInner),
        ])
        return card
    }

    private func makeLoadingState() -> UIView {
        let card = makeCardView(identifier: "listening-loading", accessibilityLabel: "Loading")
        card.isAccessibilityElement = true
        let stack = UIStackView()
        stack.axis = .vertical
        stack.spacing = Spacing.md
        stack.translatesAutoresizingMaskIntoConstraints = false

        let kicker = UILabel()
        kicker.text = "Loading"
        kicker.font = TypographyV2.meta.font()
        kicker.textColor = .clear
        kicker.adjustsFontForContentSizeCategory = true

        let headline = UILabel()
        headline.text = "0.0 hrs"
        headline.font = TypographyV2.displayLarge.font()
        headline.textColor = .clear
        headline.adjustsFontForContentSizeCategory = true

        let subtitle = UILabel()
        subtitle.text = "Loading listening statistics"
        subtitle.font = TypographyV2.body.font()
        subtitle.textColor = .clear
        subtitle.adjustsFontForContentSizeCategory = true

        let chartPlaceholder = UIView()
        chartPlaceholder.translatesAutoresizingMaskIntoConstraints = false
        chartPlaceholder.layer.cornerRadius = Radius.sm
        chartPlaceholder.heightAnchor.constraint(equalToConstant: 88).isActive = true

        stack.addArrangedSubview(kicker)
        stack.addArrangedSubview(headline)
        stack.addArrangedSubview(subtitle)
        stack.addArrangedSubview(chartPlaceholder)
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: Spacing.cardInner),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -Spacing.cardInner),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: Spacing.cardInner),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -Spacing.cardInner),
        ])
        let overlay = card.installSkeletonOverlay()
        overlay.shapes = [
            .lines(kicker, [0.32]),
            .lines(headline, [0.48]),
            .lines(subtitle, [0.68]),
            .cover(chartPlaceholder),
        ]
        return card
    }

    // MARK: - Cards

    private func updateShareButtonState() {
        let enabled = canShareCurrentSnapshot
        shareButton.isEnabled = enabled
        shareButton.alpha = enabled ? 1 : 0.4
    }

    private func makeCardView(identifier: String, accessibilityLabel: String? = nil) -> UIView {
        let card = UIView()
        card.translatesAutoresizingMaskIntoConstraints = false
        card.backgroundColor = Theme.surface
        card.layer.cornerRadius = Layout.cardRadius
        card.layer.cornerCurve = .continuous
        card.layer.borderWidth = Spacing.hairline
        card.setDynamicBorderColor(Theme.outlineVariant)
        card.accessibilityIdentifier = identifier
        if let accessibilityLabel {
            card.isAccessibilityElement = true
            card.accessibilityLabel = accessibilityLabel
        }
        return card
    }

    private func makeHeroCard(model: ListeningPageModel, snapshot: ListeningStatsSnapshot) -> UIView {
        let card = makeCardView(identifier: "listening-hero-card")

        let kicker = UILabel()
        kicker.text = model.periodTitle
        kicker.font = TypographyV2.meta.font()
        kicker.adjustsFontForContentSizeCategory = true
        kicker.textColor = Theme.primary
        kicker.numberOfLines = 1

        let total = UILabel()
        total.text = model.totalHoursText
        total.font = TypographyV2.displayLarge.font()
        total.adjustsFontForContentSizeCategory = true
        total.textColor = Theme.onSurface
        total.numberOfLines = 1
        total.minimumScaleFactor = 0.5
        total.adjustsFontSizeToFitWidth = true

        let summary = UILabel()
        summary.text = model.episodeSummaryText
        summary.font = TypographyV2.body.font()
        summary.adjustsFontForContentSizeCategory = true
        summary.textColor = Theme.onSurfaceVariant
        summary.numberOfLines = 0

        let chart = ListeningBarChartView(
            bars: snapshot.buckets.map(\.audibleSeconds),
            barColor: Theme.primary,
            trackColor: Theme.surfaceContainerHigh,
            accessibilityLabel: "Listening trend for \(model.periodTitle)",
            accessibilityValue: ListeningPageModel.trendChartAccessibilityValue(snapshot: snapshot)
        )
        chart.heightAnchor.constraint(equalToConstant: 96).isActive = true

        let stack = UIStackView(arrangedSubviews: [kicker, total, summary, chart])
        stack.axis = .vertical
        stack.spacing = Spacing.md
        stack.setCustomSpacing(Spacing.xs, after: total)
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: Spacing.cardInner),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -Spacing.cardInner),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: Spacing.cardInner),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -Spacing.cardInner),
        ])
        return card
    }

    private func makeMetricRow(model: ListeningPageModel) -> UIView {
        let completed = makeMetricCard(
            title: "Completed",
            value: model.completedValueText,
            detail: model.completedDetailText,
            identifier: "listening-completed-card",
            accessibility: "Completed, \(model.completionRateText), \(model.completedDetailText)"
        )
        let streak = makeMetricCard(
            title: "Active Streak",
            value: model.activeStreakText,
            detail: model.bestStreakText,
            identifier: "listening-streak-card",
            accessibility: "Active Streak, \(model.activeStreakText), \(model.bestStreakText)"
        )
        let row = UIStackView(arrangedSubviews: [completed, streak])
        row.axis = .horizontal
        row.distribution = .fillEqually
        row.alignment = .fill
        row.spacing = Spacing.gap
        return row
    }

    private func makeMetricCard(
        title: String,
        value: String,
        detail: String,
        identifier: String,
        accessibility: String
    ) -> UIView {
        let card = makeCardView(identifier: identifier, accessibilityLabel: accessibility)
        let titleLabel = UILabel()
        titleLabel.text = title
        titleLabel.font = TypographyV2.meta.font()
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = Theme.onSurfaceVariant
        titleLabel.numberOfLines = 0

        let valueLabel = UILabel()
        valueLabel.text = value
        valueLabel.font = TypographyV2.headlineMedium.font()
        valueLabel.adjustsFontForContentSizeCategory = true
        valueLabel.textColor = Theme.onSurface
        valueLabel.numberOfLines = 1
        valueLabel.minimumScaleFactor = 0.6
        valueLabel.adjustsFontSizeToFitWidth = true

        let detailLabel = UILabel()
        detailLabel.text = detail
        detailLabel.font = TypographyV2.meta.font()
        detailLabel.adjustsFontForContentSizeCategory = true
        detailLabel.textColor = Theme.onSurfaceVariant
        detailLabel.numberOfLines = 0

        let stack = UIStackView(arrangedSubviews: [titleLabel, valueLabel, detailLabel])
        stack.axis = .vertical
        stack.spacing = Spacing.xs
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: Spacing.cardInner),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -Spacing.cardInner),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: Spacing.cardInner),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -Spacing.cardInner),
        ])
        return card
    }

    private func makeRhythmCard(model: ListeningPageModel, snapshot: ListeningStatsSnapshot) -> UIView {
        let card = makeCardView(identifier: "listening-rhythm-card")
        let title = UILabel()
        title.text = "Listening Rhythm"
        title.font = TypographyV2.emphasis.font()
        title.adjustsFontForContentSizeCategory = true
        title.textColor = Theme.onSurface
        title.numberOfLines = 0

        let peakCaption = UILabel()
        peakCaption.text = "Peak"
        peakCaption.font = TypographyV2.meta.font()
        peakCaption.adjustsFontForContentSizeCategory = true
        peakCaption.textColor = Theme.onSurfaceVariant
        peakCaption.numberOfLines = 1

        let peakValue = UILabel()
        peakValue.text = model.rhythmPeakText
        peakValue.font = TypographyV2.headlineMedium.font()
        peakValue.adjustsFontForContentSizeCategory = true
        peakValue.textColor = Theme.onSurface
        peakValue.numberOfLines = 0
        peakValue.accessibilityIdentifier = "listening-rhythm-peak"

        let chart = ListeningBarChartView(
            bars: model.rhythmBars.map(\.seconds),
            barColor: Theme.primary,
            trackColor: Theme.surfaceContainerHigh,
            accessibilityLabel: "24-hour listening rhythm",
            accessibilityValue: ListeningPageModel.rhythmChartAccessibilityValue(snapshot: snapshot)
        )
        chart.heightAnchor.constraint(equalToConstant: 88).isActive = true

        let startLabel = UILabel()
        startLabel.text = "0:00"
        startLabel.font = TypographyV2.meta.font(maximumPointSize: 16)
        startLabel.adjustsFontForContentSizeCategory = true
        startLabel.textColor = Theme.onSurfaceVariant
        let endLabel = UILabel()
        endLabel.text = "23:00"
        endLabel.font = TypographyV2.meta.font(maximumPointSize: 16)
        endLabel.adjustsFontForContentSizeCategory = true
        endLabel.textColor = Theme.onSurfaceVariant
        endLabel.textAlignment = .right
        let axis = UIStackView(arrangedSubviews: [startLabel, UIView(), endLabel])
        axis.axis = .horizontal
        axis.alignment = .center

        let stack = UIStackView(arrangedSubviews: [title, peakCaption, peakValue, chart, axis])
        stack.axis = .vertical
        stack.spacing = Spacing.xs
        stack.setCustomSpacing(Spacing.sm, after: title)
        stack.setCustomSpacing(Spacing.md, after: peakValue)
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: Spacing.cardInner),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -Spacing.cardInner),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: Spacing.cardInner),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -Spacing.cardInner),
        ])
        return card
    }

    private func makeTopShowsCard(model: ListeningPageModel) -> UIView {
        let card = makeCardView(identifier: "listening-top-shows-card")
        let title = UILabel()
        title.text = "Top Shows"
        title.font = TypographyV2.emphasis.font()
        title.adjustsFontForContentSizeCategory = true
        title.textColor = Theme.onSurface
        title.numberOfLines = 0
        title.accessibilityTraits = .header

        topShowsStack.axis = .vertical
        topShowsStack.spacing = Spacing.gap
        topShowsStack.alignment = .fill
        topShowsStack.arrangedSubviews.forEach {
            topShowsStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        visibleArtworkViews = []

        if model.topShows.isEmpty {
            let label = UILabel()
            label.text = "No shows yet"
            label.font = TypographyV2.meta.font()
            label.textColor = Theme.onSurfaceVariant
            topShowsStack.addArrangedSubview(label)
        } else {
            for show in model.topShows {
                let artworkView = ListeningShowArtworkView(title: show.title)
                let row = ListeningTopShowRowView(show: show, artworkView: artworkView)
                if let url = show.artworkURL?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !url.isEmpty {
                    visibleArtworkViews.append((url: url, view: artworkView))
                    if let cached = artworkCache.object(forKey: url as NSString) {
                        artworkView.setImage(cached)
                    } else {
                        loadArtworkIfNeeded(url)
                    }
                }
                topShowsStack.addArrangedSubview(row)
            }
        }

        let stack = UIStackView(arrangedSubviews: [title, topShowsStack])
        stack.axis = .vertical
        stack.spacing = Spacing.gap
        stack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: card.topAnchor, constant: Spacing.cardInner),
            stack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -Spacing.cardInner),
            stack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: Spacing.cardInner),
            stack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -Spacing.cardInner),
        ])
        return card
    }

    private func loadArtworkIfNeeded(_ url: String) {
        guard artworkTasks[url] == nil else { return }
        let loader = artworkLoader
        let task = Task { [weak self] in
            let loaded = await loader(url)
            guard let self, !Task.isCancelled else { return }
            self.artworkTasks[url] = nil
            guard let loaded else { return }
            self.artworkCache.setObject(
                loaded, forKey: url as NSString, cost: self.artworkCost(loaded)
            )
            for entry in self.visibleArtworkViews where entry.url == url {
                entry.view.setImage(loaded)
            }
        }
        artworkTasks[url] = task
    }

    private func artworkCost(_ image: UIImage) -> Int {
        if let cg = image.cgImage {
            return max(1, cg.bytesPerRow * cg.height)
        }
        return max(1, Int(image.size.width * image.size.height * 4))
    }

    // MARK: - Actions

    private func shareTapped() {
        guard canShareCurrentSnapshot,
              let snapshot = displayedSnapshot,
              snapshot.window == selectedWindow
        else { return }
        let periodTitle = ListeningPageModel.periodTitle(
            window: selectedWindow,
            now: now(),
            calendar: gregorianCalendar,
            timeZone: resolvedTimeZone
        )
        let model = ListeningSummaryShareModel(
            snapshot: snapshot,
            periodTitle: periodTitle,
            now: now(),
            calendar: gregorianCalendar,
            timeZone: resolvedTimeZone
        )
        let sheet = ListeningSummaryShareSheetViewController(
            context: context, model: model
        )
        present(sheet, animated: true)
    }

    private func openSettings() {
        if let onOpenSettings {
            onOpenSettings()
            return
        }
        if presentingViewController is SettingsViewController {
            dismiss(animated: true)
            return
        }
        let settings = SettingsViewController(context: context)
        AppSheets.presentExpand(settings, from: self)
    }
}

// MARK: - Small supporting views

/// Padded pill label used by the sync strip.
private final class PaddedLabel: UILabel {
    private let insets = UIEdgeInsets(top: 8, left: 12, bottom: 8, right: 12)

    override func drawText(in rect: CGRect) {
        super.drawText(in: rect.inset(by: insets))
    }

    override var intrinsicContentSize: CGSize {
        let size = super.intrinsicContentSize
        return CGSize(
            width: size.width + insets.left + insets.right,
            height: size.height + insets.top + insets.bottom
        )
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let fitted = super.sizeThatFits(CGSize(
            width: size.width - insets.left - insets.right, height: size.height
        ))
        return CGSize(
            width: fitted.width + insets.left + insets.right,
            height: fitted.height + insets.top + insets.bottom
        )
    }
}

/// Vertical bar chart shared by the hero trend and the 24-hour rhythm.
final class ListeningBarChartView: UIView {
    private var bars: [Int64] = []
    private let barColor: UIColor
    private let trackColor: UIColor
    private var barViews: [UIView] = []

    init(
        bars: [Int64],
        barColor: UIColor,
        trackColor: UIColor,
        accessibilityLabel: String,
        accessibilityValue: String
    ) {
        self.bars = bars
        self.barColor = barColor
        self.trackColor = trackColor
        super.init(frame: .zero)
        isAccessibilityElement = true
        self.accessibilityLabel = accessibilityLabel
        self.accessibilityValue = accessibilityValue
        buildBars()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        applyColors()
    }

    private func buildBars() {
        for view in barViews {
            view.removeFromSuperview()
        }
        barViews.removeAll()
        for _ in bars {
            let bar = UIView()
            bar.layer.cornerRadius = 2
            bar.layer.cornerCurve = .continuous
            addSubview(bar)
            barViews.append(bar)
        }
    }

    private func applyColors() {
        for (index, value) in bars.enumerated() where barViews.indices.contains(index) {
            barViews[index].backgroundColor = value > 0 ? barColor : trackColor
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard !barViews.isEmpty, bounds.width > 0, bounds.height > 0 else { return }
        let count = barViews.count
        let gap: CGFloat = count > 16 ? 1.5 : 3
        let width = max(1, (bounds.width - CGFloat(count - 1) * gap) / CGFloat(count))
        let maxValue = max(1, bars.max() ?? 0)
        for (index, view) in barViews.enumerated() {
            let value = bars[index]
            let fraction: CGFloat = value > 0
                ? max(0.04, CGFloat(value) / CGFloat(maxValue))
                : 0.03
            let height = max(2, bounds.height * fraction)
            let x = CGFloat(index) * (width + gap)
            view.frame = CGRect(x: x, y: bounds.height - height, width: width, height: height)
        }
        applyColors()
    }
}

/// Small artwork tile with a monogram fallback.
final class ListeningShowArtworkView: UIView {
    private let imageView = UIImageView()
    private let monogramLabel = UILabel()

    init(title: String) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        layer.cornerRadius = Radius.artwork
        layer.cornerCurve = .continuous
        clipsToBounds = true
        backgroundColor = Theme.surfaceContainerHigh
        widthAnchor.constraint(equalToConstant: 48).isActive = true
        heightAnchor.constraint(equalToConstant: 48).isActive = true

        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor),
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])

        let initial = title.trimmingCharacters(in: .whitespacesAndNewlines)
            .first.map { String($0).localizedUppercase } ?? "A"
        monogramLabel.text = initial
        monogramLabel.font = TypographyV2.emphasis.font()
        monogramLabel.adjustsFontForContentSizeCategory = true
        monogramLabel.textColor = Theme.onSurfaceVariant
        monogramLabel.textAlignment = .center
        monogramLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(monogramLabel)
        NSLayoutConstraint.activate([
            monogramLabel.centerXAnchor.constraint(equalTo: centerXAnchor),
            monogramLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        isAccessibilityElement = false
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func setImage(_ image: UIImage) {
        imageView.image = image
        monogramLabel.isHidden = true
    }
}

/// One ranked show row: artwork, truncated title, proportional progress bar
/// and hours listened.
final class ListeningTopShowRowView: UIView {
    let titleLabel = UILabel()
    let hoursLabel = UILabel()
    let progressView = ListeningProgressBarView()
    let artworkView: ListeningShowArtworkView

    init(show: ListeningPageModel.TopShow, artworkView: ListeningShowArtworkView) {
        self.artworkView = artworkView
        super.init(frame: .zero)
        isAccessibilityElement = true
        accessibilityLabel = "\(show.title), \(show.hoursText)"

        titleLabel.text = show.title
        titleLabel.font = TypographyV2.emphasis.font()
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = Theme.onSurface
        titleLabel.numberOfLines = 1
        titleLabel.lineBreakMode = .byTruncatingTail

        hoursLabel.text = show.hoursText
        hoursLabel.font = TypographyV2.meta.font()
        hoursLabel.adjustsFontForContentSizeCategory = true
        hoursLabel.textColor = Theme.onSurfaceVariant
        hoursLabel.numberOfLines = 1
        hoursLabel.setContentHuggingPriority(.required, for: .horizontal)
        hoursLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        progressView.progress = show.progress
        progressView.translatesAutoresizingMaskIntoConstraints = false
        progressView.heightAnchor.constraint(equalToConstant: 6).isActive = true

        let textStack = UIStackView(arrangedSubviews: [titleLabel, progressView])
        textStack.axis = .vertical
        textStack.spacing = Spacing.sm

        let row = UIStackView(arrangedSubviews: [artworkView, textStack, hoursLabel])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = Spacing.gap
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor, constant: Spacing.xs),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Spacing.xs),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            heightAnchor.constraint(greaterThanOrEqualToConstant: 48),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

/// Thin proportional progress bar.
final class ListeningProgressBarView: UIView {
    var progress: Double = 0 {
        didSet { setNeedsLayout() }
    }
    private let fillView = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = Theme.surfaceContainerHigh
        layer.cornerRadius = 3
        layer.cornerCurve = .continuous
        clipsToBounds = true
        fillView.backgroundColor = Theme.primary
        fillView.layer.cornerRadius = 3
        fillView.layer.cornerCurve = .continuous
        addSubview(fillView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let clamped = CGFloat(min(1, max(0, progress)))
        fillView.frame = CGRect(
            x: 0, y: 0, width: bounds.width * clamped, height: bounds.height
        )
    }
}
