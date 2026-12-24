import UIKit
import AnycastKit

/// In-flow show header and tools, followed by identity-addressed episode cards.
/// The compact bar owns the visible cover/title for the entire scroll lifetime.
@MainActor
final class ChannelViewController: UIViewController {
    nonisolated enum StateKind: Hashable, Sendable {
        case loading, waiting, empty, error, accessRestricted, noChannel
        case skeleton(Int)
        /// Compact retry row under locally cached rows when an update failed.
        case retryBanner
    }
    nonisolated enum Item: Hashable, Sendable {
        case header, tools
        case episode(String)
        case state(StateKind)
        case alternativesHeader
        case alternative(String)
    }

    private let context: UIContext
    private let configuredRSSFeedURL: String?
    private let configuredSeed: SubscriptionRow?
    private let autoPlayEnclosureURL: String?
    private let deepLinkStartSeconds: Int?
    private var deepLinkTask: Task<Void, Never>?
    private var deepLinkStarted = false
    private var deepLinkCancelled = false
    private var deepLinkInFlight = false
    private var deepLinkGeneration: UInt64 = 0
    /// Root-owned intent validity, checked before lookup, playlist/play, and seek.
    private let isDeepLinkIntentValid: () -> Bool
    /// Test seam: deep links can verify playback without presenting the player.
    var opensPlayerPageForDeepLink = true
    private var viewModel: ChannelViewModel?
    private let collectionView: ListActionCollectionView
    private let playerBar: PlayerBarView
    private let playerBarHeight: NSLayoutConstraint
    private let compactBar = ChannelCompactBar()
    private var compactBarHeight: NSLayoutConstraint!
    private var dataSource: UICollectionViewDiffableDataSource<Int, Item>!
    private var binder: ChannelEpisodeListBinder?
    /// The episode URLs the binder's relationship facts were last loaded for.
    private var factsURLs: [String] = []
    private(set) var actionController: ListActionController!
    private(set) var displayedEpisodes: [FeedEpisodeRow] = []
    private var episodesByID: [String: FeedEpisodeRow] = [:]
    private var actionableIDs: Set<String> = []
    private var alternativesByID: [String: SubscriptionRow] = [:]
    private var renderedAlternativesByID: [String: SubscriptionRow] = [:]
    /// The seed handed to the last opened replacement show (tests and UI).
    private(set) var lastOpenedAlternativeSeed: SubscriptionRow?
    private struct FallbackKey: Hashable {
        var title: String?
        var date: Int64?
        var enclosure: String?
    }
    private var unidentifiedIDs: [FallbackKey: [String]] = [:]
    private struct HeaderInputs: Equatable {
        var channel: SubscriptionRow
        var expanded: Bool
        var subscription: ChannelSubscriptionDisplay
        var loading: Bool
        var category: UIContentSizeCategory
        var resumes = false
    }
    private var renderedHeader: HeaderInputs?
    private var renderedOrder: Bool?
    private var descriptionHTML: String?
    private var plainDescription = ""
    private struct BarLayoutKey: Equatable {
        var width: CGFloat
        var title: String
        var author: String?
        var category: UIContentSizeCategory
    }
    private var barLayoutKey: BarLayoutKey?
    private var headerSlots: ChannelHeaderLayout?
    private var barGeometry = ChannelBarGeometry(safeAreaTop: 0, titleHeight: 0)
    private var descriptionExpanded = false
    private var descriptionTransition = 0
    private let htmlRenderer = HTMLContentRenderer()
    private let skeletonDelay = LoadingDelay()
    private let loadMoreSkeletonDelay = LoadingDelay()
    static let skeletonRowCount = 6
    private static let loadMoreSkeletonIndex = 9_999
    private let modelObservation = ObservationLoop()
    private let playbackObservation = ObservationLoop()
    /// A share presentation is in flight until its activity controller finishes.
    private var shareInFlight = false
    /// Receives toasts instead of the window presenter (tests).
    var toastSink: ((String) -> Void)?
    /// The text of the most recent share presentation.
    private(set) var lastSharedText: String?
    /// Replaces the system presentation of the share panel (tests: the
    /// simulator test host does not present activity controllers).
    var activityPresenter: ((UIActivityViewController) -> Void)?
    /// Tests that do not want the background short-share request can turn it off.
    var prefetchesShortShareURL = true
    /// Tests can observe an opened replacement instead of presenting its sheet.
    var alternativeOpener: ((String, SubscriptionRow) -> Void)?

    init(context: UIContext) {
        self.context = context
        self.configuredRSSFeedURL = nil
        self.configuredSeed = nil
        self.autoPlayEnclosureURL = nil
        self.deepLinkStartSeconds = nil
        self.isDeepLinkIntentValid = { true }
        (collectionView, playerBar, playerBarHeight) = Self.makeCoreViews(context: context)
        super.init(nibName: nil, bundle: nil)
    }

