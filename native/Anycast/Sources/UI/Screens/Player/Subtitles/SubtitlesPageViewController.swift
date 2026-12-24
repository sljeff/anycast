import UIKit
import AnycastKit

/// Player page 2 (PlayerAI/Subtitles, 03 §2.10) in the Anycast 2.0
/// transcript form (option A): a left-aligned header — the 44 pt episode
/// cover beside "Transcript" over the episode title, with ••• and Ask AI at
/// its trailing side — then the transcript
/// lines, ONE status capsule slot (following / back to now / jump undo /
/// generation and translation states), and the shared scrubber + transport
/// with speed and sleep flanking it (as on the main page), above the page
/// selector.
///
/// Row state is derived from the poll controllers plus async row fetches;
/// polling cadence, K27 error policy and the K9 5-strike rule all live in
/// AnycastKit — this controller only observes and renders
/// (TranscriptStateReducer is the pure mapping).
final class SubtitlesPageViewController: UIViewController {

    private let context: UIContext

    private enum Layout {
        static let headerArtwork: CGFloat = 44
        static let headerArtworkRadius: CGFloat = 14
        static let findBarMinHeight: CGFloat = AnycastIconButton.standardDiameter
        static let findLeadingWidth: CGFloat = 40
        static let findVerticalInset: CGFloat = 8
        /// Gap between the lyrics and the status capsule slot.
        static let lyricsToCapsule: CGFloat = Spacing.md
    }

    private struct PendingBrowseLaunch {
        var enclosureURL: String
        var targetMilliseconds: Int?
        var highlightQuery: String?
        var didApplyQuery: Bool = false
    }

    struct MomentSource: Equatable {
        var enclosureURL: String
        var rssFeedURL: String?
        var episodeTitle: String
        var showTitle: String
        var artworkURL: String?
    }

    /// Display preference for the transcript lines: rendered, searched and
    /// copied through this value, persisted across page visits.
    private let displayStore: TranscriptDisplayPreferencesStore
    private var display: TranscriptDisplayPreferences

    // MARK: Chrome

    private let headerArtwork = UIImageView()
    private var headerArtworkURL: String?
    private let headerTitleLabel = UILabel()
    private let titleLabel = UILabel()
    private let findBar = UIView()
    private let findField = UITextField()
    private let findTrailingButton = UIButton(type: .system)
    private let contentHost = UIView()
    private let capsule = TranscriptStatusCapsuleView()
    /// Ask / Play / Keep / Copy / Share for the selected line; sits on the
    /// lyrics area's bottom edge, above the capsule and transport.
    private let selectionStrip = TranscriptSelectionStrip()
    private lazy var transport = PlayerTransportView(context: context)
    /// Speed + sleep: the same buttons, menus and rendering as the main page.
    private lazy var speedSleep = PlayerSpeedSleepControls(context: context)
    private let moreButton = AnycastIconButton(
        style: .tonal, icon: AppIcons.more, accessibilityLabel: "More transcript actions", glyphSize: 20
    )
    private let askAIButton = AnycastIconButton(
        style: .tonal, icon: AppIcons.aiChat, accessibilityLabel: "Ask AI", glyphSize: 20
    )

    // MARK: Observed state

    /// Set when Read transcript / Ask AI opened this page for an episode
    /// that is not the one playing. Playback is left alone until the user
    /// taps play here.
    private var pinnedTranscript: TranscriptBrowseTarget?
    private var adoptPinned: ((Int?) async -> Bool)?
    private var isRestoringCrossEpisodeUndo = false
    /// Carries initial target timestamp + highlight query from `pinTranscript`
    /// across async transcript/translation row fetches, including when the
    /// browsed episode is already the current item.
    private var pendingBrowseLaunch: PendingBrowseLaunch?
    private(set) var findState = TranscriptFindState()
    private var loadedURL: String?
    private var rowPhase: TranscriptRowPhase = .fetching
    private var subtitleRow: SubtitleRow?
    /// Gzipped V2 word-level payload when `subtitleRow?.granularity == "word"`.
    private var wordPayload: V2TranscriptPayload?
    private var currentTimeMap = AudioTimeMap.identity
    private var baseLines: [LyricLine] = []
    private var alignmentRequest: AudioAlignmentStore.Request?
    private var isSubtitlesVisible = false
    private var alignmentTask: Task<Void, Never>?
    private var translationRowPhase: TranslationRowPhase = .idle
    private var translationRow: TranslationRow?
    /// Previous translation poll status for the shown URL (transition detection).
    private var lastTranslationStatus: String?
    private var renderedState: TranscriptVisualState?
    /// The signed-in account's transcript allowance, read while the page
    /// offers to generate so the prompt can say how many are left.
    private var allowance: TranscriptAllowance?
    private var allowanceTask: Task<Void, Never>?

    // MARK: Ready-state views (kept alive across state swaps so scroll and
    // follow position survive)

    private let lyricsView = LyricsView()
    /// The last tap-jump, until the undo capsule times out or is used.
    private let jumpUndo = PlaybackJumpUndo()

    private let stateLoop = ObservationLoop()
    private let progressLoop = ObservationLoop()
    private var languageObserver: NSObjectProtocol?
    private var momentsObserver: NSObjectProtocol?
    private nonisolated(unsafe) var uidObserverToken: UUID?
    private var activeShareController: UIActivityViewController?
    private var activeShareSession: MomentsWriteSession?
    private var activeMomentChooserAlert: UIAlertController?
    /// Where kept moments live; inject the shared app `MomentsWriteQueue`
    /// alongside a custom repository so writes serialize on one queue. Setting
    /// only a custom repository re-pairs the queue so reads/writes never point
    /// at different databases.
    var momentRepository: MomentRepository {
        didSet {
            guard momentWriteQueue.repository.database !== momentRepository.database else { return }
            momentWriteQueue = MomentsWriteQueue(
                repository: momentRepository,
                auth: context.auth,
                importGate: context.momentsImportGate
            )
        }
    }
    var momentWriteQueue: MomentsWriteQueue
    private var keptMoments: [Moment] = []
    private var keptMomentsScope: String = ""
    private var keptMomentsSession: MomentsWriteSession

    #if DEBUG
    private var demoMode = false
    private var demoTimer: Timer?
    private var demoPositionMilliseconds = 0
    #endif

