import UIKit
import AnycastKit

/// The in-channel search sheet (lib/pages/channel.dart:750-895, 03 §1.3
/// row 8): a nested expand sheet over the Channel sheet listing the
/// channel's episodes filtered live by its own search field (`contains` over
/// titles, in-memory — channel.dart:781-785). It hosts
/// `PlayerBar(bottomSafe: true)` (channel.dart:767).
@MainActor
final class ChannelSearchViewController: UIViewController {

    private let context: UIContext
    private var query: String
    private let searchField = UITextField()
    private var viewModel: ChannelViewModel?
    private var searchLoadTask: Task<Void, Never>?

    private let collectionView: ListActionCollectionView
    private let playerBar: PlayerBarView
    private let playerBarHeight: NSLayoutConstraint
    private let noResultsLabel = UILabel()
    private var noResultsCenterY: NSLayoutConstraint!

    private var binder: ChannelEpisodeListBinder?
    /// The list-owned Play · Add · Details group, as on the Channel page.
    private(set) var actionController: ListActionController!
    /// The filtered rows the collection view currently shows (see
    /// ChannelViewController.displayedEpisodes), plus their action-group
    /// ids — nil for a repeated enclosure URL, which gets no group.
    private(set) var displayedEpisodes: [FeedEpisodeRow] = []
    private var actionIDs: [String?] = []
    private let htmlRenderer = HTMLContentRenderer()

    private let modelObservation = ObservationLoop()
    private let playbackObservation = ObservationLoop()
    private var lastFilteredSignature: [String?] = []

    // MARK: - Construction (presenters keep the `init(context:)` name)

    init(context: UIContext) {
        self.context = context
        self.query = ""
        (collectionView, playerBar, playerBarHeight) = Self.makeCoreViews(context: context)
        super.init(nibName: nil, bundle: nil)
    }

    init(context: UIContext, rssFeedURL: String, searchText: String) {
        self.context = context
        self.query = searchText
        (collectionView, playerBar, playerBarHeight) = Self.makeCoreViews(context: context)
        configuredRSSFeedURL = rssFeedURL
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit {
        searchLoadTask?.cancel()
        if let viewModel {
            MainActor.assumeIsolated { viewModel.endSearch() }
        }
    }

    private var configuredRSSFeedURL: String?

    /// Present factory (channel.dart:682-690 — the nested sheet).
    static func present(
        from presenter: UIViewController,
        context: UIContext,
        rssFeedURL: String,
        searchText: String
    ) {
        let controller = ChannelSearchViewController(
            context: context, rssFeedURL: rssFeedURL, searchText: searchText
        )
        AppSheets.presentExpand(controller, from: presenter)
    }

    private static func makeCoreViews(context: UIContext) -> (ListActionCollectionView, PlayerBarView, NSLayoutConstraint) {
        let layout = UICollectionViewCompositionalLayout { _, _ in
            let item = NSCollectionLayoutItem(
                layoutSize: NSCollectionLayoutSize(
                    widthDimension: .fractionalWidth(1),
                    heightDimension: .estimated(EpisodeCardCell.showRowHeight)
                )
            )
            let group = NSCollectionLayoutGroup.horizontal(
                layoutSize: item.layoutSize, subitems: [item]
            )
            let section = NSCollectionLayoutSection(group: group)
            section.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 16, bottom: 88, trailing: 16)
            section.interGroupSpacing = EpisodeCardCell.spacing
            return section
        }
        let collectionView = ListActionCollectionView(frame: .zero, collectionViewLayout: layout)
        collectionView.backgroundColor = .clear
        collectionView.contentInsetAdjustmentBehavior = .never
        collectionView.keyboardDismissMode = .interactive
        collectionView.translatesAutoresizingMaskIntoConstraints = false

        let playerBar = context.makePlayerBar(style: .capsule)
        playerBar.translatesAutoresizingMaskIntoConstraints = false
        let height = playerBar.heightAnchor.constraint(equalToConstant: 58)
        return (collectionView, playerBar, height)
    }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        Theme.installPageBase(on: view)
        sheetPresentationController?.prefersGrabberVisible = true

        buildViewHierarchy()
        resolveViewModel()
        configureActionController()