    init(
        context: UIContext,
        rssFeedURL: String,
        seed: SubscriptionRow? = nil,
        autoPlayEnclosureURL: String? = nil,
        startSeconds: Int? = nil,
        isDeepLinkIntentValid: (() -> Bool)? = nil
    ) {
        self.context = context
        self.configuredRSSFeedURL = rssFeedURL
        self.configuredSeed = seed
        self.autoPlayEnclosureURL = autoPlayEnclosureURL
        self.deepLinkStartSeconds = startSeconds
        self.isDeepLinkIntentValid = isDeepLinkIntentValid ?? { true }
        (collectionView, playerBar, playerBarHeight) = Self.makeCoreViews(context: context)
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Present factory used by the card/detail paths (card.dart:311-318).
    @discardableResult
    static func present(
        from presenter: UIViewController,
        context: UIContext,
        rssFeedURL: String,
        seed: SubscriptionRow? = nil,
        autoPlayEnclosureURL: String? = nil,
        startSeconds: Int? = nil,
        isDeepLinkIntentValid: (() -> Bool)? = nil,
        presentationCompletion: (() -> Void)? = nil
    ) -> ChannelViewController {
        let controller = ChannelViewController(
            context: context,
            rssFeedURL: rssFeedURL,
            seed: seed,
            autoPlayEnclosureURL: autoPlayEnclosureURL,
            startSeconds: startSeconds,
            isDeepLinkIntentValid: isDeepLinkIntentValid
        )
        AppSheets.presentExpand(
            controller,
            from: presenter,
            completion: presentationCompletion
        )
        return controller
    }

    private static func makeCoreViews(context: UIContext) -> (ListActionCollectionView, PlayerBarView, NSLayoutConstraint) {
        let collection = ListActionCollectionView(frame: .zero, collectionViewLayout: UICollectionViewLayout())
        collection.backgroundColor = .clear
        collection.contentInsetAdjustmentBehavior = .never
        collection.keyboardDismissMode = .interactive
        if #available(iOS 26.0, *) { collection.topEdgeEffect.isHidden = true }
        collection.translatesAutoresizingMaskIntoConstraints = false
        let player = context.makePlayerBar(style: .capsule)
        player.translatesAutoresizingMaskIntoConstraints = false
        return (collection, player, player.heightAnchor.constraint(equalToConstant: 58))
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        Theme.installPageBase(on: view)
        sheetPresentationController?.prefersGrabberVisible = true
        buildViewHierarchy()
        if !deepLinkCancelled {
            resolveChannel()
            startDeepLinkIfNeeded()
        }
        collectionView.setCollectionViewLayout(makeLayout(), animated: false)
        configureDataSource()
        configureActionController()
        compactBar.onTap = { [weak self] in
            guard let self else { return }
            self.actionController.close(animated: false)
            self.collectionView.setContentOffset(CGPoint(x: 0, y: -self.collectionView.adjustedContentInset.top), animated: true)
        }
        modelObservation.track(read: { [weak self] in
            guard let model = self?.viewModel else { return }
            _ = model.channel
            _ = model.episodes
            _ = model.isLoading
            _ = model.fetchFailed
            _ = model.accessRestricted
            _ = model.subscribed
            _ = model.subscriptionChecked
            _ = model.isLoadingMore
            _ = model.alternatives
        }, onChange: { [weak self] in self?.render() })
        playbackObservation.track(read: { [weak self] in
            _ = self?.context.playback.currentEpisodeContent
        }, onChange: { [weak self] in self?.renderPlayerBar() })
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (controller: ChannelViewController, _) in
            controller.collectionView.collectionViewLayout.invalidateLayout()
            controller.render()
        }
        render()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        binder?.refreshPlaylistMembership()
        if prefetchesShortShareURL, let model = viewModel {
            let api = context.api
            let rssFeedURL = model.rssFeedURL
            model.prefetchShortShareURL { await api.createChannelShareV2(rssFeedURL: rssFeedURL) }
        }
    }

    /// Cancels any in-flight episode lookup/playlist add/playback for this
    /// share presentation (newer share deep link, dismissal, or test teardown).
    /// Terminal latch: cancelling before `loadViewIfNeeded()` permanently
    /// prevents the deep-link task (and its initial channel load) from starting.
    func cancelDeepLinkLookup() {
        deepLinkCancelled = true
        deepLinkGeneration &+= 1
        let wasInFlight = deepLinkInFlight
        deepLinkInFlight = false
        deepLinkTask?.cancel()
        deepLinkTask = nil
        if wasInFlight {
            viewModel?.cancelDeepLinkLookup()
        }
    }

    private func isDeepLinkCurrent(_ generation: UInt64) -> Bool {
        !deepLinkCancelled &&
            generation == deepLinkGeneration &&
            !isBeingDismissed &&
            !isMovingFromParent &&
            isDeepLinkIntentValid()
    }

    private func startDeepLinkIfNeeded() {
        guard !deepLinkCancelled,
              !deepLinkStarted,
              let enclosureURL = autoPlayEnclosureURL,
              let model = viewModel,
              isDeepLinkIntentValid()
        else { return }
        deepLinkStarted = true
        deepLinkInFlight = true
        deepLinkGeneration &+= 1
        let generation = deepLinkGeneration
        let startSeconds = deepLinkStartSeconds
        deepLinkTask = Task { [weak self] in
            defer { self?.deepLinkInFlight = false }
            guard let self, !Task.isCancelled, self.isDeepLinkCurrent(generation) else { return }
            let episode = await model.resolveEpisodeForDeepLink(enclosureURL: enclosureURL)
            guard !Task.isCancelled, self.isDeepLinkCurrent(generation), let episode else { return }
            guard let binder = self.binder else { return }
            guard !Task.isCancelled, self.isDeepLinkCurrent(generation) else { return }
            // Check root intent validity immediately before playlist mutation.
            guard self.isDeepLinkIntentValid() else { return }
            guard let row = await binder.addToTop(episode) else { return }
            guard !Task.isCancelled, self.isDeepLinkCurrent(generation) else { return }
            var playable = row
            if let startSeconds {
                playable.playedDuration = Int64(startSeconds) * 1_000
            }
            guard !Task.isCancelled, self.isDeepLinkCurrent(generation),
                  self.isDeepLinkIntentValid()
            else { return }
            await self.context.playback.playByEpisode(playable)
            guard !Task.isCancelled, self.isDeepLinkCurrent(generation) else { return }
            let targetEnclosureURL = episode.enclosureUrl ?? enclosureURL
            if let startSeconds {
                // Before seeking, verify both that this intent is still current
                // and that playback actually selected the target episode.
                guard !Task.isCancelled, self.isDeepLinkCurrent(generation),
                      self.context.playback.currentEpisode?.enclosureUrl == targetEnclosureURL
                else { return }
                await self.context.playback.seek(Int64(startSeconds) * 1_000)
                guard !Task.isCancelled, self.isDeepLinkCurrent(generation),
                      self.context.playback.currentEpisode?.enclosureUrl == targetEnclosureURL
                else { return }
            }
            if self.opensPlayerPageForDeepLink, self.presentedViewController == nil {
                self.context.openPlayerPage(from: self)
            }
        }
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        updateListInsets()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        updateListInsets()
        updateBarMetrics()
        updateCompactBar()
    }

