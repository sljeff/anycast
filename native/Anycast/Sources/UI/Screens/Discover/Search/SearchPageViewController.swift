import UIKit
import AnycastKit

/// Compact Retry bar shown while already-loaded V2 rows stay visible after a
/// later-page or cursor-recovery failure.
@MainActor
final class SearchPageRetryBar: UIView {
    var onRetry: (() -> Void)?

    init(accessibilityIdentifier: String) {
        super.init(frame: .zero)
        backgroundColor = Theme.surface
        let label = UILabel()
        label.text = "Couldn’t update"
        label.font = TypographyV2.meta.font()
        label.textColor = Theme.onSurfaceVariant
        label.adjustsFontForContentSizeCategory = true
        let button = AnycastButton.make(.secondary, title: "Retry", image: AppIcons.retry)
        button.accessibilityIdentifier = accessibilityIdentifier
        button.addAction(UIAction { [weak self] _ in self?.onRetry?() }, for: .touchUpInside)
        let row = UIStackView(arrangedSubviews: [label, button])
        row.axis = .horizontal
        row.alignment = .center
        row.spacing = Spacing.sm
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Spacing.pageH),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Spacing.xs),
            row.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        self.accessibilityIdentifier = "search-update-failed"
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

/// The Search tab (lib/pages/discover.dart:104-313, 03 §2.6), its own tab at
/// the trailing end of the tab bar since 2026-10-21. Header: the "Search"
/// display title with Settings, then the Channels/Episodes tab strip over a
/// swipeable two-page body. The field follows the platform: on iOS 26 it is
/// the search tab's system field, at the bottom with the tab bar; iOS 18
/// keeps the Anycast field under the header. An empty query is the entry
/// state (recent searches and categories, no strip or results); submitting
/// runs a fresh search. A query is saved to Recent only once a segment
/// returns at least one row. Each segment is fetched the first time it is
/// shown in that search; a segment that already loaded (including zero
/// rows) is shown again with no skeleton and no request, and a segment that
/// failed is fetched again on the next visit. The Episodes page renders
/// covered episode cards whose list-owned group offers Play · Add · Details.
/// The mini player comes from the shell, as on every tab.
@MainActor
final class SearchPageViewController: UIViewController, UISearchBarDelegate {

    static let fieldPlaceholder = "Shows, episodes, and more"

    private let context: UIContext
    private var viewModel: SearchPageViewModel

    private let header = HeaderView()
    /// iOS 18 field under the header.
    private let searchField = UITextField()
    /// iOS 26 search-tab field (installed on `navigationItem`).
    private let searchController = UISearchController(searchResultsController: nil)
    private let recentStore: RecentSearchStore
    /// Recent searches and categories, shown while no results are.
    let entryPage: SearchEntryViewController
    /// One row for a pasted feed address, shown instead of the results.
    let feedAddressPage: SearchFeedAddressViewController
    private var entryFade: ScrollEdgeFade?
    private let tabStrip: ChipTabBarView
    private var didAttachStripEdge = false
    private var tabStripFade: ScrollEdgeFade?
    private var pagingContainer: DiscoverPagingContainer!
    private var channelsPage: SearchChannelsPageViewController
    private var episodesPage: SearchEpisodesPageViewController

    /// Guards double activation when a scrub is followed by its settle.
    private var lastActivatedTab = -1
    /// Transport for the next search. Production uses `context.api`. The
    /// debug testing extension, in this file, can replace it.
    private var fetchChannels: @Sendable (String) async throws -> [SubscriptionRow]
    private var fetchEpisodes: @Sendable (String) async throws -> [APIClient.EpisodeWithChannel]
    private var usesLegacySearchTransport = false
    #if DEBUG
    private var debugV2Channels: (@Sendable (String, String, String?) async throws -> SearchChannelsPage)?
    private var debugV2Episodes: (@Sendable (String, String, String?) async throws -> SearchEpisodesPage)?
    private var debugV1Channels: (@Sendable (String) async throws -> [SubscriptionRow])?
    private var debugV1Episodes: (@Sendable (String) async throws -> [APIClient.EpisodeWithChannel])?
    #endif
    private var countryObserver: NSObjectProtocol?
    private var recentObservation = ObservationLoop()
    private var keyboardObservers: [NSObjectProtocol] = []
    /// This search has already written its query to Recent.
    private var didRecordThisSearch = false
    /// Both-empty focus runs once per search. Switching back to the other
    /// segment keeps the sentence and leaves the keyboard down.
    private(set) var didOfferBothEmptyFocus = false
    #if DEBUG
    /// How many times this page has tried to focus the field for both-empty.
    /// Debug builds only; tests read it.
    private(set) var bothEmptyFocusCount = 0
    #endif

    // MARK: - Construction