    init(
        context: UIContext,
        displayStore: TranscriptDisplayPreferencesStore = TranscriptDisplayPreferencesStore(),
        momentRepository: MomentRepository? = nil,
        momentWriteQueue: MomentsWriteQueue? = nil
    ) {
        self.context = context
        let resolvedRepo = momentRepository ?? context.momentRepository
        if let momentWriteQueue {
            self.momentWriteQueue = momentWriteQueue
            if let momentRepository, momentRepository.database === momentWriteQueue.repository.database {
                self.momentRepository = momentRepository
            } else {
                self.momentRepository = momentWriteQueue.repository
            }
        } else {
            self.momentRepository = resolvedRepo
            if resolvedRepo.database === context.momentRepository.database {
                self.momentWriteQueue = context.momentsWriteQueue
            } else {
                self.momentWriteQueue = MomentsWriteQueue(
                    repository: resolvedRepo,
                    auth: context.auth,
                    importGate: context.momentsImportGate
                )
            }
        }
        self.keptMomentsSession = self.momentWriteQueue.currentSession()
        self.keptMomentsScope = self.keptMomentsSession.ownerScope
        self.displayStore = displayStore
        self.display = displayStore.load()
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: - Lifecycle

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        isSubtitlesVisible = true
        updateAlignment()
        speedSleep.pageWillAppear()
        refreshAllowance()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        updateAlignment()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        findField.resignFirstResponder()
        if TextSearch.normalizedQuery(findField.text ?? "").isEmpty {
            clearFind(hideBar: true)
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        isSubtitlesVisible = false
        if presentedViewController == nil, let inFlight = alignmentTask {
            inFlight.cancel()
            alignmentTask = nil
            alignmentRequest = nil
        }
        speedSleep.pageDidDisappear()
        if isBeingDismissed {
            resetForContainerClose()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let barHeight = findBar.bounds.height
        if barHeight > 0 {
            findBar.layer.cornerRadius = min(barHeight / 2, Layout.findBarMinHeight / 2)
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear

        buildChrome()
        lyricsView.setDisplay(display)

        lyricsView.onTapLine = { [weak self] index in self?.jumpToLine(index) }
        jumpUndo.onChange = { [weak self] in self?.updateCapsule() }
        lyricsView.onUserDragBegan = { [weak self] in
            self?.pendingBrowseLaunch = nil
            self?.jumpUndo.clear()
        }
        lyricsView.onFollowingChanged = { [weak self] isFollowing in
            // Dragging away means the user moved on from the jump.
            if !isFollowing { self?.jumpUndo.clear() }
            self?.updateCapsule()
        }
        lyricsView.onSelectionChanged = { [weak self] range in self?.selectionChanged(range) }
        lyricsView.onSelectionLimitReached = { [weak self] in
            self?.showToast("Up to 8 lines can be selected")
        }
        lyricsView.lineActionsProvider = { [weak self] index in self?.accessibilityActions(for: index) ?? [] }
        selectionStrip.onAsk = { [weak self] in
            guard let self, self.isSessionCurrent(self.keptMomentsSession),
                  let text = self.selectedDisplayedText()
            else { return }
            self.openChat(quote: text)
            self.lyricsView.clearSelection()
        }
        selectionStrip.onClear = { [weak self] in self?.lyricsView.clearSelection() }
        selectionStrip.onPlay = { [weak self] in
            guard let self, self.isSessionCurrent(self.keptMomentsSession),
                  let first = self.selectedLineIndices().first
            else { return }
            self.jumpToLine(first)
            self.lyricsView.clearSelection()
        }
        selectionStrip.onKeep = { [weak self] in self?.keepOrEditSelection() }
        selectionStrip.onCopy = { [weak self] in
            guard let self, self.isSessionCurrent(self.keptMomentsSession) else { return }
            self.copySelection()
        }
        selectionStrip.onShare = { [weak self] in
            guard let self, self.isSessionCurrent(self.keptMomentsSession) else { return }
            self.shareSelection()
        }

        stateLoop.track(
            read: { [weak self] in
                guard let self else { return }
                _ = self.context.playback.currentEpisode?.enclosureUrl
                _ = self.context.playback.mediaSession
                _ = self.context.subtitles.statuses
                _ = self.context.translations.statuses
                _ = self.context.translations.progress
            },
            onChange: { [weak self] in self?.refreshState() }
        )
        progressLoop.track(
            read: { [weak self] in _ = self?.context.playback.positionData },
            onChange: { [weak self] in
                guard let self, !self.isBrowsingOtherEpisode else { return }
                self.lyricsView.setProgress(mapping: self.playbackMapping)
            }
        )
        // Target-language switch re-fetches the translation row under the
        // new key (the poller map itself is reset by the controller).
        languageObserver = NotificationCenter.default.addObserver(
            forName: SettingsCoordinator.targetLanguageDidChange,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.translationRow = nil
                self.translationRowPhase = .idle
                self.lastTranslationStatus = nil
                self.refreshState()
            }
        }

        // A moment kept or removed elsewhere (the Library, another
        // controller, or sync reconciliation) moves the marks.
        momentsObserver = NotificationCenter.default.addObserver(
            forName: MomentRepository.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.reloadKeptMoments()
            }
        }
        uidObserverToken = context.auth.addUIDObserver { [weak self] _ in
            self?.authUIDChanged()
        }
        Task { [weak self] in
            await self?.reloadKeptMoments()
        }

        #if DEBUG
        configureDemoIfRequested()
        #endif
        refreshState()
    }

    /// Shows `target`'s transcript without replacing the playing item.
    /// `adopt` runs when the user taps play or a line on this page and should
    /// make `target` the current episode (starting directly at the optional
    /// millisecond offset when supplied).
    func pinTranscript(_ target: TranscriptBrowseTarget, adopt: @escaping (Int?) async -> Bool) {
        isRestoringCrossEpisodeUndo = false
        jumpUndo.clear()
        if isViewLoaded {
            findField.resignFirstResponder()
            clearFind(hideBar: true)
        } else {
            findState.clear()
        }
        var normalized = target
        normalized.enclosureURL = Self.trimmedURL(target.enclosureURL)
        let trimmedFeed = target.rssFeedURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        normalized.rssFeedURL = (trimmedFeed?.isEmpty == false) ? trimmedFeed : nil
        pinnedTranscript = normalized
        adoptPinned = adopt
        pendingBrowseLaunch = PendingBrowseLaunch(
            enclosureURL: normalized.enclosureURL,
            targetMilliseconds: normalized.targetMilliseconds,
            highlightQuery: normalized.highlightQuery
        )
        if isViewLoaded {
            refreshState()
        }
    }

    /// Resets transient find, pinned-browse, and jump-undo state when the
    /// enclosing player sheet closes.
    func resetForContainerClose() {
        isRestoringCrossEpisodeUndo = false
        pinnedTranscript = nil
        adoptPinned = nil
        pendingBrowseLaunch = nil
        jumpUndo.clear()
        if isViewLoaded {
            transport.onPlay = nil
            findField.resignFirstResponder()
            clearFind(hideBar: true)
            refreshState()
        } else {
            findState.clear()
        }
    }

    private static func trimmedURL(_ url: String?) -> String {
        url?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private var isBrowsingOtherEpisode: Bool {
        guard let pinnedTranscript else { return false }
        if isRestoringCrossEpisodeUndo { return true }
        return Self.trimmedURL(pinnedTranscript.enclosureURL)
            != Self.trimmedURL(context.playback.currentEpisode?.enclosureUrl)
    }

    deinit {
        alignmentTask?.cancel()
        // UI teardown runs on the main thread; the observer token is not
        // Sendable so the access goes through an isolated assertion.
        MainActor.assumeIsolated {
            #if DEBUG
            // The demo position driver would otherwise keep firing (and
            // retaining the closure) after the page is gone.
            demoTimer?.invalidate()
            #endif
            jumpUndo.clear()
            if let languageObserver {
                NotificationCenter.default.removeObserver(languageObserver)
            }
            if let momentsObserver {
                NotificationCenter.default.removeObserver(momentsObserver)
            }
            if let uidObserverToken {
                context.auth.removeUIDObserver(uidObserverToken)
            }
        }
    }

    // MARK: - Chrome construction

    private func buildChrome() {
        headerArtwork.contentMode = .scaleAspectFill
        headerArtwork.clipsToBounds = true
        headerArtwork.layer.cornerRadius = Layout.headerArtworkRadius
        headerArtwork.layer.cornerCurve = .continuous
        headerArtwork.backgroundColor = AnycastColor.sandAlpha3
        headerArtwork.isAccessibilityElement = false
        headerArtwork.translatesAutoresizingMaskIntoConstraints = false

        headerTitleLabel.text = "Transcript"
        headerTitleLabel.font = TypographyV2.emphasis.font()
        headerTitleLabel.textColor = Theme.playerText
        titleLabel.font = TypographyV2.meta.font()
        titleLabel.textColor = Theme.playerSecondary
        for label in [headerTitleLabel, titleLabel] {
            label.adjustsFontForContentSizeCategory = true
            label.lineBreakMode = .byTruncatingTail
        }

        let titles = UIStackView(arrangedSubviews: [headerTitleLabel, titleLabel])
        titles.axis = .vertical
        // ••• and Ask AI sit at the header's trailing side; the transport
        // row carries speed and sleep, exactly as on the main page.
        buildHeaderActions()
        let header = UIStackView(arrangedSubviews: [headerArtwork, titles, moreButton, askAIButton])
        header.axis = .horizontal
        for button in [moreButton, askAIButton] {
            button.setContentHuggingPriority(.required, for: .horizontal)
            button.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        titles.setContentHuggingPriority(.defaultLow, for: .horizontal)
        header.alignment = .center
        header.spacing = Spacing.gap

        buildFindBar()
        let headerStack = UIStackView(arrangedSubviews: [header, findBar])
        headerStack.axis = .vertical
        headerStack.alignment = .fill
        headerStack.spacing = Spacing.row
        headerStack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(headerStack)

        contentHost.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(contentHost)

        lyricsView.isHidden = true
        lyricsView.translatesAutoresizingMaskIntoConstraints = false
        contentHost.addSubview(lyricsView)

        selectionStrip.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(selectionStrip)

        capsule.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(capsule)

        transport.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(transport)
        speedSleep.install(in: transport)

        NSLayoutConstraint.activate([
            headerStack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: PlayerLayout.column),
            headerStack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -PlayerLayout.column),
            headerStack.topAnchor.constraint(equalTo: view.topAnchor, constant: Spacing.pageHeader),
            headerArtwork.widthAnchor.constraint(equalToConstant: Layout.headerArtwork),
            headerArtwork.heightAnchor.constraint(equalToConstant: Layout.headerArtwork),

            contentHost.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: PlayerLayout.column),
            contentHost.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -PlayerLayout.column),
            contentHost.topAnchor.constraint(equalTo: headerStack.bottomAnchor, constant: Spacing.gap),

            lyricsView.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            lyricsView.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
            lyricsView.topAnchor.constraint(equalTo: contentHost.topAnchor),
            lyricsView.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),

            selectionStrip.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            selectionStrip.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
            selectionStrip.bottomAnchor.constraint(equalTo: contentHost.bottomAnchor),

            capsule.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            capsule.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
            capsule.topAnchor.constraint(equalTo: contentHost.bottomAnchor, constant: Layout.lyricsToCapsule),

            transport.leadingAnchor.constraint(equalTo: contentHost.leadingAnchor),
            transport.trailingAnchor.constraint(equalTo: contentHost.trailingAnchor),
            transport.topAnchor.constraint(equalTo: capsule.bottomAnchor),
            transport.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -PlayerTransportView.Layout.toSelector),
        ])
    }

    /// ••• (menu) and Ask AI in the header: 44 pt round buttons with a
    /// subtle player-text fill. Player colors only — the player is always
    /// dark, so nothing adapts to the appearance.
    private func buildHeaderActions() {
        for button in [moreButton, askAIButton] {
            button.configuration?.baseBackgroundColor = Theme.playerText.withAlphaComponent(0.08)
            button.configuration?.baseForegroundColor = Theme.playerText
        }
        moreButton.showsMenuAsPrimaryAction = true
        moreButton.menu = UIMenu(children: [
            UIDeferredMenuElement.uncached { [weak self] completion in
                completion(self?.moreMenuElements() ?? [])
            },
        ])
        askAIButton.addAction(UIAction { [weak self] _ in self?.openChat() }, for: .touchUpInside)
    }

    private func buildFindBar() {
        findBar.overrideUserInterfaceStyle = .dark
        findBar.isHidden = true
        findBar.backgroundColor = Theme.playerText.withAlphaComponent(0.08)
        findBar.layer.cornerRadius = Layout.findBarMinHeight / 2
        findBar.layer.cornerCurve = .continuous
        findBar.translatesAutoresizingMaskIntoConstraints = false

        let leadingContainer = UIView(
            frame: CGRect(x: 0, y: 0, width: Layout.findLeadingWidth, height: Layout.findBarMinHeight)
        )
        let searchIcon = UIImageView(image: AppIcons.search)
        searchIcon.tintColor = Theme.playerSecondary
        searchIcon.contentMode = .center
        searchIcon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(textStyle: .body)
        searchIcon.translatesAutoresizingMaskIntoConstraints = false
        leadingContainer.addSubview(searchIcon)
        let leadingHeight = leadingContainer.heightAnchor.constraint(equalToConstant: Layout.findBarMinHeight)
        leadingHeight.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            leadingContainer.widthAnchor.constraint(equalToConstant: Layout.findLeadingWidth),
            leadingHeight,
            searchIcon.centerXAnchor.constraint(equalTo: leadingContainer.centerXAnchor, constant: 2),
            searchIcon.centerYAnchor.constraint(equalTo: leadingContainer.centerYAnchor),
        ])

        findTrailingButton.tintColor = Theme.playerSecondary
        findTrailingButton.frame = CGRect(
            x: 0, y: 0, width: IconMetrics.minimumHit, height: IconMetrics.minimumHit
        )
        findTrailingButton.translatesAutoresizingMaskIntoConstraints = false
        let trailingHeight = findTrailingButton.heightAnchor.constraint(equalToConstant: IconMetrics.minimumHit)
        trailingHeight.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            findTrailingButton.widthAnchor.constraint(equalToConstant: IconMetrics.minimumHit),
            trailingHeight,
        ])
        findTrailingButton.enableIconLargeContentViewer()
        findTrailingButton.addAction(UIAction { [weak self] _ in
            self?.findTrailingButtonTapped()
        }, for: .touchUpInside)

        findField.overrideUserInterfaceStyle = .dark
        findField.borderStyle = .none
        findField.font = TypographyV2.body.font()
        findField.adjustsFontForContentSizeCategory = true
        findField.textColor = Theme.playerText
        findField.tintColor = Theme.primary
        findField.attributedPlaceholder = NSAttributedString(
            string: "Find in transcript",
            attributes: [.foregroundColor: Theme.playerSecondary.withAlphaComponent(0.6)]
        )
        findField.returnKeyType = .done
        findField.autocorrectionType = .no
        findField.autocapitalizationType = .none
        findField.clearButtonMode = .never
        findField.leftView = leadingContainer
        findField.leftViewMode = .always
        findField.rightView = findTrailingButton
        findField.rightViewMode = .always
        findField.accessibilityLabel = "Find in transcript"
        findField.accessibilityIdentifier = "transcript-find-field"
        findField.setContentHuggingPriority(.defaultHigh, for: .vertical)
        findField.setContentCompressionResistancePriority(UILayoutPriority(999), for: .vertical)
        findField.translatesAutoresizingMaskIntoConstraints = false
        findField.addAction(UIAction { [weak self] _ in
            self?.handleFindQueryChanged()
        }, for: .editingChanged)
        findField.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.findField.resignFirstResponder()
            if TextSearch.normalizedQuery(self.findField.text ?? "").isEmpty {
                self.clearFind(hideBar: true)
            }
        }, for: .primaryActionTriggered)
        findField.addAction(UIAction { [weak self] _ in
            self?.updateFindBarBorder()
        }, for: .editingDidBegin)
        findField.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.updateFindBarBorder()
            if TextSearch.normalizedQuery(self.findField.text ?? "").isEmpty {
                self.clearFind(hideBar: true)
            }
        }, for: .editingDidEnd)

        findBar.addSubview(findField)
        // Priority 999 coexists cleanly with UIStackView's required height == 0
        // constraint while `findBar.isHidden == true`, and grows >= 44 pt under
        // accessibility Dynamic Type sizes when visible.
        let minBarHeight = findBar.heightAnchor.constraint(greaterThanOrEqualToConstant: Layout.findBarMinHeight)
        minBarHeight.priority = UILayoutPriority(999)
        let preferredBarHeight = findBar.heightAnchor.constraint(equalToConstant: Layout.findBarMinHeight)
        preferredBarHeight.priority = .defaultHigh
        let fieldTop = findField.topAnchor.constraint(equalTo: findBar.topAnchor, constant: Layout.findVerticalInset)
        fieldTop.priority = UILayoutPriority(999)
        let fieldBottom = findField.bottomAnchor.constraint(equalTo: findBar.bottomAnchor, constant: -Layout.findVerticalInset)
        fieldBottom.priority = UILayoutPriority(999)
        NSLayoutConstraint.activate([
            minBarHeight,
            preferredBarHeight,
            findField.leadingAnchor.constraint(equalTo: findBar.leadingAnchor),
            findField.trailingAnchor.constraint(equalTo: findBar.trailingAnchor),
            fieldTop,
            fieldBottom,
        ])
        refreshFindTrailingButton()
    }

    private func updateFindBarBorder() {
        findBar.layer.borderWidth = findField.isEditing ? 0.5 : 0
        findBar.layer.borderColor = Theme.primary.withAlphaComponent(0.5)
            .resolvedColor(with: findBar.traitCollection).cgColor
    }

    private func refreshFindTrailingButton() {
        let hasText = !(findField.text ?? "").isEmpty
        if hasText {
            findTrailingButton.setImage(UIImage(systemName: "xmark.circle.fill"), for: .normal)
            findTrailingButton.setPreferredSymbolConfiguration(
                UIImage.SymbolConfiguration(textStyle: .body, scale: .medium),
                forImageIn: .normal
            )
            findTrailingButton.accessibilityLabel = "Clear text"
        } else {
            findTrailingButton.setImage(AppIcons.close, for: .normal)
            findTrailingButton.setPreferredSymbolConfiguration(
                UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold),
                forImageIn: .normal
            )
            findTrailingButton.accessibilityLabel = "Close find"
        }
        findTrailingButton.largeContentTitle = findTrailingButton.accessibilityLabel
        findTrailingButton.largeContentImage = findTrailingButton.image(for: .normal)
    }

    private func findTrailingButtonTapped() {
        pendingBrowseLaunch = nil
        let hasText = !(findField.text ?? "").isEmpty
        if hasText {
            if findField.isFirstResponder {
                clearFind(hideBar: false)
            } else {
                clearFind(hideBar: true)
            }
        } else {
            findField.resignFirstResponder()
            clearFind(hideBar: true)
        }
    }

    func openFindBar(focus: Bool = true) {
        setFindBarVisible(true)
        refreshFindTrailingButton()
        if focus {
            findField.becomeFirstResponder()
        }
    }

    private func setFindBarVisible(_ visible: Bool) {
        guard findBar.isHidden == visible else { return }
        findBar.isHidden = !visible
        updateFindBarBorder()
    }

    private func clearFind(hideBar: Bool) {
        findField.text = ""
        findState.clear()
        lyricsView.setFindState(findState)
        refreshFindTrailingButton()
        if hideBar {
            setFindBarVisible(false)
        }
        updateCapsule()
    }

    private func handleFindQueryChanged() {
        pendingBrowseLaunch = nil
        jumpUndo.clear()
        let query = findField.text ?? ""
        if TextSearch.normalizedQuery(query).isEmpty, !findField.isFirstResponder {
            clearFind(hideBar: true)
            return
        }
        refreshFindTrailingButton()
        updateFindState()
        if let matchLine = findState.selectedLineIndex {
            lyricsView.detachFollowing()
            lyricsView.scrollToLine(matchLine, animated: false)
        }
        updateCapsule()
    }

    /// Recomputes matches against the current lines and display mode without
    /// moving the page — used both while typing and right after a display
    /// change, so an active query never points at hidden text.
    private func updateFindState() {
        findState.update(
            lines: lyricsView.lines,
            query: findField.text ?? "",
            display: display
        )
        lyricsView.setFindState(findState)
    }

    func stepFindNext() {
        stepFind(forward: true)
    }

    func stepFindPrevious() {
        stepFind(forward: false)
    }

    private func stepFind(forward: Bool) {
        pendingBrowseLaunch = nil
        jumpUndo.clear()
        let nextLine = forward ? findState.stepNext() : findState.stepPrevious()
        guard let lineIndex = nextLine else { return }
        lyricsView.setFindState(findState)
        lyricsView.detachFollowing()
        lyricsView.scrollToLine(lineIndex, animated: true)
        updateCapsule()
        if let announcement = findState.accessibilityCountText {
            let lineSnippet = lyricsView.lines.indices.contains(lineIndex)
                ? lyricsView.lines[lineIndex].text.trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
            let spoken = lineSnippet.isEmpty ? announcement : "\(announcement), \(lineSnippet)"
            UIAccessibility.post(notification: .announcement, argument: spoken)
        }
    }

    // MARK: - State refresh (observation → row loads → render)

    private func refreshState() {
        #if DEBUG
        if demoMode {
            if renderedState == .ready(translation: .bilingual) {
                reloadLyrics()
            } else {
                render()
            }
            return
        }
        #endif
        let currentURL = Self.trimmedURL(context.playback.currentEpisode?.enclosureUrl)
        if !isRestoringCrossEpisodeUndo,
           let pinned = pinnedTranscript,
           Self.trimmedURL(pinned.enclosureURL) == currentURL {
            pinnedTranscript = nil
            adoptPinned = nil
        }
        transport.onPlay = isBrowsingOtherEpisode ? { [weak self] in
            Task { _ = await self?.adoptPinnedEpisode() }
        } : nil

        if let pinned = pinnedTranscript {
            showPinnedHeader(pinned)
            loadURL(Self.trimmedURL(pinned.enclosureURL))
            return
        }

        let episode = context.playback.currentEpisode
        updateHeader(episode: episode)

        loadURL(currentURL)
    }

    private func loadURL(_ url: String) {
        defer { updateAlignment() }
        let normalizedURL = Self.trimmedURL(url)
        if normalizedURL != loadedURL {
            loadedURL = normalizedURL
            if Self.trimmedURL(pendingBrowseLaunch?.enclosureURL) != normalizedURL {
                pendingBrowseLaunch = nil
                findField.resignFirstResponder()
                clearFind(hideBar: true)
            }
            subtitleRow = nil
            wordPayload = nil
            baseLines = []
            updateAlignment()
            translationRow = nil
            rowPhase = .fetching
            translationRowPhase = .idle
            lastTranslationStatus = nil
            if !normalizedURL.isEmpty {
                loadTranscriptRow(url: normalizedURL)
            }
        } else {
            if Self.trimmedURL(pendingBrowseLaunch?.enclosureURL) == normalizedURL, isReady {
                reloadLyrics()
            }
            if TranscriptStateReducer.shouldReloadStoredRow(
                url: normalizedURL,
                subtitleStatus: context.subtitles.statuses[normalizedURL],
                row: rowPhase
            ) {
                // Status flipped to succeeded after an earlier empty/failed
                // fetch for the same URL (Generate while the page stayed open,
                // or a poller round that just persisted).
                loadTranscriptRow(url: normalizedURL)
            }
        }
        // A failed (nil) translation-row read while the job was still running
        // must not hide the finished translation: re-read once on the
        // processing→succeeded transition.
        let translationStatus = normalizedURL.isEmpty ? nil : context.translations.statuses[normalizedURL]
        if TranscriptStateReducer.shouldReloadTranslationRow(
            translationStatus: translationStatus,
            previousStatus: lastTranslationStatus,
            rowPhase: translationRowPhase,
            hasRow: translationRow != nil
        ) {
            translationRowPhase = .idle
        }
        lastTranslationStatus = translationStatus

        if let status = context.subtitles.statuses[normalizedURL], status == "succeeded",
           !normalizedURL.isEmpty, translationRowPhase == .idle {
            loadTranslationRow(url: normalizedURL)
        }
        render()
    }

    @discardableResult
    private func adoptPinnedEpisode(startMilliseconds: Int? = nil) async -> Bool {
        pendingBrowseLaunch = nil
        guard let adoptPinned else { return false }
        let adopted = await adoptPinned(startMilliseconds)
        guard adopted else {
            if let window = view.window {
                ToastPresenter.shared.show("Couldn't open this transcript", in: window, duration: 3)
            }
            return false
        }
        #if DEBUG
        if demoMode, let startMilliseconds {
            demoPositionMilliseconds = startMilliseconds
        }
        #endif
        isRestoringCrossEpisodeUndo = false
        pinnedTranscript = nil
        self.adoptPinned = nil
        transport.onPlay = nil
        refreshState()
        return true
    }

    private func showPinnedHeader(_ pinned: TranscriptBrowseTarget) {
        headerArtwork.isHidden = false
        titleLabel.isHidden = false
        titleLabel.text = pinned.title
        let imageURL = pinned.imageURL ?? ""
        guard imageURL != headerArtworkURL else { return }
        headerArtworkURL = imageURL
        headerArtwork.kf.cancelDownloadTask()
        headerArtwork.setArtwork(URL(string: imageURL), title: pinned.channelTitle, side: Layout.headerArtwork)
    }

    private func loadTranscriptRow(url: String) {
        rowPhase = .fetching
        render()
        Task { @MainActor in
            let repository = self.context.database.subtitleRepository(
                wordStore: self.context.wordStore, summaryStore: self.context.summaryStore
            )
            let fetched: (TranscriptRowPhase, SubtitleRow?)
            do {
                let row = try await repository.get(byEnclosureURL: url)
                fetched = Self.mapSubtitleRow(row)
            } catch {
                fetched = (.failed, nil)
            }
            guard self.loadedURL == url else { return }
            #if DEBUG
            if self.demoMode { return }
            #endif
            // The read above can predate a persist that just landed
            // (Generate, or a poll round). Confirm before deleting so a
            // usable row is not thrown away. `rowPhase` stays `.fetching`
            // across these awaits, so a status tick does not start a second load.
            var phase = fetched
            if phase.0 == .empty {
                let reread: (TranscriptRowPhase, SubtitleRow?)
                do {
                    reread = Self.mapSubtitleRow(try await repository.get(byEnclosureURL: url))
                } catch {
                    reread = phase
                }
                if reread.0 != .empty {
                    phase = reread
                }
            }
            guard self.loadedURL == url else { return }
            #if DEBUG
            if self.demoMode { return }
            #endif
            if phase.0 == .empty {
                if TranscriptStateReducer.shouldMarkUnusable(
                    subtitleStatus: self.context.subtitles.statuses[url]
                ) {
                    self.context.subtitles.markUnusable(url: url)
                }
                try? await repository.delete(byEnclosureURL: url)
                guard self.loadedURL == url else { return }
                #if DEBUG
                if self.demoMode { return }
                #endif
            }
            var loadedWordPayload: V2TranscriptPayload?
            if phase.0 == .loaded, let row = phase.1,
               row.granularity == V2TranscriptGranularity.word.rawValue,
               row.wordPayloadPath != nil {
                loadedWordPayload = await repository.loadWordPayload(for: row)
                guard self.loadedURL == url else { return }
            }
            self.rowPhase = phase.0
            self.subtitleRow = phase.1
            self.wordPayload = loadedWordPayload
            self.updateAlignment()
            self.render()
        }
    }

    private func loadTranslationRow(url: String) {
        translationRowPhase = .fetching
        render()
        Task { @MainActor in
            // The row is keyed by target language; a switch while the read is
            // in flight must not publish the old language's row.
            let language = self.context.settingsBox.current.targetLanguage
            do {
                let row = try await self.context.database.translationRepository()
                    .get(byEnclosureURL: url, language: language)
                guard TranscriptStateReducer.shouldApplyTranslationRow(
                    loadedURL: self.loadedURL,
                    url: url,
                    loadedLanguage: language,
                    currentLanguage: self.context.settingsBox.current.targetLanguage
                ) else { return }
                #if DEBUG
                if self.demoMode { return }
                #endif
                self.translationRow = row
                self.translationRowPhase = .loaded
            } catch {
                guard TranscriptStateReducer.shouldApplyTranslationRow(
                    loadedURL: self.loadedURL,
                    url: url,
                    loadedLanguage: language,
                    currentLanguage: self.context.settingsBox.current.targetLanguage
                ) else { return }
                #if DEBUG
                if self.demoMode { return }
                #endif
                self.translationRowPhase = .failed
            }
            self.render()
        }
    }

    /// Dart payload usability (player.dart:779-787): null / blank / "null"
    /// is unusable (→ processing + delete); a payload that no longer decodes
    /// is the fetch-error panel.
    private static func mapSubtitleRow(_ row: SubtitleRow?) -> (TranscriptRowPhase, SubtitleRow?) {
        guard let row else { return (.empty, nil) }
        guard row.hasUsableTranscriptPayload else { return (.empty, row) }
        guard row.segments != nil else { return (.failed, row) }
        return (.loaded, row)
    }

    private func updateHeader(episode: PlaylistEpisodeRow?) {
        // No episode (queue drained while the sheet is open): the 44 pt
        // artwork tile and the empty title row read like a failed load —
        // drop them; the capsule names the state.
        headerArtwork.isHidden = episode == nil
        titleLabel.isHidden = episode == nil
        titleLabel.text = episode?.title ?? ""
        let imageURL = episode?.imageUrl ?? ""
        guard imageURL != headerArtworkURL else { return }
        headerArtworkURL = imageURL
        headerArtwork.kf.cancelDownloadTask()
        headerArtwork.setArtwork(URL(string: imageURL), title: episode?.channelTitle, side: Layout.headerArtwork)
    }

    // MARK: - Rendering

    private func currentState() -> TranscriptVisualState {
        #if DEBUG
        if demoMode { return .ready(translation: .bilingual) }
        #endif
        return TranscriptStateReducer.reduce(
            hasEpisode: !(loadedURL ?? "").isEmpty,
            subtitleStatus: loadedURL.flatMap { context.subtitles.statuses[$0] },
            row: rowPhase,
            translationStatus: loadedURL.flatMap { context.translations.statuses[$0] },
            translationRow: translationRowPhase
        )
    }

    private func render() {
        let state = currentState()
        guard state != renderedState else {
            // The panel state may be unchanged while capsule-only detail
            // moved (e.g. translation chunk progress); refresh the pill.
            updateCapsule()
            return
        }
        let wasReady = isReady
        renderedState = state

        // The `Subtitles` widget states (player.dart 1.2.1+38): every
        // wrapper state around the row fetches (unavailable / loading /
        // load-failed) shows in the status capsule; a blank page was the QA
        // crawl's "near-black transcript page".
        if case .ready = state {
            lyricsView.isHidden = false
            // A fresh document starts out following again.
            if !wasReady {
                lyricsView.resetFollowing()
                jumpUndo.clear()
            }
            // Every translation phase renders the lyrics — the in-flight or
            // failed translation rows show the main lyric with the inline
            // status in the capsule (player.dart:834-864).
            reloadLyrics()
        } else {
            lyricsView.clearSelection(animated: false, scrollToNow: false)
            lyricsView.isHidden = true
            if wasReady || state == .unavailable || rowPhase != .fetching {
                pendingBrowseLaunch = nil
            }
            if state == .unavailable {
                isRestoringCrossEpisodeUndo = false
                pinnedTranscript = nil
                adoptPinned = nil
                transport.onPlay = nil
            }
            findField.resignFirstResponder()
            clearFind(hideBar: true)
            jumpUndo.clear()
        }
        askAIButton.isEnabled = isReady
        askAIButton.alpha = isReady ? 1 : 0.38
        updateCapsule()
    }

    private var isReady: Bool {
        if case .ready? = renderedState { return true }
        return false
    }

    // MARK: - Status capsule (one state at a time)

    /// Picks the capsule content: generation states while the transcript is
    /// not ready; once ready, the jump undo, then back-to-now, then the
    /// inline translation status, then the quiet following chip.
    private func updateCapsule() {
        capsule.show(capsuleContent())
    }

    private func capsuleContent() -> TranscriptStatusCapsuleView.Content? {
        guard let state = renderedState else { return nil }
        switch state {
        case .unavailable:
            return .init(
                id: "unavailable", leading: .none,
                message: PlayerProgressVisualState.nothingPlayingMessage
            )
        case .loading:
            return .init(id: "loading", leading: .spinner, message: "Loading transcript")
        case .loadFailed:
            return .init(
                id: "loadFailed", leading: .icon(AppIcons.retry),
                message: "Couldn't load transcript",
                action: ("Retry", { [weak self] in
                    guard let self, let url = self.loadedURL, !url.isEmpty else { return }
                    self.loadTranscriptRow(url: url)
                })
            )
        case .prompt:
            return .prompt(
                DetailTranscriptState.reduce(
                    status: nil,
                    signedIn: AuthAccountSnapshot.current(context: context).signedIn,
                    allowance: allowance
                ),
                onAction: { [weak self] action in self?.promptTapped(action) }
            )
        case .processing:
            // The server reports no percentage, so just a spinner.
            return .init(id: "processing", leading: .spinner, message: "Generating transcript")
        case .failed:
            return .init(
                id: "failed", leading: .icon(AppIcons.transcriptFailed),
                message: "Couldn't transcribe",
                action: ("Retry", { [weak self] in self?.generateTranscript() })
            )
        case .ready(let translation):
            if let undo = jumpUndo.capsuleContent(undo: { [weak self] in self?.undoJump() }) {
                return undo
            }
            if let countText = findState.countText {
                return .init(
                    id: "find-\(findState.selectedMatchIndex)-\(findState.matches.count)",
                    message: countText,
                    accessibilityMessage: findState.accessibilityCountText,
                    usesTabularDigits: true,
                    stepper: .init(
                        onPrevious: { [weak self] in self?.stepFindPrevious() },
                        onNext: { [weak self] in self?.stepFindNext() }
                    )
                )
            }
            if findState.showsNoMatches {
                return .init(
                    id: "find-empty",
                    message: TranscriptFindState.noMatchesMessage
                )
            }
            if !lyricsView.isFollowing {
                return .init(
                    id: "backToNow", style: .filledButton,
                    leading: .icon(UIImage(systemName: "chevron.down")),
                    message: "Back to now",
                    action: ("Back to now", { [weak self] in
                        self?.pendingBrowseLaunch = nil
                        self?.lyricsView.returnToNow()
                    })
                )
            }
            switch translation {
            case .translating:
                // Baseline Row[RefreshProgressIndicator, "Translating
                // subtitles..."] (player.dart 1.2.1+38); the V2 backend
                // reports real chunk counts, so show them when available.
                if let progress = loadedURL.flatMap({ context.translations.progress[$0] }),
                   progress.totalChunks > 0 {
                    return .init(
                        id: "translating-\(progress.completedChunks)-\(progress.totalChunks)",
                        leading: .spinner,
                        message: "Translating subtitles… \(progress.completedChunks)/\(progress.totalChunks)"
                    )
                }
                return .init(id: "translating", leading: .spinner, message: "Translating subtitles…")
            case .loadingTranslation:
                return .init(id: "loadingTranslation", leading: .spinner, message: "Loading translation…")
            case .translationUnavailable:
                return .init(id: "translationUnavailable", message: "Translation unavailable")
            case .mono, .bilingual:
                return .init(id: "following", leading: .dot, message: "Following")
            }
        }
    }

    // MARK: - Tap to jump

    private func captureCrossEpisodeOrigin() -> (
        previous: PlaybackJumpUndo.PreviousPlayback,
        adopt: (Int?) async -> Bool
    )? {
        guard let pinned = pinnedTranscript, let adopt = adoptPinned else { return nil }
        var restoredTarget = pinned
        restoredTarget.targetMilliseconds = nil
        restoredTarget.highlightQuery = nil
        let currentEpisode = context.playback.currentEpisode
        let previous = PlaybackJumpUndo.PreviousPlayback(
            episode: currentEpisode,
            playlistId: context.playback.currentPlaylistId ?? currentEpisode?.playlistId,
            positionMilliseconds: Int(context.playback.positionData.positionMilliseconds),
            isPlaying: context.playback.isPlaying,
            pinnedTarget: restoredTarget
        )
        return (previous, adopt)
    }

    /// A line tap seeks to the line's start and keeps the play state. The
    /// list does not scroll: the touched line stays put and only the
    /// highlight moves. In the pinned state, tapping a line snapshots the
    /// prior episode/position/play state, adopts the pinned episode directly
    /// at the line's timestamp (one seek), and offers the 4 s Undo capsule.
    private func jumpToLine(_ index: Int) {
        guard lyricsView.lines.indices.contains(index) else { return }
        let line = lyricsView.lines[index]
        guard !line.isUntranscribedGap else { return }
        // Blank spacer lines (the LRC `[end]` rows) are not jump targets.
        guard !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        pendingBrowseLaunch = nil

        if isBrowsingOtherEpisode {
            let targetMilliseconds = line.startMilliseconds
            let origin = captureCrossEpisodeOrigin()
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard await self.adoptPinnedEpisode(startMilliseconds: targetMilliseconds) else {
                    return
                }
                if self.lyricsView.lines.indices.contains(index) {
                    self.lyricsView.jump(toLine: index)
                }
                if let origin {
                    self.jumpUndo.recordCrossEpisode(
                        previous: origin.previous,
                        adopt: origin.adopt,
                        to: targetMilliseconds
                    )
                }
            }
            return
        }

        let previous = Int(context.playback.positionData.positionMilliseconds)
        lyricsView.jump(toLine: index)
        let local = currentTimeMap.transcriptToLocal(line.startMilliseconds)
        seek(toMilliseconds: local)
        jumpUndo.record(from: previous, to: local)
    }

    /// A moment an AI reply cites: the same jump as a line tap, landing on
    /// the line playing at that time.
    private func jump(toMilliseconds milliseconds: Int) {
        pendingBrowseLaunch = nil
        let previous = Int(context.playback.positionData.positionMilliseconds)
        if isReady, !lyricsView.lines.isEmpty {
            let target = LyricDocument.targetLineIndex(
                lines: lyricsView.lines, targetMilliseconds: milliseconds
            ) ?? LyricDocument.activeLineIndex(
                lines: lyricsView.lines, positionMilliseconds: milliseconds
            )
            lyricsView.jump(toLine: target, scrollsToAnchor: true)
        }
        let local = currentTimeMap.transcriptToLocal(milliseconds)
        seek(toMilliseconds: local)
        jumpUndo.record(from: previous, to: local)
    }

    private func undoJump() {
        guard let taken = jumpUndo.takeWithAdopt() else { return }
        let jump = taken.jump
        if let crossEpisode = jump.crossEpisode, let adopt = taken.adopt {
            isRestoringCrossEpisodeUndo = true
            pinnedTranscript = crossEpisode.pinnedTarget
            adoptPinned = adopt
            lyricsView.detachFollowing()
            updateCapsule()
            let playlist = context.database.playlistRepository()
            let playback = context.playback
            Task { @MainActor [weak self] in
                defer {
                    self?.isRestoringCrossEpisodeUndo = false
                    self?.refreshState()
                }
                await Self.restorePlaybackSnapshot(
                    crossEpisode,
                    playlist: playlist,
                    playback: playback
                )
            }
            return
        }
        lyricsView.jump(to: currentTimeMap.localToTranscript(jump.previousMilliseconds))
        seek(toMilliseconds: jump.previousMilliseconds)
    }

    /// Restores the pre-adoption episode, position, and play/pause state on a
    /// cross-episode Undo.
    static func restorePlaybackSnapshot(
        _ snapshot: PlaybackJumpUndo.PreviousPlayback,
        playlist: PlaylistRepository,
        playback: PlaybackService
    ) async {
        guard var episode = snapshot.episode,
              let rawURL = episode.enclosureUrl?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawURL.isEmpty
        else {
            await playback.clear()
            return
        }
        let playlistId = snapshot.playlistId ?? episode.playlistId ?? 1
        let position = Int64(max(0, snapshot.positionMilliseconds))
        episode.playlistId = playlistId
        episode.playedDuration = position
        try? await playlist.insertOrUpdateByIndex(episode, playlistId: playlistId, index: 0)
        try? await playlist.updatePlayedDuration(position, byEnclosureURL: rawURL)
        if snapshot.isPlaying {
            await playback.playByEpisode(episode)
            await playback.reloadQueue()
        } else {
            await playback.restoreCurrentPaused(enclosureURL: rawURL, playlistId: playlistId)
        }
    }

    private func seek(toMilliseconds milliseconds: Int) {
        #if DEBUG
        if demoMode {
            // The injected demo transcript has no audio; never steer the live
            // player (or its network error state) from demo taps.
            demoPositionMilliseconds = milliseconds
            return
        }
        #endif
        Task { await context.playback.seek(Int64(milliseconds)) }
    }

    /// Reads the allowance (cache first) for the prompt copy. A failed read
    /// leaves the neutral prompt; it is not retried until the next visit.
    private func refreshAllowance() {
        let account = AuthAccountSnapshot.current(context: context)
        guard let uid = account.uid, account.signedIn else {
            allowance = nil
            updateCapsule()
            return
        }
        if let cached = TranscriptAllowanceCache.shared.current(uid: uid) {
            allowance = cached
            updateCapsule()
            return
        }
        guard allowanceTask == nil else { return }
        allowanceTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let fresh = await TranscriptRequests.refresh(context: self.context)
            self.allowanceTask = nil
            guard !Task.isCancelled else { return }
            if let fresh { self.allowance = fresh }
            self.updateCapsule()
        }
    }

    private func promptTapped(_ action: DetailTranscriptAction?) {
        switch action {
        case .getPlus:
            PaywallViewController.present(
                from: topMostPresented(), context: context, variant: .quota(quotaEpisode() ?? Self.untitledEpisode)
            ) { [weak self] in
                TranscriptAllowanceCache.shared.invalidate()
                self?.refreshAllowance()
            }
        default:
            generateTranscript()
        }
    }

    private static let untitledEpisode = PaywallModel.Episode(
        title: "", showName: "", durationMilliseconds: nil, artworkURL: nil
    )

    /// `controller.add(url)` with the K27 user-trigger surface. Login, the
    /// quota paywall, and the toast live in `TranscriptRequests` so the
    /// detail sheet and the playlist card use the same refusal.
    private func generateTranscript() {
        guard let url = loadedURL, !url.isEmpty else { return }
        TranscriptRequests.generate(
            enclosureURL: url,
            context: context,
            from: self,
            episode: quotaEpisode() ?? Self.untitledEpisode
        ) { [weak self] in self?.refreshAllowance() }
    }

    private func quotaEpisode() -> PaywallModel.Episode? {
        guard let episode = context.playback.currentEpisode else { return nil }
        return PaywallModel.Episode(
            title: episode.title ?? "",
            showName: episode.channelTitle ?? "",
            durationMilliseconds: episode.duration,
            artworkURL: episode.imageUrl.flatMap(URL.init(string:))
        )
    }

    // MARK: - Lyrics

    private var playbackMapping: AudioTimeMap.PlaybackMapping {
        currentTimeMap.localToTranscript(Int(context.playback.positionData.positionMilliseconds))
    }

    private var eligibleAlignment: AudioAlignmentStore.Request? {
        guard !isBrowsingOtherEpisode, let loadedURL, let wordPayload,
              let session = context.playback.mediaSession,
              Self.trimmedURL(context.playback.currentEpisode?.enclosureUrl) == loadedURL else { return nil }
        return AudioAlignmentStore.Request(enclosure: loadedURL, payload: wordPayload, session: session)
    }

    private func updateAlignment() {
        let request = eligibleAlignment
        guard alignmentRequest != request else { return }
        alignmentTask?.cancel()
        alignmentTask = nil
        alignmentRequest = nil
        applyTimeMap(.identity)
        guard let request, isSubtitlesVisible, viewIfLoaded?.window != nil else { return }
        alignmentRequest = request
        let api = context.api
        // Alignment gates the visible gaps and seek mapping on this page, so
        // it must not inherit background/utility QoS where the PCM extraction
        // can be starved under CPU contention.
        alignmentTask = Task(priority: .userInitiated) { [weak self] in
            let store = AudioAlignmentStore.shared
            let resolved = try? await store.resolve(request, api: api)
            guard !Task.isCancelled, let self, self.alignmentRequest == request else { return }
            self.alignmentTask = nil
            guard let map = resolved, self.eligibleAlignment == request, request.file.isCurrent else {
                self.alignmentRequest = nil
                return
            }
            self.applyTimeMap(map)
            await store.store(map, for: request)
        }
    }

    private func applyTimeMap(_ map: AudioTimeMap) {
        guard currentTimeMap != map else { return }
        currentTimeMap = map
        if isReady { displayLyrics() }
    }

    private func reloadLyrics() {
        baseLines = currentLyricLines()
        displayLyrics()
    }

    private func displayLyrics() {
        let lines = LyricDocument.insertingUntranscribedGaps(into: baseLines, timeMap: currentTimeMap)
        let currentLoadedURL = Self.trimmedURL(loadedURL)
        let activeLaunch: PendingBrowseLaunch?
        if let launch = pendingBrowseLaunch,
           Self.trimmedURL(launch.enclosureURL) == currentLoadedURL {
            activeLaunch = launch
        } else {
            activeLaunch = nil
        }

        if let activeLaunch, !activeLaunch.didApplyQuery {
            var updated = activeLaunch
            updated.didApplyQuery = true
            pendingBrowseLaunch = updated
            let trimmed = TextSearch.normalizedQuery(activeLaunch.highlightQuery ?? "")
            if trimmed.isEmpty {
                clearFind(hideBar: true)
            } else {
                findField.text = trimmed
                setFindBarVisible(true)
                refreshFindTrailingButton()
            }
        }

        let targetLine = activeLaunch?.targetMilliseconds.flatMap {
            LyricDocument.targetLineIndex(lines: lines, targetMilliseconds: $0)
        }
        let normalizedLaunchQuery = TextSearch.normalizedQuery(activeLaunch?.highlightQuery ?? "")
        if targetLine != nil || !normalizedLaunchQuery.isEmpty {
            lyricsView.detachFollowing()
        }

        // Recompute findState BEFORE updating lyricsView so cell configuration
        // never runs against stale match state.
        findState.update(
            lines: lines,
            query: findField.text ?? "",
            display: display,
            preferredLineIndex: targetLine
        )

        let positionMilliseconds: Int
        if isBrowsingOtherEpisode {
            positionMilliseconds = activeLaunch?.targetMilliseconds ?? 0
        } else {
            switch playbackMapping {
            case .transcript(let milliseconds): positionMilliseconds = milliseconds
            case .untranscribedGap(let index): positionMilliseconds = currentTimeMap.gaps[index].transcriptAnchorMs
            }
        }
        lyricsView.updateDocument(
            lines: lines,
            positionMilliseconds: positionMilliseconds,
            findState: findState
        )
        if !isBrowsingOtherEpisode { lyricsView.setProgress(mapping: playbackMapping, immediately: true) }
        syncKeptMarks()

        if activeLaunch != nil {
            if let anchorLine = targetLine ?? findState.selectedLineIndex {
                if isBrowsingOtherEpisode, let targetLine {
                    lyricsView.jump(toLine: targetLine)
                }
                lyricsView.detachFollowing()
                lyricsView.scrollToLine(anchorLine, animated: false)
                pendingBrowseLaunch = nil
            } else if normalizedLaunchQuery.isEmpty || translationRowPhase != .fetching {
                pendingBrowseLaunch = nil
            }
        }
        updateCapsule()
    }

    /// Marks the exact inclusive passage of every Moment on this transcript.
    private func syncKeptMarks() {
        let url = Self.trimmedURL(loadedURL)
        let ranges: [ClosedRange<Int>]
        if url.isEmpty {
            ranges = []
        } else {
            ranges = keptMoments
                .filter { Self.trimmedURL($0.enclosureURL) == url }
                .map { $0.startMilliseconds...max($0.startMilliseconds, $0.endMilliseconds) }
        }
        let rangesChanged = lyricsView.keptRanges != ranges
        lyricsView.keptRanges = ranges
        if !rangesChanged {
            // Identities/sources can change while covered ranges stay equal.
            lyricsView.reloadLineActions()
        }
    }

    private func isSessionCurrent(_ session: MomentsWriteSession) -> Bool {
        session == keptMomentsSession
            && session == momentWriteQueue.currentSession()
            && momentWriteQueue.isCurrent(session)
    }

    private func reloadKeptMoments() async {
        let scope = context.auth.currentUID ?? ""
        let generation = context.auth.authGeneration
        let session = MomentsWriteSession(ownerScope: scope, generation: generation)
        if scope != keptMomentsScope || session != keptMomentsSession {
            keptMomentsScope = scope
            keptMomentsSession = session
            keptMoments = []
            syncKeptMarks()
            refreshStripKept()
        }
        guard context.momentsImportGate.isResolved else { return }
        do {
            let loaded = try await momentRepository.listActiveMoments(ownerScope: scope)
            guard scope == (context.auth.currentUID ?? ""),
                  generation == context.auth.authGeneration,
                  scope == keptMomentsScope,
                  session == keptMomentsSession
            else { return }
            keptMoments = loaded
        } catch {
            guard scope == (context.auth.currentUID ?? ""),
                  generation == context.auth.authGeneration,
                  scope == keptMomentsScope,
                  session == keptMomentsSession
            else { return }
            keptMoments = []
        }
        syncKeptMarks()
        refreshStripKept()
    }

    private func currentLyricLines() -> [LyricLine] {
        guard let subtitleRow else { return [] }
        // Both strings stay on the line whenever a bilingual translation is
        // loaded; the display mode only decides what is rendered/searched.
        let translationAvailable: Bool = {
            if case .ready(.bilingual)? = renderedState { return true }
            return false
        }()
        let translationSegments = translationAvailable ? translationRow?.v2Segments : nil
        var translationLRC: String? {
            guard translationAvailable else { return nil }
            return LRC.render(rawJSON: translationRow?.translation)
        }
        if let wordPayload, wordPayload.granularity == .word {
            return LyricDocument.build(
                from: wordPayload,
                translationSegments: translationSegments,
                fallbackTranslationLRC: translationLRC
            )
        }
        let mainLRC = LRC.render(rawJSON: subtitleRow.subtitle)
        return LyricDocument.parse(mainLRC: mainLRC, translationLRC: translationLRC)
    }

    // MARK: - Line selection (contiguous range)

    /// Selectable (non-gap, non-blank) rendered line indices inside `range`.
    private func selectedLineIndices(in range: ClosedRange<Int>) -> [Int] {
        LyricsSelectionMath.selectableIndices(in: range, lines: lyricsView.lines)
    }

    private func selectedLineIndices() -> [Int] {
        guard let range = lyricsView.selectedRange else { return [] }
        return selectedLineIndices(in: range)
    }

    private func bounds(for range: ClosedRange<Int>) -> (start: Int, end: Int, lineCount: Int)? {
        let indices = selectedLineIndices(in: range)
        guard let first = indices.first, let last = indices.last,
              lyricsView.lines.indices.contains(first), lyricsView.lines.indices.contains(last)
        else { return nil }
        return (
            lyricsView.lines[first].startMilliseconds,
            lyricsView.lines[last].startMilliseconds,
            indices.count
        )
    }

    /// The selected line's text as the active display mode shows it (with the
    /// original fallback), for copy, share and Ask AI.
    private func lineText(_ index: Int) -> String? {
        guard lyricsView.lines.indices.contains(index), !lyricsView.lines[index].isUntranscribedGap else { return nil }
        let text = lyricsView.lines[index].displayedText(display)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// Joined displayed text of the selected non-gap lines.
    func selectedDisplayedText() -> String? {
        let parts = selectedLineIndices().compactMap { lineText($0) }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    /// Joined source-language quote for a new Moment (gaps and blank spacers
    /// skipped).
    func selectedMomentText() -> String? {
        let parts = selectedLineIndices().compactMap { index -> String? in
            let text = lyricsView.lines[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    /// Joined translation snapshot of the selected lines, when any selected
    /// line carries a translation.
    func selectedTranslationSnapshot() -> String? {
        let parts = selectedLineIndices().compactMap { index -> String? in
            let line = lyricsView.lines[index]
            guard line.hasTranslationText, let translation = line.translation else { return nil }
            let trimmed = translation.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return parts.isEmpty ? nil : parts.joined(separator: "\n")
    }

    /// The strip follows the selection: it rises in with the first line,
    /// updates its range summary pill and Keep/Edit label on every change,
    /// and sinks out on clear.
    private func selectionChanged(_ range: ClosedRange<Int>?) {
        // "Back to now" steps aside while a passage is selected.
        UIView.animate(withDuration: 0.2) { self.capsule.alpha = range == nil ? 1 : 0 }
        guard let range, let bounds = bounds(for: range) else {
            selectionStrip.setShown(false)
            return
        }
        selectionStrip.setSummary(
            lineCount: bounds.lineCount,
            startMilliseconds: bounds.start,
            endMilliseconds: bounds.end,
            animated: selectionStrip.isShown
        )
        refreshStripKept()
        selectionStrip.setShown(true)
    }

    private func refreshStripKept() {
        guard let range = lyricsView.selectedRange, bounds(for: range) != nil else { return }
        let existing = momentMatchingSelection()
        selectionStrip.setKeep(
            existing == nil ? .keep : .edit,
            enabled: momentSource() != nil
        )
    }

    private func isKept(_ index: Int) -> Bool {
        guard lyricsView.lines.indices.contains(index),
              !lyricsView.lines[index].isUntranscribedGap,
              let url = loadedURL
        else { return false }
        let trimmed = Self.trimmedURL(url)
        let start = lyricsView.lines[index].startMilliseconds
        return keptMoments.contains {
            Self.trimmedURL($0.enclosureURL) == trimmed
                && $0.startMilliseconds <= start && start <= $0.endMilliseconds
        }
    }

    static func isTranscriptMomentSource(_ source: AnycastKit.MomentSource) -> Bool {
        source == .transcript || source == .migrated
    }

    /// Pure seam: transcript-line Moments matching the exact episode and
    /// inclusive `[start, end]` bounds, excluding summary quotes.
    static func transcriptMomentCandidates(
        episodeURL: String,
        startMilliseconds: Int,
        endMilliseconds: Int,
        in moments: [Moment]
    ) -> [Moment] {
        let url = trimmedURL(episodeURL)
        return moments.filter {
            Self.trimmedURL($0.enclosureURL) == url
                && isTranscriptMomentSource($0.source)
                && $0.startMilliseconds == startMilliseconds
                && $0.endMilliseconds == endMilliseconds
        }
    }

    /// Pure seam: transcript-line Moments covering a timestamp, excluding
    /// summary quotes.
    static func transcriptMomentsCovering(
        episodeURL: String,
        milliseconds: Int,
        in moments: [Moment]
    ) -> [Moment] {
        let url = trimmedURL(episodeURL)
        return moments.filter {
            Self.trimmedURL($0.enclosureURL) == url
                && isTranscriptMomentSource($0.source)
                && $0.startMilliseconds <= milliseconds
                && milliseconds <= $0.endMilliseconds
        }
    }

    private func transcriptMomentsCoveringLine(at index: Int) -> [Moment] {
        guard lyricsView.lines.indices.contains(index),
              !lyricsView.lines[index].isUntranscribedGap,
              let url = loadedURL
        else { return [] }
        return Self.transcriptMomentsCovering(
            episodeURL: url,
            milliseconds: lyricsView.lines[index].startMilliseconds,
            in: keptMoments
        )
    }

    /// The transcript-line Moment exactly matching a single line's timestamp,
    /// used by the legacy single-line toggle and never summary quotes.
    private func singleLineTranscriptMoment(at index: Int) -> Moment? {
        guard lyricsView.lines.indices.contains(index),
              !lyricsView.lines[index].isUntranscribedGap,
              let url = loadedURL
        else { return nil }
        let start = lyricsView.lines[index].startMilliseconds
        return Self.transcriptMomentCandidates(
            episodeURL: url,
            startMilliseconds: start,
            endMilliseconds: start,
            in: keptMoments
        ).first
    }

    /// The active transcript Moment whose exact `[start, end]` bounds match
    /// the current selection on the loaded episode in this owner scope.
    private func momentMatchingSelection() -> Moment? {
        guard let range = lyricsView.selectedRange,
              let bounds = bounds(for: range),
              let source = momentSource()
        else { return nil }
        return Self.transcriptMomentCandidates(
            episodeURL: source.enclosureURL,
            startMilliseconds: bounds.start,
            endMilliseconds: bounds.end,
            in: keptMoments
        ).first
    }

    private func copySelection() {
        guard let text = selectedDisplayedText() else { return }
        UIPasteboard.general.string = text
        showToast("Copied")
    }

    private func shareSelection() {
        guard let range = lyricsView.selectedRange,
              let bounds = bounds(for: range),
              let source = momentSource()
        else { return }
        let lines = selectedLineIndices().compactMap { index -> QuoteShareCardLine? in
            let line = lyricsView.lines[index]
            let original = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let translation = line.hasTranslationText
                ? line.translation?.trimmingCharacters(in: .whitespacesAndNewlines)
                : nil
            guard !original.isEmpty || (translation?.isEmpty == false) else { return nil }
            return QuoteShareCardLine(
                original: original,
                translation: (translation?.isEmpty == false) ? translation : nil
            )
        }
        guard !lines.isEmpty else { return }
        Haptics.tap()
        let model = QuoteShareCardModel(
            showTitle: source.showTitle,
            episodeTitle: source.episodeTitle,
            artworkURL: source.artworkURL,
            lines: lines,
            note: nil,
            includeNote: false,
            languageMode: QuoteShareCardLanguageMode(rawValue: display.mode.rawValue) ?? .original,
            translationFirst: display.translationFirst,
            startMilliseconds: bounds.start,
            endMilliseconds: bounds.end,
            rssFeedURL: source.rssFeedURL,
            enclosureURL: source.enclosureURL,
            resolvedShortLink: nil,
            template: .cover
        )
        let sheet = QuoteShareSheetViewController(context: context, model: model)
        topMostPresented().present(sheet, animated: true)
    }

    /// VoiceOver single-line Share action opens the same card sheet for the
    /// line at `index`.
    private func shareLine(at index: Int) {
        guard let source = momentSource(),
              lyricsView.lines.indices.contains(index),
              let text = lineText(index)
        else { return }
        let line = lyricsView.lines[index]
        let original = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let translation = line.hasTranslationText
            ? line.translation?.trimmingCharacters(in: .whitespacesAndNewlines)
            : nil
        let cardLine = QuoteShareCardLine(
            original: original.isEmpty ? text : original,
            translation: (translation?.isEmpty == false) ? translation : nil
        )
        let start = line.startMilliseconds
        let model = QuoteShareCardModel(
            showTitle: source.showTitle,
            episodeTitle: source.episodeTitle,
            artworkURL: source.artworkURL,
            lines: [cardLine],
            languageMode: QuoteShareCardLanguageMode(rawValue: display.mode.rawValue) ?? .original,
            translationFirst: display.translationFirst,
            startMilliseconds: start,
            endMilliseconds: start,
            rssFeedURL: source.rssFeedURL,
            enclosureURL: source.enclosureURL,
            resolvedShortLink: nil,
            template: .cover
        )
        let sheet = QuoteShareSheetViewController(context: context, model: model)
        topMostPresented().present(sheet, animated: true)
    }

    private func authUIDChanged() {
        if let activity = activeShareController {
            activeShareController = nil
            activeShareSession = nil
            activity.dismiss(animated: false)
        }
        if let chooser = activeMomentChooserAlert {
            activeMomentChooserAlert = nil
            chooser.dismiss(animated: false)
        }
        let session = momentWriteQueue.currentSession()
        keptMomentsSession = session
        keptMomentsScope = session.ownerScope
        keptMoments = []
        syncKeptMarks()
        lyricsView.reloadLineActions()
        refreshStripKept()
        Task { [weak self] in
            await self?.reloadKeptMoments()
        }
    }

    /// The old long-press menu's functions, for VoiceOver's actions rotor.
    func accessibilityActions(for index: Int) -> [UIAccessibilityCustomAction] {
        guard let text = lineText(index) else { return [] }
        let session = keptMomentsSession
        func action(_ name: String, _ run: @escaping () -> Void) -> UIAccessibilityCustomAction {
            UIAccessibilityCustomAction(name: name) { [weak self] _ in
                guard let self, self.isSessionCurrent(session) else { return false }
                run()
                return true
            }
        }
        let covering = transcriptMomentsCoveringLine(at: index)
        var actions: [UIAccessibilityCustomAction] = [
            action("Ask AI about this") { [weak self] in self?.openChat(quote: text) },
            action("Play from here") { [weak self] in self?.jumpToLine(index) },
        ]
        switch covering.count {
        case 0:
            actions.append(action("Keep moment") { [weak self] in
                self?.toggleMoment(at: index, session: session)
            })
        case 1:
            let existing = covering[0]
            actions.append(action("Edit moment") { [weak self] in
                self?.presentComposer(mode: .edit(existing), session: session)
            })
            actions.append(action("Remove moment") { [weak self] in
                self?.removeMoment(
                    id: existing.id,
                    session: session,
                    successToast: "Moment removed",
                    failureToast: "Couldn't remove this moment"
                )
            })
        default:
            actions.append(action("Choose Moment (\(covering.count))") { [weak self] in
                self?.presentMomentChooser(for: covering, session: session)
            })
        }
        actions.append(action("Copy") { [weak self] in
            guard let self else { return }
            UIPasteboard.general.string = text
            self.showToast("Copied")
        })
        actions.append(action("Share quote") { [weak self] in self?.shareLine(at: index) })
        return actions
    }

    /// Multiple transcript Moments can cover a shared interior line. VoiceOver
    /// opens this labeled UUID chooser instead of silently deleting the first.
    func presentMomentChooser(
        for moments: [Moment],
        session: MomentsWriteSession? = nil
    ) {
        let session = session ?? momentWriteQueue.currentSession()
        guard isSessionCurrent(session) else { return }
        let alert = UIAlertController(
            title: "Choose a Moment",
            message: "Multiple Moments cover this line.",
            preferredStyle: .actionSheet
        )
        for moment in moments {
            let uuid = moment.id.uuidString.lowercased()
            let raw = moment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let preview = raw.count > 28 ? String(raw.prefix(28)) + "…" : raw
            alert.addAction(UIAlertAction(
                title: "Edit “\(preview)” · \(uuid)",
                style: .default
            ) { [weak self] _ in
                guard let self else { return }
                self.activeMomentChooserAlert = nil
                guard self.isSessionCurrent(session) else { return }
                self.presentComposer(mode: .edit(moment), session: session)
            })
            alert.addAction(UIAlertAction(
                title: "Delete “\(preview)” · \(uuid)",
                style: .destructive
            ) { [weak self] _ in
                self?.activeMomentChooserAlert = nil
                self?.removeMoment(
                    id: moment.id,
                    session: session,
                    successToast: "Moment removed",
                    failureToast: "Couldn't remove this moment"
                )
            })
        }
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
            self?.activeMomentChooserAlert = nil
        })
        if let popover = alert.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(
                x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1
            )
            popover.permittedArrowDirections = []
        }
        activeMomentChooserAlert = alert
        topMostPresented().present(alert, animated: true)
    }

    // MARK: - Moments

    /// Pure seam for resolving the moment metadata of the shown transcript:
    /// the pinned episode (including its `rssFeedURL`) when browsing another
    /// episode, otherwise the playing episode.
    static func resolveMomentSource(
        loadedURL: String?,
        pinned: TranscriptBrowseTarget?,
        currentEpisode: PlaylistEpisodeRow?
    ) -> MomentSource? {
        let url = trimmedURL(loadedURL)
        guard !url.isEmpty else { return nil }
        if let pinned, trimmedURL(pinned.enclosureURL) == url {
            let trimmedFeed = pinned.rssFeedURL?.trimmingCharacters(in: .whitespacesAndNewlines)
            return MomentSource(
                enclosureURL: url,
                rssFeedURL: (trimmedFeed?.isEmpty == false) ? trimmedFeed : nil,
                episodeTitle: pinned.title,
                showTitle: pinned.channelTitle ?? "",
                artworkURL: pinned.imageURL
            )
        }
        if let episode = currentEpisode, trimmedURL(episode.enclosureUrl) == url {
            let trimmedFeed = episode.rssFeedUrl?.trimmingCharacters(in: .whitespacesAndNewlines)
            return MomentSource(
                enclosureURL: url,
                rssFeedURL: (trimmedFeed?.isEmpty == false) ? trimmedFeed : nil,
                episodeTitle: episode.title ?? "",
                showTitle: episode.channelTitle ?? "",
                artworkURL: episode.imageUrl
            )
        }
        return nil
    }

    /// The transcript being shown, as a moment records it: the pinned
    /// episode when browsing another one, otherwise the playing episode.
    func momentSource() -> MomentSource? {
        if let resolved = Self.resolveMomentSource(
            loadedURL: loadedURL,
            pinned: pinnedTranscript,
            currentEpisode: context.playback.currentEpisode
        ) {
            return resolved
        }
        #if DEBUG
        if demoMode, let url = loadedURL, !url.isEmpty {
            return MomentSource(
                enclosureURL: url,
                rssFeedURL: nil,
                episodeTitle: "Demo episode",
                showTitle: "Demo show",
                artworkURL: nil
            )
        }
        #endif
        return nil
    }

    /// Presents the note composer for the unified selection: an exact-range
    /// match opens that Moment by UUID for editing/deletion; any overlapping
    /// range creates a new Moment with its own UUID.
    private func keepOrEditSelection() {
        let session = momentWriteQueue.currentSession()
        guard isSessionCurrent(session) else { return }
        guard let range = lyricsView.selectedRange,
              let bounds = bounds(for: range),
              let source = momentSource()
        else { return }
        Haptics.tap()
        if let existing = momentMatchingSelection() {
            presentComposer(mode: .edit(existing), session: session)
            return
        }
        guard let text = selectedMomentText() else { return }
        let draft = Moment(
            enclosureURL: source.enclosureURL,
            rssFeedURL: source.rssFeedURL,
            episodeTitle: source.episodeTitle,
            showTitle: source.showTitle,
            artworkURL: source.artworkURL,
            startMilliseconds: bounds.start,
            endMilliseconds: bounds.end,
            text: text,
            translation: selectedTranslationSnapshot(),
            source: .transcript
        )
        presentComposer(mode: .create(draft), session: session)
    }

    private func presentComposer(
        mode: MomentNoteComposerSheetViewController.Mode,
        session: MomentsWriteSession? = nil
    ) {
        let resolvedSession = session ?? momentWriteQueue.currentSession()
        guard isSessionCurrent(resolvedSession) else { return }
        let sheet = MomentNoteComposerSheetViewController(
            context: context,
            mode: mode,
            writeQueue: momentWriteQueue,
            session: resolvedSession,
            onFinish: { [weak self] in
                self?.lyricsView.clearSelection()
                Task { [weak self] in await self?.reloadKeptMoments() }
            }
        )
        topMostPresented().present(sheet, animated: true)
    }

    /// Removes one Moment strictly by UUID, reporting after commit.
    private func removeMoment(
        id: UUID,
        session: MomentsWriteSession? = nil,
        successToast: String,
        failureToast: String
    ) {
        let resolvedSession = session ?? momentWriteQueue.currentSession()
        guard isSessionCurrent(resolvedSession) else {
            showToast(failureToast)
            return
        }
        let task = momentWriteQueue.remove(id: id, session: resolvedSession)
        Task { @MainActor [weak self] in
            let result = await task.value
            guard let self else { return }
            switch result {
            case .success(let removed):
                self.showToast(removed ? successToast : failureToast)
            case .failure:
                self.showToast(failureToast)
            }
            await self.reloadKeptMoments()
        }
    }

    /// Single-line compatibility entry used by legacy call sites and tests;
    /// mutations still resolve the stored Moment's UUID and never delete by
    /// start timestamp alone.
    func toggleMoment(at index: Int) {
        toggleMoment(at: index, session: momentWriteQueue.currentSession())
    }

    private func toggleMoment(at index: Int, session: MomentsWriteSession) {
        guard isSessionCurrent(session) else { return }
        guard lyricsView.lines.indices.contains(index), let source = momentSource() else { return }
        let line = lyricsView.lines[index]
        guard !line.isUntranscribedGap else { return }
        Haptics.tap()
        guard context.momentsImportGate.isResolved else {
            showToast("Couldn't keep this moment")
            return
        }
        if let existing = singleLineTranscriptMoment(at: index) {
            removeMoment(
                id: existing.id,
                session: session,
                successToast: "Moment removed",
                failureToast: "Couldn't remove this moment"
            )
            return
        }
        let moment = Moment(
            enclosureURL: source.enclosureURL,
            rssFeedURL: source.rssFeedURL,
            episodeTitle: source.episodeTitle,
            showTitle: source.showTitle,
            artworkURL: source.artworkURL,
            startMilliseconds: line.startMilliseconds,
            endMilliseconds: line.startMilliseconds,
            text: line.text.trimmingCharacters(in: .whitespacesAndNewlines),
            translation: line.translation,
            source: .transcript
        )
        let task = momentWriteQueue.add(moment, session: session)
        Task { @MainActor [weak self] in
            let result = await task.value
            guard let self else { return }
            switch result {
            case .success(let addResult):
                switch addResult {
                case .added:
                    self.showToast("Moment kept")
                case .duplicate:
                    self.showToast("Moment already kept")
                case .failed:
                    self.showToast("Couldn't keep this moment")
                }
            case .failure:
                self.showToast("Couldn't keep this moment")
            }
            await self.reloadKeptMoments()
        }
    }

    // MARK: - ••• menu

    private func moreMenuElements() -> [UIMenuElement] {
        let enabled: UIMenuElement.Attributes = isReady ? [] : .disabled
        var elements: [UIMenuElement] = [
            UIAction(
                title: "Find in transcript", image: AppIcons.search, attributes: enabled
            ) { [weak self] _ in
                self?.openFindBar(focus: true)
            },
            displayMenu(attributes: enabled),
            UIAction(
                title: "Episode Summary",
                image: AppIcons.summary,
                attributes: isReady && momentSource() != nil ? [] : .disabled
            ) { [weak self] _ in
                self?.openSummary()
            },
        ]
        elements.append(UIAction(
            title: "Copy transcript", image: AppIcons.copy, attributes: enabled
        ) { [weak self] _ in
            guard let self else { return }
            UIPasteboard.general.string = LyricDocument.plainText(
                lines: self.lyricsView.lines, display: self.display
            )
            self.showToast("Copied")
        })
        elements.append(UIAction(
            title: "Export subtitles", image: AppIcons.exportFile, attributes: enabled
        ) { [weak self] _ in
            self?.exportTranscript()
        })
        return elements
    }

    /// `Display` submenu: the three modes plus the bilingual-only order
    /// toggle. Native checkmarks show the active choice; “Translation on top”
    /// is disabled outside Bilingual (it only affects that mode).
    private func displayMenu(attributes: UIMenuElement.Attributes) -> UIMenu {
        let modeActions = TranscriptDisplayMode.allCases.map { mode in
            UIAction(
                title: Self.displayModeTitle(mode),
                attributes: attributes,
                state: display.mode == mode ? .on : .off
            ) { [weak self] _ in
                guard let self else { return }
                var updated = self.display
                updated.mode = mode
                self.applyDisplay(updated)
            }
        }
        let topAttributes: UIMenuElement.Attributes =
            attributes.isEmpty && display.mode == .bilingual && hasLoadedTranslation
            ? []
            : .disabled
        let topToggle = UIAction(
            title: "Translation on top",
            attributes: topAttributes,
            state: display.translationFirst ? .on : .off
        ) { [weak self] _ in
            guard let self else { return }
            var updated = self.display
            updated.translationFirst.toggle()
            self.applyDisplay(updated)
        }
        return UIMenu(
            title: "Display",
            children: modeActions + [UIMenu(options: .displayInline, children: [topToggle])]
        )
    }

    private static func displayModeTitle(_ mode: TranscriptDisplayMode) -> String {
        switch mode {
        case .original: return "Original"
        case .bilingual: return "Bilingual"
        case .translation: return "Translation only"
        }
    }

    /// True once a translated row for the shown episode actually exists; the
    /// order toggle is meaningless (and disabled) without one.
    private var hasLoadedTranslation: Bool {
        guard case .ready(.bilingual)? = renderedState else { return false }
        guard let translationRow else { return false }
        return !(translationRow.translation ?? "").isEmpty
    }

    /// Applies a display choice to rendering, the active find query and the
    /// persisted preference. The underlying document is untouched.
    private func applyDisplay(_ preferences: TranscriptDisplayPreferences) {
        guard preferences != display else { return }
        display = preferences
        displayStore.save(preferences)
        lyricsView.setDisplay(preferences)
        // Re-evaluate immediately: matches may now live in hidden text (or
        // hidden text may have been the only match).
        updateFindState()
        updateCapsule()
    }

    private func showToast(_ text: String) {
        guard let window = view.window else { return }
        ToastPresenter.shared.show(text, in: window, duration: 2)
    }

    // MARK: - Episode summary

    /// Summarizes the transcript currently on screen (including a pinned
    /// browse target) and opens the reusable summary sheet.
    private func openSummary() {
        guard isReady, let source = momentSource() else { return }
        let episode = EpisodeSummaryEpisode(
            enclosureURL: source.enclosureURL,
            rssFeedURL: source.rssFeedURL,
            title: source.episodeTitle,
            showTitle: source.showTitle,
            artworkURL: source.artworkURL,
            detectedLanguage: subtitleRow?.language
        )
        let sheet = EpisodeSummarySheetViewController(
            context: context,
            episode: episode,
            momentRepository: momentRepository,
            momentWriteQueue: momentWriteQueue,
            onJumpToMilliseconds: { [weak self] milliseconds in
                self?.handleSheetJump(toMilliseconds: milliseconds)
            }
        )
        AppSheets.presentExpand(
            sheet, from: topMostPresented(), detents: [.medium(), .large()]
        )
    }

    /// A jump from a player sheet (chat citation or summary chapter). While
    /// browsing another episode, adopt it first and keep the cross-episode
    /// Undo; otherwise jump in place.
    private func handleSheetJump(toMilliseconds milliseconds: Int) {
        if isBrowsingOtherEpisode {
            let origin = captureCrossEpisodeOrigin()
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard await self.adoptPinnedEpisode(startMilliseconds: milliseconds) else {
                    return
                }
                if self.isReady, !self.lyricsView.lines.isEmpty {
                    let target = LyricDocument.targetLineIndex(
                        lines: self.lyricsView.lines, targetMilliseconds: milliseconds
                    ) ?? LyricDocument.activeLineIndex(
                        lines: self.lyricsView.lines, positionMilliseconds: milliseconds
                    )
                    self.lyricsView.jump(toLine: target, scrollsToAnchor: true)
                }
                if let origin {
                    self.jumpUndo.recordCrossEpisode(
                        previous: origin.previous,
                        adopt: origin.adopt,
                        to: milliseconds
                    )
                }
            }
        } else {
            jump(toMilliseconds: milliseconds)
        }
    }

    // MARK: - Actions

    /// Opens the chat sheet. `quote` (a selected transcript line) shows as a
    /// chip above the input; the chat asks for the current line lazily so a
    /// quick-ask can quote what is playing.
    func openChat(quote: String? = nil) {
        let pinned = isBrowsingOtherEpisode ? pinnedTranscript : nil
        let chat = ChatViewController(
            context: context,
            episodeTitle: pinned?.title,
            enclosureURL: pinned?.enclosureURL,
            quote: quote,
            currentLineProvider: { [weak self] in
                guard let self else { return nil }
                return self.lineText(self.lyricsView.activeIndex)
            },
            onJump: { [weak self] milliseconds in
                self?.handleSheetJump(toMilliseconds: milliseconds)
            }
        )
        AppSheets.presentExpand(chat, from: topMostPresented())
    }

    /// K21: exported file is a `.txt` carrying the LRC body; the text is
    /// assembled by the G4-pinned `ExportText` builder, the file name by
    /// the K29 sanitizer.
    private func exportTranscript() {
        guard let episode = context.playback.currentEpisode,
              let subtitleRow
        else { return }

        let mainLRC = LRC.render(rawJSON: subtitleRow.subtitle)
        let translationAvailable: Bool = {
            if case .ready(.bilingual)? = renderedState { return true }
            return false
        }()
        let translationLRC = translationAvailable
            ? LRC.render(rawJSON: translationRow?.translation)
            : ""
        let hasTranslation = !translationLRC.isEmpty

        // The exported body follows the active display mode (and its order),
        // falling back to the original whenever no translation exists.
        let primaryLyric: String
        let secondaryLyric: String?
        let secondaryLabel: String
        switch display.mode {
        case .original:
            primaryLyric = mainLRC
            secondaryLyric = nil
            secondaryLabel = "Translation"
        case .translation:
            primaryLyric = hasTranslation ? translationLRC : mainLRC
            secondaryLyric = nil
            secondaryLabel = "Translation"
        case .bilingual where hasTranslation && display.translationFirst:
            primaryLyric = translationLRC
            secondaryLyric = mainLRC
            secondaryLabel = "Original"
        case .bilingual:
            primaryLyric = mainLRC
            secondaryLyric = hasTranslation ? translationLRC : nil
            secondaryLabel = "Translation"
        }

        let subject = ExportText.deriveSubject(
            title: episode.title, channelTitle: episode.channelTitle
        )
        let text = ExportText.build(
            title: episode.title,
            channelTitle: episode.channelTitle,
            primaryLyric: primaryLyric,
            secondaryLyric: secondaryLyric,
            secondaryLabel: secondaryLabel
        )
        let fileName = ExportText.sanitizedFileName(fromSubject: subject)
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(fileName).txt")
        do {
            try text.write(to: fileURL, atomically: true, encoding: .utf8)
        } catch {
            // The same user-triggered error surface as generateTranscript
            // (K27): a failed export write must not fail silently.
            if let window = view.window {
                ToastPresenter.shared.show("Failed to export transcript", in: window, duration: 3)
            }
            return
        }

        let activity = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
        activeShareController = activity
        activeShareSession = momentWriteQueue.currentSession()
        activity.completionWithItemsHandler = { [weak self, weak activity] _, _, _, _ in
            Task { @MainActor in
                guard let self, self.activeShareController === activity else { return }
                self.activeShareController = nil
                self.activeShareSession = nil
            }
        }
        topMostPresented().present(activity, animated: true)
    }

    // MARK: - DEBUG rendering demo

    #if DEBUG
    /// Visual-check hook: `simctl launch <udid> <bundle> -t5-demo-lyrics`
    /// injects a fixed bilingual document and drives a synthetic position
    /// so the lyrics renderer can be screenshot without seeded data. No
    /// effect on production paths.
    private func configureDemoIfRequested() {
        guard ProcessInfo.processInfo.arguments.contains("-t5-demo-lyrics") else { return }
        activateDemoDocument()
    }

    /// DEBUG-only demo injection shared with the hosted visual smoke test
    /// (AnycastAppTests/Subtitles/SubtitlesDemoSmokeTests.swift).
    func activateDemoDocument() {
        demoMode = true
        // The demo document is a pinned bilingual fixture; ignore (and leave
        // untouched) the user's persisted display choice so screenshots and
        // hosted smoke probes stay deterministic.
        display = TranscriptDisplayPreferences()
        lyricsView.setDisplay(display)
        loadedURL = "demo://t5"
        subtitleRow = SubtitleRow(
            enclosureUrl: loadedURL,
            status: "succeeded",
            subtitle: Self.demoSegmentsJSON,
            language: "en",
            summary: nil
        )
        rowPhase = .loaded
        translationRow = TranslationRow(
            enclosureUrl: loadedURL,
            status: "succeeded",
            translation: Self.demoTranslationJSON,
            language: "zh"
        )
        translationRowPhase = .loaded

        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.demoPositionMilliseconds += 3_000
                self.lyricsView.setProgress(positionMilliseconds: self.demoPositionMilliseconds)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        demoTimer = timer
        refreshState()
    }

    /// Whether the ready-state lyrics area is on screen (smoke-test probe).
    var demoIsRenderingLyrics: Bool {
        renderedState == .ready(translation: .bilingual)
    }

    /// The status capsule's current content id (smoke-test probe).
    var demoCapsuleID: String? { capsule.currentID }

    /// Applies a display choice through the same path as the menu (test hook).
    func setDisplayForTests(_ preferences: TranscriptDisplayPreferences) {
        applyDisplay(preferences)
    }

    /// Taps a lyric line as the user would (smoke-test hook).
    func demoTapLine(_ index: Int) { lyricsView.onTapLine?(index) }

    /// Lyric lines on screen (smoke-test probe).
    var demoLines: [LyricLine] { lyricsView.lines }

    /// The lyrics list itself (visual-check probe).
    var demoLyricsView: LyricsView { lyricsView }

    /// 60 four-second segments so the demo list scrolls well past a
    /// viewport (the first lines are fixed samples of the styles).
    private static let demoSegmentCount = 60

    private static let demoSegmentsJSON: String = demoJSON { index in
        switch index {
        case 0: "Welcome to the demo transcript."
        case 1: "This line is longer so the active style can be observed."
        case 2: "Drag the lyrics to stop following and see Back to now."
        case 3: "Tapping a line jumps there and offers Undo."
        default: "Demo line \(index + 1): the transcript follows the active line as it plays."
        }
    }

    private static let demoTranslationJSON: String = demoJSON { index in
        "演示字幕第 \(index + 1) 行：字幕跟随当前播放行。"
    }

    private static func demoJSON(_ text: (Int) -> String) -> String {
        let segments = (0..<demoSegmentCount).map { index in
            "{\"start\":\(Double(index) * 4),\"end\":\(Double(index + 1) * 4),\"text\":\"\(text(index))\"}"
        }
        return "[\(segments.joined(separator: ","))]"
    }
    #endif
}