    private func buildViewHierarchy() {
        view.addSubview(collectionView)
        view.addSubview(compactBar)
        let bottomFade = ScrollEdgeFade(edge: .bottom)
        view.addSubview(bottomFade)
        view.addSubview(playerBar)
        view.accessibilityElements = [compactBar, collectionView, playerBar]
        compactBar.translatesAutoresizingMaskIntoConstraints = false
        compactBarHeight = compactBar.heightAnchor.constraint(equalToConstant: 0)
        NSLayoutConstraint.activate([
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            compactBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            compactBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            compactBar.topAnchor.constraint(equalTo: view.topAnchor),
            compactBarHeight,
            playerBar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: Spacing.pageH),
            playerBar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -Spacing.pageH),
            playerBar.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -Spacing.xs),
            playerBarHeight,
            bottomFade.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bottomFade.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bottomFade.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            bottomFade.topAnchor.constraint(equalTo: playerBar.topAnchor, constant: -ScrollEdgeFade.fadeLength),
        ])
        collectionView.delegate = self
        collectionView.register(ChannelHeaderCell.self, forCellWithReuseIdentifier: ChannelHeaderCell.reuseIdentifier)
        collectionView.register(ChannelToolsCell.self, forCellWithReuseIdentifier: ChannelToolsCell.reuseIdentifier)
        collectionView.register(ChannelStateCell.self, forCellWithReuseIdentifier: ChannelStateCell.reuseIdentifier)
        collectionView.register(ChannelAlternativesHeaderCell.self, forCellWithReuseIdentifier: ChannelAlternativesHeaderCell.reuseIdentifier)
        collectionView.register(ChannelAlternativeCell.self, forCellWithReuseIdentifier: ChannelAlternativeCell.reuseIdentifier)
        collectionView.register(EpisodeCardCell.self, forCellWithReuseIdentifier: EpisodeCardCell.reuseIdentifier)
    }

    private func resolveChannel() {
        let rssFeedURL: String
        if let configured = configuredRSSFeedURL {
            rssFeedURL = configured
        } else if let episode = context.playback.currentEpisode,
                  let rss = episode.rssFeedUrl, !rss.isEmpty {
            rssFeedURL = rss
        } else {
            return
        }

        var seed = configuredSeed
        if seed == nil, let episode = context.playback.currentEpisode, episode.rssFeedUrl == rssFeedURL {
            seed = SubscriptionRow(
                rssFeedUrl: rssFeedURL,
                title: episode.channelTitle,
                imageUrl: episode.imageUrl
            )
        }

        let entry = ChannelSessionStore.shared.entry(context: context, rssFeedURL: rssFeedURL, seed: seed)
        viewModel = entry.model
        let binder = ChannelEpisodeListBinder(
            owner: self,
            context: context,
            viewModel: entry.model,
            htmlRenderer: htmlRenderer
        )
        binder.onListContentChanged = { [weak self] in self?.refreshVisibleCards() }
        binder.onItemsChanged = { [weak self] urls in self?.reconfigureEpisodes(urls: urls) }
        binder.startObservingPlayback()
        self.binder = binder

        if entry.isNew {
            let model = entry.model
            Task { await model.prepare() }
        }
    }

    private func makeLayout() -> UICollectionViewCompositionalLayout {
        UICollectionViewCompositionalLayout { sectionIndex, _ in
            if sectionIndex == 0 {
                let header = NSCollectionLayoutItem(layoutSize: NSCollectionLayoutSize(
                    widthDimension: .fractionalWidth(1), heightDimension: .estimated(240)
                ))
                let tools = NSCollectionLayoutItem(layoutSize: NSCollectionLayoutSize(
                    widthDimension: .fractionalWidth(1), heightDimension: .estimated(ChannelToolsCell.fixedHeight)
                ))
                let group = NSCollectionLayoutGroup.vertical(layoutSize: NSCollectionLayoutSize(
                    widthDimension: .fractionalWidth(1), heightDimension: .estimated(240 + ChannelToolsCell.fixedHeight)
                ), subitems: [header, tools])
                return NSCollectionLayoutSection(group: group)
            }
            if sectionIndex == 2 {
                let header = NSCollectionLayoutItem(layoutSize: NSCollectionLayoutSize(
                    widthDimension: .fractionalWidth(1), heightDimension: .estimated(40)
                ))
                let group = NSCollectionLayoutGroup.horizontal(layoutSize: header.layoutSize, subitems: [header])
                let section = NSCollectionLayoutSection(group: group)
                section.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)
                return section
            }
            if sectionIndex == 3 {
                let item = NSCollectionLayoutItem(layoutSize: NSCollectionLayoutSize(
                    widthDimension: .fractionalWidth(1), heightDimension: .estimated(72)
                ))
                let group = NSCollectionLayoutGroup.horizontal(layoutSize: item.layoutSize, subitems: [item])
                let section = NSCollectionLayoutSection(group: group)
                section.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 16, bottom: 24, trailing: 16)
                section.interGroupSpacing = Spacing.sm
                return section
            }
            let item = NSCollectionLayoutItem(layoutSize: NSCollectionLayoutSize(
                widthDimension: .fractionalWidth(1), heightDimension: .estimated(EpisodeCardCell.showRowHeight)
            ))
            let group = NSCollectionLayoutGroup.horizontal(layoutSize: item.layoutSize, subitems: [item])
            let section = NSCollectionLayoutSection(group: group)
            section.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 16, bottom: 0, trailing: 16)
            section.interGroupSpacing = EpisodeCardCell.spacing
            return section
        }
    }

    private func configureDataSource() {
        dataSource = UICollectionViewDiffableDataSource<Int, Item>(collectionView: collectionView) { [weak self] collection, path, item in
            guard let self else { return nil }
            switch item {
            case .header:
                let cell = collection.dequeueReusableCell(withReuseIdentifier: ChannelHeaderCell.reuseIdentifier, for: path) as! ChannelHeaderCell
                cell.configure(channel: self.viewModel?.channel ?? SubscriptionRow(), plainDescription: self.plainDescription, expanded: self.descriptionExpanded,
                               subscription: self.subscriptionDisplay, loading: self.viewModel?.isLoading ?? false, resumes: self.latestResumes)
                cell.onPlay = { [weak self] in self?.latestEpisodeTapped() }
                cell.onFollow = { [weak self] in self?.subscriptionTapped($0) }
                cell.onShare = { [weak self] in self?.shareTapped($0) }
                cell.onCopyRSS = { [weak self] in self?.copyRSSTapped() }
                cell.descriptionText.onToggle = { [weak self] in self?.toggleDescription(expanded: $0) }
                // Resolve at accessibility query time, including author fade changes.
                cell.headerAccessibilityElements = { [weak self] in self?.compactBar.headerAccessibilityElements ?? [] }
                return cell
            case .tools:
                let cell = collection.dequeueReusableCell(withReuseIdentifier: ChannelToolsCell.reuseIdentifier, for: path) as! ChannelToolsCell
                cell.setOrder(reversed: self.viewModel?.isReversed ?? false)
                cell.onOrderToggle = { [weak self] in self?.flipOrder() }
                cell.onSearch = { [weak self] in
                    guard let self, let model = self.viewModel else { return }
                    ChannelSearchViewController.present(from: self, context: self.context, rssFeedURL: model.rssFeedURL, searchText: "")
                }
                return cell
            case .episode(let id):
                let cell = collection.dequeueReusableCell(withReuseIdentifier: EpisodeCardCell.reuseIdentifier, for: path) as! EpisodeCardCell
                if let episode = self.episodesByID[id] {
                    self.binder?.configure(cell: cell, episode: episode,
                                           actionID: self.actionableIDs.contains(id) ? id : nil, at: path, in: collection)
                }
                return cell
            case .state(.skeleton):
                let cell = collection.dequeueReusableCell(withReuseIdentifier: EpisodeCardCell.reuseIdentifier, for: path) as! EpisodeCardCell
                cell.configureSkeleton()
                self.actionController?.reapplyGap(to: cell, id: "")
                return cell
            case .state(let kind):
                let cell = collection.dequeueReusableCell(withReuseIdentifier: ChannelStateCell.reuseIdentifier, for: path) as! ChannelStateCell
                cell.configure(kind: kind) { [weak self] in
                    guard let model = self?.viewModel else { return }
                    Task { await model.retryFetch() }
                }
                return cell
            case .alternativesHeader:
                return collection.dequeueReusableCell(
                    withReuseIdentifier: ChannelAlternativesHeaderCell.reuseIdentifier, for: path
                )
            case .alternative(let id):
                let cell = collection.dequeueReusableCell(
                    withReuseIdentifier: ChannelAlternativeCell.reuseIdentifier, for: path
                ) as! ChannelAlternativeCell
                if let row = self.alternativesByID[id] {
                    cell.configure(row: row)
                }
                return cell
            }
        }
    }

    private var subscriptionDisplay: ChannelSubscriptionDisplay {
        guard let model = viewModel else { return .loading }
        return .display(subscribed: model.subscribed, subscriptionChecked: model.subscriptionChecked, hasTitle: model.hasTitle)
    }

    /// The newest episode is in progress by the same rule the card meter uses.
    private var latestResumes: Bool {
        guard let first = viewModel?.latestEpisode, let binder else { return false }
        return binder.showMeta(for: first).progress != nil
    }

    /// Reconfigures only the header item, and only when the primary title changes.
    private func orderedAlternatives(_ rows: [SubscriptionRow]) -> [(String, SubscriptionRow)] {
        var seen = Set<String>()
        return rows.compactMap { row in
            guard let url = row.rssFeedUrl, !url.isEmpty, seen.insert(url).inserted else {
                return nil
            }
            return (url, row)
        }
    }

    /// Opens a healthy replacement with the complete replacement row as its
    /// seed. The original show and its subscription stay untouched.
    func openAlternative(feedURL: String) {
        guard let row = renderedAlternativesByID[feedURL] ?? alternativesByID[feedURL],
              let url = row.rssFeedUrl, !url.isEmpty else { return }
        viewModel?.cancelAlternatives(clear: false)
        var seed = row
        seed.rssFeedUrl = url
        lastOpenedAlternativeSeed = seed
        if let alternativeOpener {
            alternativeOpener(url, seed)
            return
        }
        ChannelViewController.present(
            from: self, context: context, rssFeedURL: url, seed: seed
        )
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        viewModel?.cancelAlternatives(clear: false)
        if isBeingDismissed || isMovingFromParent {
            cancelDeepLinkLookup()
        }
    }

    private func refreshPrimaryTitle() {
        guard let dataSource, renderedHeader != nil else { return }
        let resumes = latestResumes
        guard renderedHeader?.resumes != resumes else { return }
        renderedHeader?.resumes = resumes
        var snapshot = dataSource.snapshot()
        guard snapshot.itemIdentifiers.contains(.header) else { return }
        snapshot.reconfigureItems([.header])
        UIView.performWithoutAnimation { dataSource.apply(snapshot, animatingDifferences: false) }
    }

    private func render(usesActionTransition: Bool = true, completion: (() -> Void)? = nil) {
        guard dataSource != nil else { return }
        let channel = viewModel?.channel ?? SubscriptionRow()
        let category = traitCollection.preferredContentSizeCategory
        let header = HeaderInputs(channel: channel, expanded: descriptionExpanded,
                                  subscription: subscriptionDisplay, loading: viewModel?.isLoading ?? false,
                                  category: category, resumes: latestResumes)
        let previousHeader = renderedHeader
        if previousHeader?.channel != channel || previousHeader?.category != category {
            compactBar.configure(channel: channel)
        }
        let html = channel.description ?? ""
        if descriptionHTML != html {
            descriptionHTML = html
            plainDescription = DisplayText.plainText(fromHTML: html)
        }
        updateBarMetrics()
        let waiting = viewModel.map { $0.episodes.isEmpty && $0.isLoading && $0.hasTitle } ?? false
        skeletonDelay.update(isLoading: waiting) { [weak self] in self?.render() }
        var snapshot = NSDiffableDataSourceSnapshot<Int, Item>()
        snapshot.appendSections([0, 1])
        snapshot.appendItems([.header, .tools], toSection: 0)
        let episodes = viewModel?.showEpisodes ?? []
        let factURLs = episodes.compactMap(\.enclosureUrl)
        if factURLs != factsURLs {
            factsURLs = factURLs
            binder?.refreshPlaylistMembership()
        }
        let ids = ListActionIdentity.ids(for: episodes.map(\.enclosureUrl))
        var rows: [(String, FeedEpisodeRow)] = []
        var occurrences: [FallbackKey: Int] = [:]
        for (index, episode) in episodes.enumerated() {
            let id: String
            if let actionID = ids[index] { id = actionID }
            else {
                let key = FallbackKey(title: episode.title, date: episode.pubDate, enclosure: episode.enclosureUrl)
                let occurrence = occurrences[key, default: 0]
                occurrences[key] = occurrence + 1
                if unidentifiedIDs[key, default: []].count <= occurrence {
                    unidentifiedIDs[key, default: []].append(UUID().uuidString)
                }
                id = unidentifiedIDs[key]![occurrence]
            }
            rows.append((id, episode))
        }
        if !rows.isEmpty {
            snapshot.appendItems(rows.map { .episode($0.0) }, toSection: 1)
            if viewModel?.fetchFailed == true {
                snapshot.appendItems([.state(.retryBanner)], toSection: 1)
            }
            if viewModel?.isLoadingMore == true {
                if loadMoreSkeletonDelay.update(isLoading: true, onDue: { [weak self] in
                    self?.render()
                }) {
                    snapshot.appendItems([.state(.skeleton(Self.loadMoreSkeletonIndex))], toSection: 1)
                }
            } else {
                loadMoreSkeletonDelay.cancel()
            }
        } else {
            let states: [StateKind]
            if let model = viewModel {
                switch ChannelBodyReducer.display(hasEpisodes: false, isLoading: model.isLoading,
                                                  hasTitle: model.hasTitle, skeletonDue: skeletonDelay.isDue) {
                case .skeleton: states = (0..<Self.skeletonRowCount).map { .skeleton($0) }
                case .blank: states = [model.hasTitle ? .waiting : .loading]
                case .empty, .rows:
                    if model.accessRestricted {
                        states = [.accessRestricted]
                    } else {
                        states = [model.fetchFailed ? .error : .empty]
                    }
                }
            } else { states = [.noChannel] }
            snapshot.appendItems(states.map { .state($0) }, toSection: 1)
        }
        let alternativeRows = orderedAlternatives(viewModel?.alternatives ?? [])
        let alternativeMap = Dictionary(uniqueKeysWithValues: alternativeRows)
        if !alternativeRows.isEmpty {
            snapshot.appendSections([2, 3])
            snapshot.appendItems([.alternativesHeader], toSection: 2)
            snapshot.appendItems(alternativeRows.map { .alternative($0.0) }, toSection: 3)
        }
        let oldSnapshot = dataSource.snapshot()
        let old = Set(oldSnapshot.itemIdentifiers)
        let newRows = Dictionary(uniqueKeysWithValues: rows)
        let newActionableIDs = Set(ids.compactMap { $0 })
        let reversed = viewModel?.isReversed ?? false
        let categoryChanged = previousHeader?.category != category
        let cardDefaultsChanged = previousHeader?.channel.title != channel.title
            || previousHeader?.channel.imageUrl != channel.imageUrl
        let changed = snapshot.itemIdentifiers.filter { item in
            guard old.contains(item) else { return false }
            switch item {
            case .header: return previousHeader != header
            case .tools: return renderedOrder != reversed || categoryChanged
            case .episode(let id):
                return episodesByID[id] != newRows[id] || categoryChanged || cardDefaultsChanged
                    || actionableIDs.contains(id) != newActionableIDs.contains(id)
            case .state: return categoryChanged
            case .alternativesHeader: return false
            case .alternative(let id):
                return renderedAlternativesByID[id] != alternativeMap[id] || categoryChanged
            }
        }
        snapshot.reconfigureItems(changed)
        renderedHeader = header
        renderedOrder = reversed
        let apply = {
            self.displayedEpisodes = rows.map(\.1)
            self.episodesByID = newRows
            self.actionableIDs = newActionableIDs
            self.alternativesByID = alternativeMap
            self.renderedAlternativesByID = alternativeMap
            self.dataSource.apply(snapshot, animatingDifferences: false, completion: completion)
        }
        if oldSnapshot.itemIdentifiers != snapshot.itemIdentifiers || !changed.isEmpty {
            if usesActionTransition { actionController.itemsDidChange(apply: apply) }
            else { UIView.performWithoutAnimation(apply) }
        } else { completion?() }
        renderPlayerBar()
        updateCompactBar()
    }

    /// Reconfigures the cards of these episodes (enclosure URLs); UIKit only
    /// touches cells that exist, so prefetched cells are refreshed too. A Show
    /// card keeps its height, and its configure re-applies the list-owned
    /// gap, so the open group needs no transition.
    private func reconfigureEpisodes(urls: Set<String>) {
        guard let dataSource, !urls.isEmpty else { return }
        refreshPrimaryTitle()
        var snapshot = dataSource.snapshot()
        let affected = snapshot.itemIdentifiers.filter { item in
            guard case .episode(let id) = item, let url = episodesByID[id]?.enclosureUrl else { return false }
            return urls.contains(url)
        }
        guard !affected.isEmpty else { return }
        snapshot.reconfigureItems(affected)
        UIView.performWithoutAnimation { dataSource.apply(snapshot, animatingDifferences: false) }
    }

    private func refreshVisibleCards() {
        guard let dataSource else { return }
        var snapshot = dataSource.snapshot()
        let visible = collectionView.indexPathsForVisibleItems.compactMap { dataSource.itemIdentifier(for: $0) }
            .filter { if case .episode = $0 { return true }; return false }
        guard !visible.isEmpty else { return }
        actionController.itemsDidChange {
            snapshot.reconfigureItems(visible)
            dataSource.apply(snapshot, animatingDifferences: false)
        }
    }

    private func renderPlayerBar() {
        MiniPlayerInsertion.apply(visible: context.playback.currentEpisode != nil, bar: playerBar,
                                  height: playerBarHeight, in: view,
                                  alongside: { [weak self] in self?.updateListBottomInset() })
    }

    private func updateListInsets() {
        let top = view.safeAreaInsets.top
        if collectionView.contentInset.top != top {
            let atTop = collectionView.contentOffset.y <= -collectionView.contentInset.top + 0.5
            collectionView.contentInset.top = top
            if atTop { collectionView.contentOffset.y = -top }
        }
        updateListBottomInset()
    }

    private func updateListBottomInset() {
        let clearance = context.playback.currentEpisode != nil
            ? PlayerBarView.barHeight + Spacing.xs + Spacing.pageH : Spacing.pageH
        let bottom = view.safeAreaInsets.bottom + clearance
        collectionView.contentInset.bottom = bottom + (actionController?.insetExtension ?? 0)
        collectionView.verticalScrollIndicatorInsets.bottom = bottom
    }

    /// Measure only when header inputs change, never in the scroll callback.
    private func updateBarMetrics() {
        let key = BarLayoutKey(width: collectionView.bounds.width, title: viewModel?.channel.title ?? "",
                               author: viewModel?.channel.author, category: traitCollection.preferredContentSizeCategory)
        if key != barLayoutKey {
            barLayoutKey = key
            headerSlots = ChannelHeaderLayout.measure(width: key.width, title: key.title, author: key.author, category: key.category)
        }
        guard let slots = headerSlots else { return }
        barGeometry = ChannelBarGeometry(safeAreaTop: view.safeAreaInsets.top, titleHeight: slots.titleHeight)
        if compactBarHeight.constant != barGeometry.bottom {
            compactBarHeight.constant = barGeometry.bottom
        }
        if collectionView.verticalScrollIndicatorInsets.top != barGeometry.bottom {
            collectionView.verticalScrollIndicatorInsets.top = barGeometry.bottom
        }
    }

    private func updateCompactBar() {
        guard let slots = headerSlots else { return }
        // Section zero begins at content y=0; its slots survive cell recycling.
        let offset = -collectionView.contentOffset.y
        let cover = slots.cover.offsetBy(dx: 0, dy: offset)
        let title = slots.titleBlock.offsetBy(dx: 0, dy: offset)
        compactBar.apply(barGeometry.placement(cover: cover, titleBlock: title), slots: slots)
    }

    private func configureActionController() {
        actionController = ListActionController(
            collectionView: collectionView,
            itemsProvider: { [weak self] id in
                guard let self, let episode = self.episodesByID[id] else { return [] }
                return self.binder?.groupItems(for: episode) ?? []
            },
            idAt: { [weak self] path in
                guard let self, case .episode(let id) = self.dataSource.itemIdentifier(for: path),
                      self.actionableIDs.contains(id) else { return nil }
                return id
            },
            indexPathFor: { [weak self] id in self?.dataSource.indexPath(for: .episode(id)) },
            safeArea: { [weak self] in self?.actionSafeLines() ?? (0, 0) }
        )
        actionController.flipIDAt = { [weak self] path in
            switch self?.dataSource.itemIdentifier(for: path) {
            case .header: return "header"
            case .tools: return "tools"
            default: return nil
            }
        }
        actionController.onMotionStateChange = { [weak self] _ in self?.compactBar.removeTranslation() }
        actionController.onFlip = { [weak self] id, delta in
            guard id == "header" else { return }
            self?.compactBar.animateTranslation(from: delta)
        }
        binder?.actionController = actionController
        actionController.onGroupUpdate = { [weak self] in self?.binder?.refreshGroup() }
    }

    private func actionSafeLines() -> (top: CGFloat, bottom: CGFloat) {
        let bottomY = playerBar.isHidden || playerBar.bounds.height < 1
            ? view.bounds.height - view.safeAreaInsets.bottom : playerBar.frame.minY
        var bottom = view.convert(CGPoint(x: 0, y: bottomY), to: collectionView).y - collectionView.bounds.minY
        if let shell = tabBarController as? MainTabBarController, let line = shell.bottomChromeTopY(in: collectionView) {
            bottom = min(bottom, line - collectionView.bounds.minY)
        }
        return (barGeometry.bottom, bottom - 52)
    }

    /// One tap changes order and releases the old group's anchor before sorting.
    func flipOrder() {
        guard let viewModel else { return }
        actionController.close(animated: false)
        viewModel.isReversed.toggle()
        render(usesActionTransition: false) { [weak self] in
            guard let self else { return }
            UIView.performWithoutAnimation {
                self.collectionView.layoutIfNeeded()
                guard let first = self.dataSource.snapshot().itemIdentifiers(inSection: 1).first,
                      case .episode = first, let path = self.dataSource.indexPath(for: first),
                      let frame = self.collectionView.layoutAttributesForItem(at: path)?.frame,
                      frame.minY - self.collectionView.contentOffset.y < self.barGeometry.bottom else { return }
                self.collectionView.setContentOffset(CGPoint(x: 0, y: frame.minY - self.barGeometry.bottom), animated: false)
                self.collectionView.layoutIfNeeded()
                // Newly visible cards settle their estimates after the first offset.
                if let settled = self.collectionView.layoutAttributesForItem(at: path)?.frame {
                    self.collectionView.setContentOffset(CGPoint(x: 0, y: settled.minY - self.barGeometry.bottom), animated: false)
                }
                self.updateCompactBar()
            }
        }
    }

    private func toggleDescription(expanded: Bool) {
        guard let path = dataSource.indexPath(for: .header),
              let cell = collectionView.cellForItem(at: path) as? ChannelHeaderCell else { return }
        let text = cell.descriptionText
        let oldHeight = text.layer.mask?.presentation()?.bounds.height ?? text.bounds.height
        let oldActionY = cell.actionRow.layer.presentation()?.frame.minY ?? cell.actionRow.frame.minY
        descriptionTransition += 1
        let generation = descriptionTransition
        let animated = !Motion.reduceMotion && view.window != nil
        actionController.itemsDidChange(preservingContentOffset: true) {
            self.descriptionExpanded = expanded
            self.renderedHeader?.expanded = expanded
            text.setExpanded(expanded, retainingFullText: animated && !expanded)
            var snapshot = self.dataSource.snapshot()
            snapshot.reconfigureItems([.header])
            self.dataSource.apply(snapshot, animatingDifferences: false)
            let invalidation = UICollectionViewLayoutInvalidationContext()
            invalidation.invalidateItems(at: [path])
            self.collectionView.collectionViewLayout.invalidateLayout(with: invalidation)
        }
        cell.layoutIfNeeded()
        text.layoutIfNeeded()
        guard animated else {
            text.layer.mask = nil
            text.finishTransition()
            UIAccessibility.post(notification: .layoutChanged, argument: text)
            return
        }
        let mask = CALayer()
        mask.backgroundColor = UIColor.black.cgColor
        mask.anchorPoint = .zero
        mask.position = .zero
        mask.bounds = CGRect(x: 0, y: 0, width: text.bounds.width, height: text.bounds.height)
        text.layer.mask?.removeAllAnimations()
        text.layer.mask = mask
        CATransaction.begin()
        CATransaction.setCompletionBlock { [weak self, weak text] in
            MainActor.assumeIsolated {
                guard self?.descriptionTransition == generation, let text, text.layer.mask === mask else { return }
                text.layer.mask = nil
                text.finishTransition()
                UIAccessibility.post(notification: .layoutChanged, argument: text)
            }
        }
        let reveal = CABasicAnimation(keyPath: "bounds.size.height")
        reveal.fromValue = oldHeight
        reveal.toValue = text.bounds.height
        reveal.duration = ListActionMotion.duration
        reveal.timingFunction = ListActionMotion.timingFunction
        mask.add(reveal, forKey: "description-height")
        let move = CABasicAnimation(keyPath: "position.y")
        move.isAdditive = true
        move.fromValue = oldActionY - cell.actionRow.frame.minY
        move.toValue = 0
        move.duration = ListActionMotion.duration
        move.timingFunction = ListActionMotion.timingFunction
        cell.actionRow.layer.add(move, forKey: ListActionMotion.translationKey)
        CATransaction.commit()
    }

    // MARK: - Actions

    /// The toast after following, only when it says more than the button:
    /// the newest episode was newly put into Inbox.
    nonisolated static func followToast(insertedLatest: Bool) -> String? {
        insertedLatest ? "Latest episode added to Inbox" : nil
    }

    private func showToast(_ text: String) {
        if let toastSink { toastSink(text); return }
        guard let window = view.window else { return }
        ToastPresenter.shared.show(text, in: window, duration: 2.5)
    }

    /// Subscribe applies immediately; unsubscribing asks first.
    func subscriptionTapped(_ sender: UIView) {
        guard let viewModel else { return }
        switch subscriptionDisplay {
        case .loading:
            return
        case .subscribe:
            Task {
                let inserted = await viewModel.subscribe()
                if let toast = Self.followToast(insertedLatest: inserted) { showToast(toast) }
            }
        case .unsubscribe:
            let alert = UIAlertController(
                title: "Unsubscribe from \(viewModel.channel.title ?? "this show")?",
                message: nil,
                preferredStyle: .actionSheet
            )
            alert.addAction(UIAlertAction(title: "Unsubscribe", style: .destructive) { _ in
                Task { await viewModel.unsubscribe() }
            })
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
            alert.popoverPresentationController?.sourceView = sender
            alert.popoverPresentationController?.sourceRect = sender.bounds
            present(alert, animated: true)
        }
    }

    /// Copy the RSS URL + 1 s toast (channel.dart:454-474).
    fileprivate func copyRSSTapped() {
        guard let viewModel else { return }
        UIPasteboard.general.string = viewModel.rssFeedURL
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        if let window = view.window {
            ToastPresenter.shared.show("Copied", in: window, duration: 1.0)
        }
    }

    /// Play episodes[0] — the un-reversed first episode; guarded against
    /// the empty list (the Dart `episodes[0]` crash, K4 family).
    fileprivate func latestEpisodeTapped() {
        guard let viewModel, !viewModel.isLoading, let first = viewModel.latestEpisode else { return }
        Task { [weak binder] in
            guard let row = await binder?.addToTop(first) else { return }
            await self.context.playback.playByEpisode(row)
        }
    }

    /// Presents the system share panel at once with "title\nurl": the
    /// prefetched short link when it has arrived, otherwise the long URL.
    func shareTapped(_ sender: UIView) {
        guard let viewModel, !shareInFlight, presentedViewController == nil else { return }
        let longURL: URL
        if SharePrivacyFilter.isPublicShareableURL(viewModel.rssFeedURL),
           let publicLongURL = URL(string: ShareURL.channel(rssFeedURL: viewModel.rssFeedURL)) {
            longURL = publicLongURL
        } else {
            longURL = SharePrivacyFilter.fallbackURL
        }
        let url = viewModel.shortShareURL ?? longURL
        let title = viewModel.channel.title ?? ""
        let text = "\(title)\n\(url.absoluteString)"
        lastSharedText = text
        let activity = UIActivityViewController(
            activityItems: [text],
            applicationActivities: nil
        )
        activity.modalPresentationStyle = .popover
        activity.popoverPresentationController?.sourceView = sender
        activity.popoverPresentationController?.sourceRect = sender.bounds
        shareInFlight = true
        activity.completionWithItemsHandler = { [weak self] _, _, _, _ in
            MainActor.assumeIsolated { self?.shareInFlight = false }
        }
        if let activityPresenter {
            activityPresenter(activity)
            return
        }
        present(activity, animated: true)
        if presentedViewController !== activity { shareInFlight = false }
    }
}