    /// `loadCategories` defaults to the API's category names.
    init(
        context: UIContext,
        recentStore: RecentSearchStore = RecentSearchStore(),
        loadCategories: (() async throws -> [String])? = nil,
        feedAddressPage: SearchFeedAddressViewController? = nil
    ) {
        self.context = context
        self.feedAddressPage = feedAddressPage ?? SearchFeedAddressViewController(context: context)
        self.recentStore = recentStore
        let api = context.api
        self.fetchChannels = { try await api.searchChannels(keyword: $0) }
        self.fetchEpisodes = { try await api.searchEpisodes(keyword: $0) }
        self.viewModel = SearchPageViewModel(searchText: "", api: api)
        entryPage = SearchEntryViewController(
            store: recentStore,
            loadCategories: loadCategories ?? { try await api.listCategories().map(\.name) }
        )

        tabStrip = ChipTabBarView(titles: ["Channels", "Episodes"])
        channelsPage = SearchChannelsPageViewController(context: context, viewModel: viewModel)
        episodesPage = SearchEpisodesPageViewController(context: context, viewModel: viewModel)

        super.init(nibName: nil, bundle: nil)
        bindPages()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The iOS 26 search tab hosts the system field through its navigation
    /// item, so the page sits in a navigation controller whose bar stays
    /// hidden; iOS 18 hosts the page directly.
    static func makeTabRoot(context: UIContext) -> UIViewController {
        let page = SearchPageViewController(context: context)
        guard #available(iOS 26.0, *) else { return page }
        let navigation = UINavigationController(rootViewController: page)
        navigation.setNavigationBarHidden(true, animated: false)
        return navigation
    }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        #if DEBUG
        if E2ELaunch.isIsolated, e2eCaretTimer == nil {
            // The system caret blink is an infinite CAAnimation that makes
            // XCTest wait 60 s for idle after every action. Isolated acceptance
            // runs drop the caret view; normal debug and release keep it.
            e2eCaretTimer = Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { [weak self] _ in
                guard let self else { return }
                func strip(_ layer: CALayer) {
                    if layer.animation(forKey: "_uitcvba") != nil {
                        layer.removeAnimation(forKey: "_uitcvba")
                        (layer.delegate as? UIView)?.removeFromSuperview()
                    }
                    for sub in layer.sublayers ?? [] { strip(sub) }
                }
                strip(self.view.window?.layer ?? self.view.layer)
            }
        }
        #endif
        Theme.installPageBase(on: view)
        buildViewHierarchy()
        setResultsVisible(false)
        observeKeyboardFrame()
        countryObserver = NotificationCenter.default.addObserver(
            forName: SettingsCoordinator.countryCodeDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.viewModel.countryDidChange(
                    to: self.context.settingsBox.current.countryCode
                )
            }
        }
    }

    deinit {
        // Observer tokens are not Sendable; teardown is on the main thread.
        MainActor.assumeIsolated {
            for observer in keyboardObservers {
                NotificationCenter.default.removeObserver(observer)
            }
            if let countryObserver {
                NotificationCenter.default.removeObserver(countryObserver)
            }
        }
    }

    /// The chrome the entry list runs under: the header, plus the field on
    /// iOS 18 where it sits under the header.
    private var entryTopChrome: UIView {
        if #available(iOS 26.0, *) { return header }
        return searchField
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        clearEntryTop()
        feedAddressPage.topInset = entryTopChrome.frame.maxY
        relayFloatingSearchField()
    }

    /// The segment pages do not own the search field. Hand them the real one
    /// so clearance does not depend on finding it in the window.
    private func relayFloatingSearchField() {
        let field = activeSearchField
        channelsPage.setFloatingSearchField(field)
        episodesPage.setFloatingSearchField(field)
        channelsPage.refreshSearchFieldClearance()
        episodesPage.refreshSearchFieldClearance()
    }

    private func observeKeyboardFrame() {
        let names: [Notification.Name] = [
            UIResponder.keyboardWillShowNotification,
            UIResponder.keyboardWillChangeFrameNotification,
            UIResponder.keyboardDidShowNotification,
        ]
        for name in names {
            let token = NotificationCenter.default.addObserver(
                forName: name, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.keyboardFrameChanged()
                }
            }
            keyboardObservers.append(token)
        }
    }

    private func keyboardFrameChanged() {
        relayFloatingSearchField()
        view.setNeedsLayout()
        channelsPage.viewIfLoaded?.setNeedsLayout()
        episodesPage.viewIfLoaded?.setNeedsLayout()
    }

    private func clearEntryTop() {
        ScrollEdgeChrome.clearTop(of: entryPage.collectionView, to: entryTopChrome.frame.maxY)
    }

    /// Whether the results (strip and pages) replace the entry state.
    private(set) var isShowingResults = false
    /// Whether a pasted feed address replaces both.
    private(set) var isShowingFeedAddress = false

    /// Dismisses only the active search field for this submit: the iOS 18
    /// standalone field or the iOS 26 system search bar field. No window or
    /// navigation-stack endEditing, so immediate re-editing and input on a
    /// newly presented screen are never stolen.
    private func dismissSearchKeyboard() {
        activeSearchField.resignFirstResponder()
    }

    /// A pasted web address is read as a feed instead of searched.
    private func showFeedAddress(_ address: String) {
        setResultsVisible(false)
        isShowingFeedAddress = true
        entryPage.view.isHidden = true
        entryFade?.isHidden = true
        feedAddressPage.view.isHidden = false
        // Address lookups never write Recent Search history; also stop any
        // pending observation from a previous keyword result row change.
        didRecordThisSearch = true
        recentObservation = ObservationLoop()
        feedAddressPage.load(address: address)
    }

    private func setResultsVisible(_ visible: Bool) {
        isShowingFeedAddress = false
        feedAddressPage.view.isHidden = true
        isShowingResults = visible
        entryPage.view.isHidden = visible
        entryFade?.isHidden = visible
        if !visible { entryPage.reload() }
        setBottomEdgeScrollView(visible ? pagingContainer.selectedPageScrollView : entryPage.collectionView)
        tabStrip.isHidden = !visible
        tabStripFade?.isHidden = !visible
        pagingContainer.view.isHidden = !visible
    }

    /// Runs `text` as a new search: the view model's text is immutable, so
    /// both tabs get a fresh model and fresh pages. Recent is not written
    /// here; `recordRecentHitIfNeeded` writes it once a segment has rows.
    func search(_ text: String) {
        performSearch(text, channels: nil, episodes: nil)
        dismissSearchKeyboard()
    }

    /// `channels` and `episodes` override the transport for this search only.
    /// The debug testing extension in this file is the caller that passes a script.
    private func performSearch(
        _ text: String,
        channels: (@Sendable (String) async throws -> [SubscriptionRow])?,
        episodes: (@Sendable (String) async throws -> [APIClient.EpisodeWithChannel])?
    ) {
        let query = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return }
        activeSearchField.text = query
        // A web address or invalid website share link is not a keyword
        // search: open the feed-address page and leave Recent alone.
        switch FeedAddress.parseResult(query) {
        case .feedAddress(let address):
            showFeedAddress(address)
            return
        case .invalidShare(let raw):
            showFeedAddress(raw)
            return
        case .notAddress:
            break
        }

        if let channels, let episodes {
            viewModel = SearchPageViewModel(
                searchText: query,
                fetchChannels: channels,
                fetchEpisodes: episodes
            )
        } else {
            #if DEBUG
            if let v2Channels = debugV2Channels, let v2Episodes = debugV2Episodes {
                viewModel = SearchPageViewModel(
                    searchText: query,
                    country: context.settingsBox.current.countryCode,
                    channelsV2: v2Channels,
                    channelsV1: debugV1Channels ?? { _ in [] },
                    episodesV2: v2Episodes,
                    episodesV1: debugV1Episodes ?? { _ in [] }
                )
            } else if usesLegacySearchTransport {
                viewModel = SearchPageViewModel(
                    searchText: query,
                    fetchChannels: fetchChannels,
                    fetchEpisodes: fetchEpisodes
                )
            } else {
                viewModel = SearchPageViewModel(
                    searchText: query,
                    api: context.api,
                    country: context.settingsBox.current.countryCode
                )
            }
            #else
            viewModel = SearchPageViewModel(
                searchText: query,
                api: context.api,
                country: context.settingsBox.current.countryCode
            )
            #endif
        }
        channelsPage = SearchChannelsPageViewController(context: context, viewModel: viewModel)
        episodesPage = SearchEpisodesPageViewController(context: context, viewModel: viewModel)
        bindPages()
        pagingContainer.replace(channelsPage, at: 0)
        pagingContainer.replace(episodesPage, at: 1)
        pagingContainer.select(0, animated: false)
        tabStrip.select(0, animated: false)
        setResultsVisible(true)
        lastActivatedTab = -1
        didRecordThisSearch = false
        didOfferBothEmptyFocus = false
        #if DEBUG
        bothEmptyFocusCount = 0
        #endif
        watchForRecentHit()
        activateTabIfNeeded(0)
    }

    func searchBarSearchButtonClicked(_ searchBar: UISearchBar) {
        search(searchBar.text ?? "")
    }

    func searchBar(_ searchBar: UISearchBar, textDidChange searchText: String) {
        queryDidChange(searchText)
    }

    /// The search tab's Close button is the bar's cancel button. It discards
    /// the query: the system empties the field only after the controller has
    /// dismissed, with no `textDidChange`, so the entry state has to come back
    /// from here. (A tab switch does not dismiss the controller; the results
    /// stay with the text.)
    func searchBarCancelButtonClicked(_ searchBar: UISearchBar) {
        queryDidChange("")
    }

    /// Emptying the field brings the entry state back.
    private func queryDidChange(_ text: String) {
        guard isShowingResults || isShowingFeedAddress,
              text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        setResultsVisible(false)
    }

    /// Tab activation with the settle guard. The view model skips a segment
    /// that already loaded in this search, so a revisit does not refetch.
    private func activateTabIfNeeded(_ index: Int) {
        guard index != lastActivatedTab else { return }
        lastActivatedTab = index
        viewModel.activate(tab: index)
    }

    private func showSegment(_ index: Int) {
        tabStrip.select(index, animated: true)
        pagingContainer.select(index, animated: true)
        activateTabIfNeeded(index)
    }

    private func bindPages() {
        channelsPage.onSwitchTab = { [weak self] in self?.showSegment(1) }
        channelsPage.onRetry = { [weak self] in self?.viewModel.retry(tab: 0) }
        channelsPage.onPresentation = { [weak self] presentation in
            self?.notePresentation(presentation, segment: .channels, focus: self?.channelsPage.resultFocusTarget)
        }
        episodesPage.onSwitchTab = { [weak self] in self?.showSegment(0) }
        episodesPage.onRetry = { [weak self] in self?.viewModel.retry(tab: 1) }
        episodesPage.onPresentation = { [weak self] presentation in
            self?.notePresentation(presentation, segment: .episodes, focus: self?.episodesPage.resultFocusTarget)
        }
    }

    /// VoiceOver and keyboard handling for the segment that is actually showing.
    /// The off-screen segment updates its own sentence without moving focus.
    private func notePresentation(
        _ presentation: SearchResultPresentation?,
        segment: SearchResultSegment,
        focus: UIView?
    ) {
        let selected: SearchResultSegment = pagingContainer.selectedIndex == 0 ? .channels : .episodes
        guard segment == selected, let presentation else { return }
        switch presentation.action {
        case .focusSearchField:
            guard !didOfferBothEmptyFocus else { return }
            didOfferBothEmptyFocus = true
            #if DEBUG
            bothEmptyFocusCount += 1
            #endif
            // Announce before moving focus, or VoiceOver only speaks the field.
            // A main-actor task hops to the next turn without leaving the actor
            // (DispatchQueue.main is not MainActor-isolated).
            UIAccessibility.post(notification: .announcement, argument: presentation.spokenTitle)
            Task { @MainActor [weak self] in
                self?.focusSearchFieldSelectingQuery()
            }
        case .showOtherSegment, .retry:
            UIAccessibility.post(notification: .layoutChanged, argument: focus)
        }
    }

    #if DEBUG
    private var e2eCaretTimer: Timer?
    #endif

    private var activeSearchField: UITextField {
        if #available(iOS 26.0, *) {
            return searchController.searchBar.searchTextField
        }
        return searchField
    }

    /// Makes the field first responder and selects the query so the next
    /// keystroke replaces it.
    private func focusSearchFieldSelectingQuery() {
        let field = activeSearchField
        let select: @MainActor () -> Void = {
            field.selectAll(nil)
            if let range = field.textRange(from: field.beginningOfDocument, to: field.endOfDocument) {
                field.selectedTextRange = range
            }
        }
        if field.becomeFirstResponder() || field.isFirstResponder {
            select()
        }
        Task { @MainActor [weak field] in
            guard let field else { return }
            if !field.isFirstResponder { field.becomeFirstResponder() }
            field.selectAll(nil)
            if let range = field.textRange(from: field.beginningOfDocument, to: field.endOfDocument) {
                field.selectedTextRange = range
            }
        }
    }

    private func watchForRecentHit() {
        recentObservation = ObservationLoop()
        recentObservation.track(
            read: { [weak self] in
                guard let self else { return }
                _ = self.viewModel.channelsPhase
                _ = self.viewModel.episodesPhase
            },
            onChange: { [weak self] in self?.recordRecentHitIfNeeded() }
        )
    }

    private func recordRecentHitIfNeeded() {
        guard SearchRecentRule.shouldRecord(
            alreadyRecorded: didRecordThisSearch,
            channelsPhase: viewModel.channelsPhase,
            episodesPhase: viewModel.episodesPhase
        ) else { return }
        didRecordThisSearch = true
        recentStore.record(viewModel.searchText)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        episodesPage.refreshMembership()
        // iOS 26 activates the search tab's field itself.
        if #unavailable(iOS 26.0), !isShowingResults {
            searchField.becomeFirstResponder()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        // Leaving the tab dismisses only the active search control.
        dismissSearchKeyboard()
    }

    // MARK: - Build

    private func buildViewHierarchy() {
        header.configure(HeaderView.Configuration(title: "Search"))
        header.onSettings = { [weak self] in
            guard let self else { return }
            AppSheets.presentExpand(SettingsViewController(context: self.context), from: self.topMostPresented())
        }
        header.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(header)

        let stripTop: NSLayoutConstraint
        if #available(iOS 26.0, *) {
            searchController.obscuresBackgroundDuringPresentation = false
            searchController.searchBar.placeholder = Self.fieldPlaceholder
            searchController.searchBar.autocorrectionType = .no
            searchController.searchBar.autocapitalizationType = .none
            searchController.searchBar.delegate = self
            searchController.searchBar.searchTextField.accessibilityIdentifier = "search-page-field"
            // The system clear button is about 20×20. Replace it with the
            // shared 44 pt control (same glyph, larger hit area).
            searchController.searchBar.searchTextField.clearButtonMode = .whileEditing
            searchController.searchBar.searchTextField.installAnycastClearButton()
            navigationItem.searchController = searchController
            stripTop = tabStrip.topAnchor.constraint(equalTo: header.bottomAnchor, constant: Spacing.gap)
        } else {
            // clearButtonMode must be set before the style: the style
            // installs its right spacer only for `.never`.
            searchField.clearButtonMode = .whileEditing
            searchField.applyAnycastStyle(placeholder: Self.fieldPlaceholder, icon: AppIcons.search)
            searchField.returnKeyType = .search
            searchField.autocorrectionType = .no
            searchField.autocapitalizationType = .none
            searchField.accessibilityLabel = "Search"
            searchField.accessibilityIdentifier = "search-page-field"
            searchField.addAction(UIAction { [weak self] _ in
                self?.search(self?.searchField.text ?? "")
            }, for: .primaryActionTriggered)
            searchField.addAction(UIAction { [weak self] _ in
                self?.queryDidChange(self?.searchField.text ?? "")
            }, for: .editingChanged)
            searchField.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(searchField)
            NSLayoutConstraint.activate([
                searchField.topAnchor.constraint(equalTo: header.bottomAnchor, constant: Spacing.gap),
                searchField.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: Spacing.pageH),
                searchField.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -Spacing.pageH),
                searchField.heightAnchor.constraint(equalToConstant: 48),
            ])
            stripTop = tabStrip.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: Spacing.gap)
        }

        tabStrip.translatesAutoresizingMaskIntoConstraints = false
        tabStrip.onSelect = { [weak self] index in
            guard let self else { return }
            self.pagingContainer.select(index, animated: true)
            self.activateTabIfNeeded(index)
        }
        view.addSubview(tabStrip)

        pagingContainer = DiscoverPagingContainer(pageCount: 2)
        pagingContainer.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(pagingContainer)
        view.addSubview(pagingContainer.view)
        pagingContainer.didMove(toParent: self)
        pagingContainer.topChromeInset = ChipTabBarView.chipHeight
        pagingContainer.onSelectedPageScrollViewChange = { [weak self] in
            guard let self else { return }
            let list = self.pagingContainer.selectedPageScrollView
            if self.isShowingResults { self.setBottomEdgeScrollView(list) }
            guard let list else { return }
            if self.didAttachStripEdge {
                ScrollEdgeChrome.retarget(chrome: self.tabStrip, to: list, edge: .top)
            } else {
                self.didAttachStripEdge = true
                self.tabStripFade = ScrollEdgeChrome.attach(
                    chrome: self.tabStrip, to: list, edge: .top, in: self.view
                )
                self.tabStripFade?.isHidden = self.tabStrip.isHidden
            }
        }
        pagingContainer.install(channelsPage, at: 0)
        pagingContainer.install(episodesPage, at: 1)
        pagingContainer.onSwipeSelect = { [weak self] index in
            guard let self else { return }
            self.tabStrip.select(index, animated: true)
            self.activateTabIfNeeded(index)
        }
        // A drag toward the Episodes tab builds it mid-gesture (PageView);
        // the settle guard prevents the double refetch.
        pagingContainer.onScrub = { [weak self] index in
            self?.activateTabIfNeeded(index)
        }

        NSLayoutConstraint.activate([
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            header.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),

            stripTop,
            tabStrip.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tabStrip.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tabStrip.heightAnchor.constraint(equalToConstant: 44),

            pagingContainer.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            pagingContainer.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            // The lists run under the strip (content fades out behind it);
            // `topChromeInset` keeps the first row below it.
            pagingContainer.view.topAnchor.constraint(equalTo: tabStrip.topAnchor),
            pagingContainer.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        // The entry list runs under the top chrome and fades out behind it,
        // below the header and above the page base.
        entryPage.onSelect = { [weak self] query in self?.search(query) }
        // The list's safe-area share can arrive after the first layout.
        entryPage.onAdjustedInsetChange = { [weak self] in self?.clearEntryTop() }
        addChild(entryPage)
        entryPage.view.translatesAutoresizingMaskIntoConstraints = false
        view.insertSubview(entryPage.view, at: 0)
        entryPage.didMove(toParent: self)
        NSLayoutConstraint.activate([
            entryPage.view.topAnchor.constraint(equalTo: view.topAnchor),
            entryPage.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            entryPage.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            entryPage.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        addChild(feedAddressPage)
        feedAddressPage.view.translatesAutoresizingMaskIntoConstraints = false
        feedAddressPage.view.isHidden = true
        view.insertSubview(feedAddressPage.view, aboveSubview: entryPage.view)
        feedAddressPage.didMove(toParent: self)
        NSLayoutConstraint.activate([
            feedAddressPage.view.topAnchor.constraint(equalTo: view.topAnchor),
            feedAddressPage.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            feedAddressPage.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            feedAddressPage.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        let fade = ScrollEdgeChrome.attach(
            chrome: entryTopChrome, to: entryPage.collectionView, edge: .top, in: view,
            restingGap: Spacing.gap, reach: view.topAnchor
        )
        view.insertSubview(fade, aboveSubview: entryPage.view)
        entryFade = fade
        view.bringSubviewToFront(tabStrip)   // the pages now run under it
        // The fade attached while the pages installed, before the strip moved
        // up: keep it between the pages and the strip.
        if let tabStripFade { view.insertSubview(tabStripFade, belowSubview: tabStrip) }
    }
}

// MARK: - Channels page (discover.dart:169-203)

/// PodcastCard results; tap opens the Channel sheet.
@MainActor
final class SearchChannelsPageViewController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegate, ScrollEdgePage {

    var onSwitchTab: (() -> Void)?
    var onRetry: (() -> Void)?
    var onPresentation: ((SearchResultPresentation?) -> Void)?

    private let context: UIContext
    private let viewModel: SearchPageViewModel

    private let collectionView: UICollectionView
    private let statusView = SearchSegmentStatusView()
    private var statusTop: NSLayoutConstraint?
    private let observation = ObservationLoop()
    private var lastChannelSignature: [[String?]] = []
    /// The loading rule: skeleton rows only once the wait passes 300 ms.
    private let skeletonDelay = LoadingDelay()
    private(set) var showsSkeleton = false
    static let skeletonRowCount = 7
    private var renderedPresentation: SearchResultPresentation?
    private let updateBar = SearchPageRetryBar(accessibilityIdentifier: "search-channels-retry")
    private var updateBarTop: NSLayoutConstraint?
    private var retryBarShown = false
    private static let retryBarHeight: CGFloat = 48

    var resultFocusTarget: UIView { statusView.focusTarget }

    init(context: UIContext, viewModel: SearchPageViewModel) {
        self.context = context
        self.viewModel = viewModel
        // One grouped plate (discover.dart:187-195 insets: pageH 16 sides,
        // gap 12 top, pageBottomSafe 88 bottom).
        collectionView = UICollectionView(
            frame: .zero,
            collectionViewLayout: PodcastCardCell.makeGroupedLayout()
        )
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// The Episodes tab's stacked compact cards (discover.dart:222-228
    /// insets: pageH 16 sides, gap 12 top, pageBottomSafe 88 bottom).
    static func makeEpisodeListLayout(horizontalInset: CGFloat = 16) -> UICollectionViewCompositionalLayout {
        UICollectionViewCompositionalLayout { _, _ in
            let item = NSCollectionLayoutItem(
                layoutSize: NSCollectionLayoutSize(
                    widthDimension: .fractionalWidth(1),
                    heightDimension: .estimated(EpisodeCardCell.cardRowHeight)
                )
            )
            let group = NSCollectionLayoutGroup.horizontal(
                layoutSize: item.layoutSize, subitems: [item]
            )
            let section = NSCollectionLayoutSection(group: group)
            section.contentInsets = NSDirectionalEdgeInsets(
                top: 12, leading: horizontalInset, bottom: 88, trailing: horizontalInset
            )
            section.interGroupSpacing = EpisodeCardCell.spacing
            return section
        }
    }

    var edgeScrollView: UIScrollView { collectionView }
    var topChromeInset: CGFloat = 0 {
        didSet { applyTopInset() }
    }

    private func applyTopInset() {
        let wasAtTop = collectionView.contentOffset.y <= -collectionView.adjustedContentInset.top + 0.5
        collectionView.contentInset.top = topChromeInset + (retryBarShown ? Self.retryBarHeight : 0)
        statusTop?.constant = topChromeInset
        updateBarTop?.constant = topChromeInset
        if wasAtTop { collectionView.contentOffset.y = -collectionView.adjustedContentInset.top }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        Theme.installPageBase(on: view)
        build()
        observation.track(
            read: { [weak self] in
                guard let self else { return }
                _ = self.viewModel.channelsPhase
                _ = self.viewModel.episodesPhase
                _ = self.viewModel.channels
                _ = self.viewModel.channelsPageFailed
            },
            onChange: { [weak self] in self?.render() }
        )
        render()
    }

    func setFloatingSearchField(_ field: UIView?) {
        statusView.setFloatingSearchField(field)
    }

    func refreshSearchFieldClearance() {
        statusView.updateBottomClearance()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        statusView.updateBottomClearance()
    }

    private func build() {
        collectionView.backgroundColor = .clear
        collectionView.keyboardDismissMode = .interactive
        collectionView.accessibilityIdentifier = "search-channels-list"
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        collectionView.dataSource = self
        collectionView.delegate = self
        collectionView.register(
            PodcastCardCell.self, forCellWithReuseIdentifier: PodcastCardCell.reuseIdentifier
        )
        view.addSubview(collectionView)

        statusView.onAction = { [weak self] action in
            switch action {
            case .showOtherSegment: self?.onSwitchTab?()
            case .retry: self?.onRetry?()
            case .focusSearchField: break
            }
        }
        statusTop = statusView.install(in: view, topInset: topChromeInset)
        updateBar.onRetry = { [weak self] in self?.viewModel.retry(tab: 0) }
        updateBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(updateBar)
        let barTop = updateBar.topAnchor.constraint(equalTo: view.topAnchor, constant: topChromeInset)
        updateBarTop = barTop
        NSLayoutConstraint.activate([
            barTop,
            updateBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            updateBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            updateBar.heightAnchor.constraint(equalToConstant: Self.retryBarHeight),
        ])

        NSLayoutConstraint.activate([
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
    }

    private func render() {
        let skeleton = skeletonDelay.update(isLoading: viewModel.channelsPhase == .loading) { [weak self] in
            self?.render()
        }
        renderStatus(skeleton: skeleton)
        let showsRetry = viewModel.channelsPageFailed
        if showsRetry != retryBarShown {
            retryBarShown = showsRetry
            updateBar.isHidden = !showsRetry
            applyTopInset()
        }

        let signature = viewModel.channels.map { channel in
            [
                channel.rssFeedUrl, channel.title, channel.description, channel.imageUrl,
                channel.link, channel.categories, channel.author, channel.email,
            ]
        }
        let hadContent = !lastChannelSignature.isEmpty
        if signature != lastChannelSignature || skeleton != showsSkeleton {
            lastChannelSignature = signature
            showsSkeleton = skeleton
            UIView.performWithoutAnimation {
                collectionView.reloadData()
            }
            // The first result arrival rises in after the reload; later
            // reloads stay plain.
            if !hadContent && !signature.isEmpty, view.window != nil {
                let cards = collectionView.visibleCells.filter { $0 is PodcastCardCell }
                MotionArrival.reveal(in: collectionView, cells: cards, staggered: true)
            }
        }
    }

    private func renderStatus(skeleton: Bool) {
        let phase = viewModel.channelsPhase
        collectionView.isAccessibilityElement = skeleton
        collectionView.accessibilityLabel = skeleton
            ? SearchResultState.searchingAnnouncement(query: viewModel.searchText) : nil
        if phase != .loading {
            view.bringSubviewToFront(statusView)
        }
        if case .loaded = phase {
            collectionView.accessibilityElementsHidden = false
        } else {
            collectionView.accessibilityElementsHidden = true
        }
        let presentation = statusView.render(
            segment: .channels,
            query: viewModel.searchText,
            phase: phase,
            otherPhase: viewModel.episodesPhase
        )
        guard presentation != renderedPresentation else { return }
        renderedPresentation = presentation
        onPresentation?(presentation)
    }

    func collectionView(
        _ collectionView: UICollectionView, numberOfItemsInSection section: Int
    ) -> Int {
        showsSkeleton ? Self.skeletonRowCount : viewModel.channels.count
    }

    func collectionView(
        _ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath
    ) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(
            withReuseIdentifier: PodcastCardCell.reuseIdentifier, for: indexPath
        ) as! PodcastCardCell
        if showsSkeleton {
            cell.setPosition(isFirst: indexPath.item == 0, isLast: indexPath.item == Self.skeletonRowCount - 1)
            cell.configureSkeleton()
            return cell
        }
        if viewModel.channels.indices.contains(indexPath.item) {
            let channel = viewModel.channels[indexPath.item]
            cell.setPosition(
                isFirst: indexPath.item == 0, isLast: indexPath.item == viewModel.channels.count - 1
            )
            cell.configure(
                PodcastCardContent(
                    rssFeedURL: channel.rssFeedUrl ?? "",
                    title: channel.title ?? "",
                    description: channel.description ?? "",
                    imageURL: channel.imageUrl
                )
            )
            cell.contentView.accessibilityIdentifier = "search-channel-\(OpaqueIdentity.digest(channel.rssFeedUrl ?? ""))"
            cell.onTap = { [weak self] content in
                guard let self else { return }
                let seed = SubscriptionRow(
                    rssFeedUrl: content.rssFeedURL,
                    title: channel.title ?? content.title,
                    description: channel.description ?? content.description,
                    imageUrl: channel.imageUrl ?? content.imageURL,
                    link: channel.link,
                    categories: channel.categories,
                    author: channel.author,
                    email: channel.email
                )
                ChannelViewController.present(
                    from: self,
                    context: self.context,
                    rssFeedURL: content.rssFeedURL,
                    seed: seed
                )
            }
        }
        return cell
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !showsSkeleton, viewModel.channelsLoaded, !viewModel.channelsLoading,
              !viewModel.channelsPageFailed, !viewModel.channelsLoadingMore else { return }
        let top = -scrollView.adjustedContentInset.top
        let hasScrolled = scrollView.contentOffset.y > top + 1
        guard scrollView.contentSize.height > scrollView.bounds.height || hasScrolled else { return }
        let remaining = scrollView.contentSize.height - scrollView.contentOffset.y - scrollView.bounds.height
        if remaining < 300 {
            Task { [weak self] in await self?.viewModel.loadMoreIfNeeded(tab: 0) }
        }
    }
}

// MARK: - Episodes page (discover.dart:204-293)

/// Covered episode cards with the list-owned Play · Add · Details group.
@MainActor
final class SearchEpisodesPageViewController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegate, ScrollEdgePage {

    var onSwitchTab: (() -> Void)?
    var onRetry: (() -> Void)?
    var onPresentation: ((SearchResultPresentation?) -> Void)?

    private let context: UIContext
    private let viewModel: SearchPageViewModel

    private let collectionView: ListActionCollectionView
    private let statusView = SearchSegmentStatusView()
    private var statusTop: NSLayoutConstraint?
    /// Needs `self` as owner — created lazily (post-super.init).
    private lazy var binder = SearchEpisodeBinder(
        owner: self,
        context: context,
        htmlRenderer: HTMLContentRenderer()
    )
    private(set) var actionController: ListActionController!
    /// The results the collection view currently shows; the data source and
    /// the action controller's identity lookups read this, not the model.
    /// `actionIDs` holds their group ids — nil for a repeated enclosure
    /// URL, which gets no group of its own.
    private(set) var displayedEpisodes: [APIClient.EpisodeWithChannel] = []
    private var actionIDs: [String?] = []
    private let playbackObservation = ObservationLoop()
    private let modelObservation = ObservationLoop()
    private var lastEpisodeSignature: [APIClient.EpisodeWithChannel] = []
    private var lastEpisodeOrder: [String?] = []
    private var renderedPresentation: SearchResultPresentation?
    /// The loading rule: skeleton cards only once the wait passes 300 ms.
    private let skeletonDelay = LoadingDelay()
    private(set) var showsSkeleton = false
    static let skeletonRowCount = 6
    /// Set when a new result list replaces the old one; the entrance plays
    /// once it can (`CardEntranceAnimator`). Pagination is not a new list.
    private var needsEntrance = false
    private let updateBar = SearchPageRetryBar(accessibilityIdentifier: "search-episodes-retry")
    private var updateBarTop: NSLayoutConstraint?
    private var retryBarShown = false
    private static let retryBarHeight: CGFloat = 48

    init(context: UIContext, viewModel: SearchPageViewModel) {
        self.context = context
        self.viewModel = viewModel
        collectionView = ListActionCollectionView(
            frame: .zero,
            collectionViewLayout: SearchChannelsPageViewController.makeEpisodeListLayout()
        )
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var resultFocusTarget: UIView { statusView.focusTarget }

    var edgeScrollView: UIScrollView { collectionView }
    var topChromeInset: CGFloat = 0 {
        didSet { applyTopInset() }
    }

    private func applyTopInset() {
        let wasAtTop = collectionView.contentOffset.y <= -collectionView.adjustedContentInset.top + 0.5
        collectionView.contentInset.top = topChromeInset + (retryBarShown ? Self.retryBarHeight : 0)
        statusTop?.constant = topChromeInset
        updateBarTop?.constant = topChromeInset
        if wasAtTop { collectionView.contentOffset.y = -collectionView.adjustedContentInset.top }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        Theme.installPageBase(on: view)
        build()

        modelObservation.track(
            read: { [weak self] in
                guard let self else { return }
                _ = self.viewModel.channelsPhase
                _ = self.viewModel.episodesPhase
                _ = self.viewModel.episodes
                _ = self.viewModel.episodesPageFailed
            },
            onChange: { [weak self] in self?.render() }
        )
        playbackObservation.track(
            read: { [weak self] in
                guard let self else { return }
                _ = self.context.playback.currentEpisodeContent
                _ = self.context.playback.isPlaying
                _ = self.context.playback.isLoading
                _ = self.context.playback.queueEnclosureURLs
            },
            onChange: { [weak self] in
                guard let self else { return }
                self.binder.refreshPlaylistMembership(episodes: self.viewModel.episodes)
            }
        )
        render()
    }

    func setFloatingSearchField(_ field: UIView?) {
        statusView.setFloatingSearchField(field)
    }

    func refreshSearchFieldClearance() {
        statusView.updateBottomClearance()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        statusView.updateBottomClearance()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        refreshMembership()
        playEntranceIfNeeded()
    }

    func refreshMembership() {
        binder.refreshPlaylistMembership(episodes: viewModel.episodes)
    }

    private func build() {
        collectionView.backgroundColor = .clear
        collectionView.keyboardDismissMode = .interactive
        collectionView.accessibilityIdentifier = "search-episodes-list"
        collectionView.translatesAutoresizingMaskIntoConstraints = false
        collectionView.dataSource = self
        collectionView.delegate = self
        binder.register(in: collectionView)
        view.addSubview(collectionView)

        statusView.onAction = { [weak self] action in
            switch action {
            case .showOtherSegment: self?.onSwitchTab?()
            case .retry: self?.onRetry?()
            case .focusSearchField: break
            }
        }
        statusTop = statusView.install(in: view, topInset: topChromeInset)
        updateBar.onRetry = { [weak self] in self?.viewModel.retry(tab: 1) }
        updateBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(updateBar)
        let barTop = updateBar.topAnchor.constraint(equalTo: view.topAnchor, constant: topChromeInset)
        updateBarTop = barTop
        NSLayoutConstraint.activate([
            barTop,
            updateBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            updateBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            updateBar.heightAnchor.constraint(equalToConstant: Self.retryBarHeight),
        ])

        NSLayoutConstraint.activate([
            collectionView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            collectionView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            collectionView.topAnchor.constraint(equalTo: view.topAnchor),
            collectionView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])

        binder.onListContentChanged = { [weak self] in self?.refreshVisibleCards() }

        actionController = ListActionController(
            collectionView: collectionView,
            itemsProvider: { [weak self] id in
                guard let self, let item = self.displayedEpisodes.first(where: { $0.episode.enclosureUrl == id })
                else { return [] }
                return self.binder.groupItems(for: item)
            },
            idAt: { [weak self] path in
                guard let self, path.section == 0, self.actionIDs.indices.contains(path.item)
                else { return nil }
                return self.actionIDs[path.item]
            },
            indexPathFor: { [weak self] id in
                guard let index = self?.actionIDs.firstIndex(where: { $0 == id })
                else { return nil }
                return IndexPath(item: index, section: 0)
            },
            safeArea: { [weak self] in self?.actionSafeLines() ?? (0, 0) }
        )
        binder.actionController = actionController
        actionController.onGroupUpdate = { [weak self] in self?.binder.refreshGroup() }
    }

    /// Top: under the header chrome. Bottom: the shell's bottom chrome when
    /// in it, else the safe-area bottom — minus the 52 pt toast slot.
    private func actionSafeLines() -> (top: CGFloat, bottom: CGFloat) {
        var bottom = collectionView.bounds.height - collectionView.safeAreaInsets.bottom
        if let shell = tabBarController as? MainTabBarController,
           let line = shell.bottomChromeTopY(in: collectionView) {
            bottom = line - collectionView.bounds.minY
        }
        return (collectionView.adjustedContentInset.top, bottom - 52)
    }

    private func render() {
        let skeleton = skeletonDelay.update(isLoading: viewModel.episodesPhase == .loading) { [weak self] in
            self?.render()
        }
        renderStatus(skeleton: skeleton)
        let showsRetry = viewModel.episodesPageFailed
        if showsRetry != retryBarShown {
            retryBarShown = showsRetry
            updateBar.isHidden = !showsRetry
            applyTopInset()
        }

        let signature = viewModel.episodes
        if signature != lastEpisodeSignature || skeleton != showsSkeleton {
            let previousSignature = lastEpisodeSignature
            let previousOrder = lastEpisodeOrder
            lastEpisodeSignature = signature
            let currentOrder = signature.map(\.episode.enclosureUrl)
            lastEpisodeOrder = currentOrder
            // Skeleton cards are not episodes: nothing for the action
            // controller to find behind them.
            let episodes = skeleton ? [] : signature
            let ids = ListActionIdentity.ids(for: episodes.map(\.episode.enclosureUrl))
            let apply = {
                self.showsSkeleton = skeleton
                self.displayedEpisodes = episodes
                self.actionIDs = ids
                self.collectionView.reloadData()
            }
            var keptGroup = false
            if actionController.selectedID != nil {
                // The open group stays with its episode while the reload
                // still contains it, and closes when it does not.
                actionController.itemsDidChange(apply: apply)
                keptGroup = actionController.selectedID != nil
            } else {
                UIView.performWithoutAnimation(apply)
            }
            refreshMembership()
            // Only a replacement list enters; appending a page or refreshing
            // the same enclosure order in place keeps the existing cards.
            let appended = !previousSignature.isEmpty
                && signature.starts(with: previousSignature)
            let sameOrder = !previousOrder.isEmpty && previousOrder == currentOrder
            needsEntrance = !skeleton && !signature.isEmpty && !keptGroup
                && !appended && !sameOrder
            playEntranceIfNeeded()
        }
    }

    private func renderStatus(skeleton: Bool) {
        let phase = viewModel.episodesPhase
        collectionView.isAccessibilityElement = skeleton
        collectionView.accessibilityLabel = skeleton
            ? SearchResultState.searchingAnnouncement(query: viewModel.searchText) : nil
        if phase != .loading {
            view.bringSubviewToFront(statusView)
        }
        if case .loaded = phase {
            collectionView.accessibilityElementsHidden = false
        } else {
            collectionView.accessibilityElementsHidden = true
        }
        let presentation = statusView.render(
            segment: .episodes,
            query: viewModel.searchText,
            phase: phase,
            otherPhase: viewModel.channelsPhase
        )
        guard presentation != renderedPresentation else { return }
        renderedPresentation = presentation
        onPresentation?(presentation)
    }

    /// Plays the entrance right after the new results were applied. A page
    /// that is not in a window yet has no layout to animate, so that case is
    /// retried from `viewDidAppear`.
    private func playEntranceIfNeeded() {
        guard needsEntrance, view.window != nil else { return }
        needsEntrance = false
        CardEntranceAnimator.play(in: collectionView)
    }

    private func refreshVisibleCards() {
        for path in collectionView.indexPathsForVisibleItems {
            guard displayedEpisodes.indices.contains(path.item),
                  let cell = collectionView.cellForItem(at: path) as? EpisodeCardCell
            else { continue }
            binder.configure(
                cell: cell,
                item: displayedEpisodes[path.item],
                actionID: actionIDs.indices.contains(path.item) ? actionIDs[path.item] : nil,
                at: path,
                in: collectionView
            )
        }
    }

    func collectionView(
        _ collectionView: UICollectionView, numberOfItemsInSection section: Int
    ) -> Int {
        showsSkeleton ? Self.skeletonRowCount : displayedEpisodes.count
    }

    func collectionView(
        _ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath
    ) -> UICollectionViewCell {
        let cell = collectionView.dequeueReusableCell(
            withReuseIdentifier: EpisodeCardCell.reuseIdentifier, for: indexPath
        ) as! EpisodeCardCell
        if showsSkeleton {
            cell.configureSkeleton()
            return cell
        }
        if displayedEpisodes.indices.contains(indexPath.item) {
            binder.configure(
                cell: cell,
                item: displayedEpisodes[indexPath.item],
                actionID: actionIDs.indices.contains(indexPath.item) ? actionIDs[indexPath.item] : nil,
                at: indexPath,
                in: collectionView
            )
        }
        return cell
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !showsSkeleton, viewModel.episodesLoaded, !viewModel.episodesLoading,
              !viewModel.episodesPageFailed, !viewModel.episodesLoadingMore else { return }
        let top = -scrollView.adjustedContentInset.top
        let hasScrolled = scrollView.contentOffset.y > top + 1
        guard scrollView.contentSize.height > scrollView.bounds.height || hasScrolled else { return }
        let remaining = scrollView.contentSize.height - scrollView.contentOffset.y - scrollView.bounds.height
        if remaining < 300 {
            Task { [weak self] in await self?.viewModel.loadMoreIfNeeded(tab: 1) }
        }
    }
}

#if DEBUG
extension SearchPageViewController {

    /// Runs this search against a script instead of `context.api`.
    func search(
        _ text: String,
        channels: @escaping @Sendable (String) async throws -> [SubscriptionRow],
        episodes: @escaping @Sendable (String) async throws -> [APIClient.EpisodeWithChannel]
    ) {
        performSearch(text, channels: channels, episodes: episodes)
    }

    /// Replaces the transport used by later `search` calls.
    func setSearchTransport(
        channels: @escaping @Sendable (String) async throws -> [SubscriptionRow],
        episodes: @escaping @Sendable (String) async throws -> [APIClient.EpisodeWithChannel]
    ) {
        fetchChannels = channels
        fetchEpisodes = episodes
        usesLegacySearchTransport = true
        debugV2Channels = nil
        debugV2Episodes = nil
        debugV1Channels = nil
        debugV1Episodes = nil
    }

    func setV2SearchTransport(
        channelsV2: @escaping @Sendable (String, String, String?) async throws -> SearchChannelsPage,
        channelsV1: @escaping @Sendable (String) async throws -> [SubscriptionRow],
        episodesV2: @escaping @Sendable (String, String, String?) async throws -> SearchEpisodesPage,
        episodesV1: @escaping @Sendable (String) async throws -> [APIClient.EpisodeWithChannel]
    ) {
        debugV2Channels = channelsV2
        debugV2Episodes = episodesV2
        debugV1Channels = channelsV1
        debugV1Episodes = episodesV1
        usesLegacySearchTransport = false
    }

    var searchViewModelForTests: SearchPageViewModel { viewModel }

    var searchFieldForTests: UITextField { activeSearchField }

    var segmentPhases: (channels: SearchListPhase, episodes: SearchListPhase) {
        (viewModel.channelsPhase, viewModel.episodesPhase)
    }

    /// Selects a segment the way the tab strip does.
    func selectSegmentForTests(_ index: Int) {
        showSegment(index)
    }
}
#endif