        modelObservation.track(
            read: { [weak self] in
                guard let self, let viewModel = self.viewModel else { return }
                _ = viewModel.channel
                _ = viewModel.episodes
                _ = viewModel.isLoading
                _ = viewModel.isReversed
                _ = viewModel.isLoadingMore
                _ = viewModel.searchResultsActive
                _ = viewModel.searchResultEpisodes
            },
            onChange: { [weak self] in self?.render() }
        )
        playbackObservation.track(
            read: { [weak self] in
                guard let self else { return }
                _ = self.context.playback.currentEpisodeContent
            },
            onChange: { [weak self] in self?.renderPlayerBar() }
        )
        // ObservationLoop never fires for an unchanged read: a cached
        // (K34) view model with no subsequent mutation would leave the
        // first frame unrendered — no "No results" label and a stale
        // player bar. Draw once here; the loops keep it live afterwards.
        render()
        renderPlayerBar()
        startSearchLoad()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        endSearchPresentation()
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        endSearchPresentation()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        binder?.refreshPlaylistMembership()
        // Opened without a query: go straight to typing.
        if query.isEmpty { searchField.becomeFirstResponder() }
        startSearchLoad()
    }

    /// Search display state is owned by this screen; the shared Channel
    /// view model keeps only its background fill task separate. Releasing
    /// the display state lets Oldest/Newest page loading resume immediately
    /// when the screen closes.
    private func startSearchLoad() {
        guard let viewModel else { return }
        if let searchLoadTask, !searchLoadTask.isCancelled { return }
        searchLoadTask = Task { [weak viewModel] in
            await viewModel?.loadAllNewestForSearch()
        }
    }

    private func endSearchPresentation() {
        searchLoadTask?.cancel()
        searchLoadTask = nil
        viewModel?.endSearch()
    }

    private func buildViewHierarchy() {
        // clearButtonMode must be set first: the style only installs the
        // right spacer when it is .never.
        searchField.clearButtonMode = .whileEditing
        searchField.applyAnycastStyle(placeholder: "Search episodes", icon: AppIcons.search)
        // A capsule like the Search tab's field (height Spacing.xxl).
        searchField.layer.cornerRadius = Spacing.xxl / 2
        searchField.returnKeyType = .search
        searchField.autocorrectionType = .no
        searchField.text = query
        searchField.accessibilityLabel = "Search episodes"
        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.addTarget(self, action: #selector(queryChanged), for: .editingChanged)
        searchField.addAction(
            UIAction { [weak self] _ in self?.searchField.resignFirstResponder() },
            for: .primaryActionTriggered
        )
        view.addSubview(searchField)

        noResultsLabel.text = Self.noResultsText(for: query)
        noResultsLabel.font = TypographyV2.meta.font()
        noResultsLabel.adjustsFontForContentSizeCategory = true
        noResultsLabel.textColor = Theme.onSurfaceVariant
        noResultsLabel.textAlignment = .center
        noResultsLabel.numberOfLines = 0
        noResultsLabel.isHidden = true
        noResultsLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(noResultsLabel)
        noResultsCenterY = noResultsLabel.centerYAnchor.constraint(
            equalTo: collectionView.centerYAnchor, constant: 60
        )

        view.addSubview(collectionView)
        view.addSubview(playerBar)

        // Scrim behind the capsule so rows are not hard-cut by it (G-7).
        let bottomFade = ScrollEdgeFade(edge: .bottom)
        view.insertSubview(bottomFade, belowSubview: playerBar)

        NSLayoutConstraint.activate([
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            // Runs under the search field (and the sheet's top edge); the top
            // inset set in `viewDidLayoutSubviews` keeps the first row where
            // it sat below the field.
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            // Runs under the floating capsule; the section's 88 pt bottom
            // inset (plus the safe-area content inset) clears it.
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            // Below the system grabber.
            searchField.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 20),
            searchField.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: Spacing.pageH),
            searchField.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -Spacing.pageH),
            searchField.heightAnchor.constraint(equalToConstant: Spacing.xxl),

            playerBar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: Spacing.pageH),
            playerBar.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -Spacing.pageH),
            playerBar.bottomAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -Spacing.xs
            ),
            playerBarHeight,

            bottomFade.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            bottomFade.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            bottomFade.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            bottomFade.topAnchor.constraint(
                equalTo: playerBar.topAnchor, constant: -ScrollEdgeFade.fadeLength
            ),

            noResultsLabel.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            noResultsLabel.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: Spacing.pageH),
            noResultsLabel.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -Spacing.pageH),
            noResultsCenterY,
        ])

        ScrollEdgeChrome.attachTopBand(
            to: collectionView, in: view, below: searchField.bottomAnchor, restingGap: Spacing.md
        )
        view.bringSubviewToFront(searchField)

        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(EpisodeCardCell.self, forCellWithReuseIdentifier: EpisodeCardCell.reuseIdentifier)
    }

    /// Reuses the Channel view model from the session store (K34) — the
    /// Dart ChannelSearch reads the SAME ChannelController by tag.
    private func resolveViewModel() {
        guard let rssFeedURL = configuredRSSFeedURL ?? context.playback.currentEpisode?.rssFeedUrl,
              !rssFeedURL.isEmpty
        else { return }
        let entry = ChannelSessionStore.shared.entry(context: context, rssFeedURL: rssFeedURL, seed: nil)
        viewModel = entry.model
        let binder = ChannelEpisodeListBinder(
            owner: self,
            context: context,
            viewModel: entry.model,
            htmlRenderer: htmlRenderer
        )
        binder.onListContentChanged = { [weak self] in self?.refreshVisibleCards() }
        binder.startObservingPlayback()
        self.binder = binder
    }

    private var filteredEpisodes: [FeedEpisodeRow] {
        guard let viewModel else { return [] }
        return ChannelSearchFilter.apply(query, to: viewModel.searchEpisodes)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let top = searchField.frame.maxY + Spacing.md
        if collectionView.contentInset.top != top {
            let wasAtTop = collectionView.contentOffset.y <= -collectionView.contentInset.top + 0.5
            collectionView.contentInset.top = top
            collectionView.verticalScrollIndicatorInsets.top = top
            noResultsCenterY.constant = 60 + top / 2   // centered in the room below the field
            if wasAtTop { collectionView.contentOffset.y = -top }
        }
    }

    /// The collection view ignores automatic inset adjustment, so the home
    /// indicator clearance is applied by hand.
    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        // Keep the action controller's own extension on top of the base.
        collectionView.contentInset.bottom = view.safeAreaInsets.bottom + (actionController?.insetExtension ?? 0)
        collectionView.verticalScrollIndicatorInsets.bottom = view.safeAreaInsets.bottom
    }

    // MARK: - List-owned action group

    private func configureActionController() {
        actionController = ListActionController(
            collectionView: collectionView,
            itemsProvider: { [weak self] id in
                guard let self, let binder = self.binder,
                      let episode = self.displayedEpisodes.first(where: { $0.enclosureUrl == id }) else { return [] }
                return binder.groupItems(for: episode)
            },
            idAt: { [weak self] path in
                guard let self, path.section == 0, self.actionIDs.indices.contains(path.item) else { return nil }
                return self.actionIDs[path.item]
            },
            indexPathFor: { [weak self] id in
                guard let index = self?.actionIDs.firstIndex(where: { $0 == id }) else { return nil }
                return IndexPath(item: index, section: 0)
            },
            safeArea: { [weak self] in self?.actionSafeLines() ?? (0, 0) }
        )
        binder?.actionController = actionController
        actionController.onGroupUpdate = { [weak self] in self?.binder?.refreshGroup() }
    }

    /// Top: below the search field (the list's top inset). Bottom: the
    /// floating capsule's top when it shows, else the safe-area bottom —
    /// minus the 52 pt toast slot.
    private func actionSafeLines() -> (top: CGFloat, bottom: CGFloat) {
        let bottomY = playerBar.isHidden || playerBar.bounds.height < 1
            ? view.bounds.height - view.safeAreaInsets.bottom
            : playerBar.frame.minY
        let bottom = view.convert(CGPoint(x: 0, y: bottomY), to: collectionView).y - collectionView.bounds.minY
        return (collectionView.adjustedContentInset.top, bottom - 52)
    }

    @objc private func queryChanged() {
        query = searchField.text ?? ""
        render()
    }

    // MARK: - Rendering

    private func render() {
        let filtered = filteredEpisodes
        let signature = filtered.map(\.enclosureUrl)
        if signature != lastFilteredSignature {
            lastFilteredSignature = signature
            let ids = ListActionIdentity.ids(for: filtered.map(\.enclosureUrl))
            let apply = {
                self.displayedEpisodes = filtered
                self.actionIDs = ids
                self.collectionView.reloadData()
            }
            if let actionController, actionController.selectedID != nil {
                // The group stays with its episode while it still matches
                // the query and closes once it is filtered out.
                actionController.itemsDidChange(apply: apply)
            } else {
                UIView.performWithoutAnimation(apply)
            }
            refreshVisibleCards()
        }
        noResultsLabel.text = Self.noResultsText(for: query)
        noResultsLabel.isHidden = !filtered.isEmpty
        renderPlayerBar()
    }

    /// "No episodes for “x”" (curly quotes); no query, no quote.
    static func noResultsText(for query: String) -> String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "No episodes." : "No episodes for \u{201C}\(trimmed)\u{201D}"
    }

    private func renderPlayerBar() {
        let visible = context.playback.currentEpisode != nil
        MiniPlayerInsertion.apply(visible: visible, bar: playerBar, height: playerBarHeight, in: view)
    }

    private func refreshVisibleCards() {
        for path in collectionView.indexPathsForVisibleItems {
            guard displayedEpisodes.indices.contains(path.item),
                  let cell = collectionView.cellForItem(at: path) as? EpisodeCardCell
            else { continue }
            binder?.configure(
                cell: cell,
                episode: displayedEpisodes[path.item],
                actionID: actionIDs.indices.contains(path.item) ? actionIDs[path.item] : nil,
                at: path,
                in: collectionView
            )
        }
    }
}

// MARK: - UICollectionViewDataSource / Delegate

extension ChannelSearchViewController: UICollectionViewDataSource, UICollectionViewDelegate {

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        displayedEpisodes.count
    }

    func collectionView(
        _ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath
    ) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(
            withReuseIdentifier: EpisodeCardCell.reuseIdentifier, for: indexPath
        ) as! EpisodeCardCell
        if displayedEpisodes.indices.contains(indexPath.item) {
            binder?.configure(
                cell: cell,
                episode: displayedEpisodes[indexPath.item],
                actionID: actionIDs.indices.contains(indexPath.item) ? actionIDs[indexPath.item] : nil,
                at: indexPath,
                in: collectionView
            )
        }
        return cell
    }
}