extension ChannelViewController: UICollectionViewDelegate {
    func collectionView(_ collectionView: UICollectionView, shouldHighlightItemAt indexPath: IndexPath) -> Bool {
        if case .alternative = dataSource.itemIdentifier(for: indexPath) { return true }
        return false
    }

    func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
        guard case .alternative(let feedURL) = dataSource.itemIdentifier(for: indexPath) else { return }
        collectionView.deselectItem(at: indexPath, animated: true)
        openAlternative(feedURL: feedURL)
    }

    func collectionView(_ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath],
                        point: CGPoint) -> UIContextMenuConfiguration? {
        guard let path = indexPaths.first, case .episode(let id) = dataSource.itemIdentifier(for: path),
              let episode = episodesByID[id], let binder else { return nil }
        return UIContextMenuConfiguration(actionProvider: { _ in binder.menu(for: episode) })
    }

    func collectionView(_ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        if cell is ChannelHeaderCell { compactBar.headerIsVisible = true }
    }

    func collectionView(_ collectionView: UICollectionView, didEndDisplaying cell: UICollectionViewCell, forItemAt indexPath: IndexPath) {
        if cell is ChannelHeaderCell { compactBar.headerIsVisible = false }
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        updateCompactBar()
        guard let model = viewModel,
              !model.isLoading,
              !model.isLoadingMore
        else { return }
        let top = -scrollView.adjustedContentInset.top
        let hasScrolled = scrollView.contentOffset.y > top + 1
        guard scrollView.contentSize.height > scrollView.bounds.height || hasScrolled else {
            return
        }
        let remaining = scrollView.contentSize.height
            - scrollView.contentOffset.y
            - scrollView.bounds.height
        if remaining < 300 {
            Task { await model.loadMoreIfNeeded() }
        }
    }
}

// MARK: - Subscribe toggle presentation

extension ChannelSubscriptionDisplay {

    /// plus = not following, checkmark = following; the loading state keeps
    /// the plus (dimmed and disabled by the button).
    var toggleIcon: UIImage {
        self == .unsubscribe ? AppIcons.subscribed : AppIcons.subscribe
    }

    /// Visible label; also the accessibility label. Following carries the
    /// selected trait. The loading title matches the not-following width.
    var followTitle: String {
        self == .unsubscribe ? "Following" : "Follow"
    }

    /// "Checking follow status" while the state is unknown keeps the loading
    /// state addressable for UI tests.
    var toggleAccessibilityLabel: String {
        switch self {
        case .loading: "Checking follow status"
        case .subscribe: "Follow"
        case .unsubscribe: "Following"
        }
    }
}
