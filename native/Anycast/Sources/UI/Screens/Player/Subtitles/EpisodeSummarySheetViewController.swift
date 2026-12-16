import UIKit
import AnycastKit

/// The episode summary sheet: a structured read of a finished transcript —
/// TL;DR, overview, chapters, key takeaways and notable quotes — over the
/// player's always-dark palette. Chapters and timestamp badges jump playback
/// and the transcript page; quotes can be kept as moments.
///
/// The data and polling live in `EpisodeSummaryViewModel`; this controller
/// only renders its state, so the future three-page player can present the
/// same model in its own chrome.
final class EpisodeSummarySheetViewController: UIViewController {

    private enum Layout {
        static let horizontal: CGFloat = Spacing.sheetContent
        static let headerTop: CGFloat = Spacing.md
        static let headerBottom: CGFloat = Spacing.gap
        static let sectionGap: CGFloat = Spacing.sectionGap
        static let sectionHeaderGap: CGFloat = Spacing.gap
        static let cardRadius: CGFloat = Radius.card
        static let loadingMinHeight: CGFloat = 180
        static let errorMinHeight: CGFloat = 220
    }

    private let context: UIContext
    private let episode: EpisodeSummaryEpisode
    private let viewModel: EpisodeSummaryViewModel
    private let momentRepository: MomentRepository
    private let momentWriteQueue: MomentsWriteQueue
    private var loadedMomentsSession: MomentsWriteSession?
    private var moments: [Moment] = []
    private var momentsOwnerScope: String = ""
    private var uidObserverToken: UUID?
    private let onJumpToMilliseconds: ((Int) -> Void)?
    private let onSignIn: (() -> Void)?

    // MARK: Chrome

    private let headerView = UIView()
    private let titleLabel = UILabel()
    private let episodeLabel = UILabel()
    private let closeButton = AnycastIconButton(
        style: .tonal, icon: AppIcons.close, accessibilityLabel: "Close"
    )
    private let scrollView = UIScrollView()
    private let contentStack = UIStackView()

    // MARK: State

    private let stateLoop = ObservationLoop()
    private var momentObserver: NSObjectProtocol?
    private var loadTask: Task<Void, Never>?
    private var quoteRows: [(quote: V2SummaryQuote, row: SummaryQuoteRow)] = []
    /// Last state painted. Repeated poll ticks keep `.loading(isPolling: true)`
    /// identical, and must not tear down and recreate the spinner.
    private var renderedState: EpisodeSummaryViewModel.State?

    init(
        context: UIContext,
        episode: EpisodeSummaryEpisode,
        momentRepository: MomentRepository? = nil,
        momentWriteQueue: MomentsWriteQueue? = nil,
        viewModel: EpisodeSummaryViewModel? = nil,
        onJumpToMilliseconds: ((Int) -> Void)? = nil,
        onSignIn: (() -> Void)? = nil
    ) {
        self.context = context
        self.episode = episode
        let resolvedRepository: MomentRepository
        let resolvedQueue: MomentsWriteQueue
        if let momentWriteQueue {
            resolvedQueue = momentWriteQueue
            if let momentRepository,
               momentRepository.database === momentWriteQueue.repository.database {
                resolvedRepository = momentRepository
            } else {
                resolvedRepository = momentWriteQueue.repository
            }
        } else if let momentRepository {
            resolvedRepository = momentRepository
            if momentRepository.database === context.momentRepository.database {
                resolvedQueue = context.momentsWriteQueue
            } else {
                resolvedQueue = MomentsWriteQueue(
                    repository: momentRepository,
                    auth: context.auth,
                    importGate: context.momentsImportGate
                )
            }
        } else {
            resolvedRepository = context.momentRepository
            resolvedQueue = context.momentsWriteQueue
        }
        self.momentRepository = resolvedRepository
        self.momentWriteQueue = resolvedQueue
        self.onJumpToMilliseconds = onJumpToMilliseconds
        self.onSignIn = onSignIn

        let targetLanguage: @MainActor () -> String = { [weak context] in
            context?.settingsBox.current.targetLanguage ?? ""
        }
        let detectedLanguage = episode.detectedLanguage
        self.viewModel = viewModel ?? EpisodeSummaryViewModel(
            transport: APIClientSummaryTransport(api: context.api),
            store: context.summaryStore,
            enclosureURL: episode.enclosureURL,
            targetLanguage: targetLanguage,
            detectedLanguage: { detectedLanguage }
        )
        super.init(nibName: nil, bundle: nil)
        overrideUserInterfaceStyle = .dark
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        Theme.installPlayerBase(on: view)
        buildHeader()
        buildScroll()
        observeState()
        momentObserver = NotificationCenter.default.addObserver(
            forName: MomentRepository.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.reloadMoments()
            }
        }
        uidObserverToken = context.auth.addUIDObserver { [weak self] _ in
            self?.invalidateMomentsForOwnerChange()
        }
        Task { [weak self] in
            await self?.reloadMoments()
        }
        render()
        loadTask = Task { [weak self] in
            await self?.viewModel.load()
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || navigationController?.isBeingDismissed == true {
            loadTask?.cancel()
            viewModel.cancel()
        }
    }

    deinit {
        // UI teardown runs on the main thread; the observer token is not
        // Sendable so the access goes through an isolated assertion.
        MainActor.assumeIsolated {
            if let momentObserver {
                NotificationCenter.default.removeObserver(momentObserver)
            }
            if let uidObserverToken {
                context.auth.removeUIDObserver(uidObserverToken)
            }
            // A parent-driven teardown (the player sheet dismissing under us)
            // must stop the summary poll immediately, not run to its cap.
            loadTask?.cancel()
            viewModel.cancel()
        }
    }

    // MARK: - Chrome

    private func buildHeader() {
        headerView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(headerView)

        titleLabel.text = "Episode Summary"
        titleLabel.font = TypographyV2.emphasis.font(traits: traitCollection)
        titleLabel.textColor = Theme.playerText
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 1

        episodeLabel.text = episode.title
        episodeLabel.font = TypographyV2.meta.font(traits: traitCollection)
        episodeLabel.textColor = Theme.playerSecondary
        episodeLabel.adjustsFontForContentSizeCategory = true
        episodeLabel.numberOfLines = 2

        let titles = UIStackView(arrangedSubviews: [titleLabel, episodeLabel])
        titles.axis = .vertical
        titles.spacing = Spacing.xxs
        titles.translatesAutoresizingMaskIntoConstraints = false
        headerView.addSubview(titles)
        headerView.addSubview(closeButton)

        closeButton.addAction(
            UIAction { [weak self] _ in self?.dismiss(animated: true) },
            for: .touchUpInside
        )

        NSLayoutConstraint.activate([
            headerView.topAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.topAnchor, constant: Layout.headerTop
            ),
            headerView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            headerView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            titles.leadingAnchor.constraint(
                equalTo: headerView.leadingAnchor, constant: Layout.horizontal
            ),
            titles.topAnchor.constraint(equalTo: headerView.topAnchor),
            titles.bottomAnchor.constraint(equalTo: headerView.bottomAnchor),
            titles.trailingAnchor.constraint(
                lessThanOrEqualTo: closeButton.leadingAnchor, constant: -Spacing.gap
            ),
            closeButton.trailingAnchor.constraint(
                equalTo: headerView.trailingAnchor, constant: -Layout.horizontal
            ),
            closeButton.centerYAnchor.constraint(equalTo: titles.centerYAnchor),
        ])
    }

    private func buildScroll() {
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.alwaysBounceVertical = true
        scrollView.showsVerticalScrollIndicator = false
        view.addSubview(scrollView)

        contentStack.axis = .vertical
        contentStack.spacing = Layout.sectionGap
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(contentStack)

        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(
                equalTo: headerView.bottomAnchor, constant: Layout.headerBottom
            ),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            contentStack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            contentStack.bottomAnchor.constraint(
                equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -Spacing.xl
            ),
            contentStack.leadingAnchor.constraint(
                equalTo: scrollView.contentLayoutGuide.leadingAnchor,
                constant: Layout.horizontal
            ),
            contentStack.trailingAnchor.constraint(
                equalTo: scrollView.contentLayoutGuide.trailingAnchor,
                constant: -Layout.horizontal
            ),
            contentStack.widthAnchor.constraint(
                equalTo: scrollView.frameLayoutGuide.widthAnchor,
                constant: -2 * Layout.horizontal
            ),
        ])
    }

    private func observeState() {
        stateLoop.track(
            read: { [weak self] in _ = self?.viewModel.state },
            onChange: { [weak self] in self?.render() }
        )
    }

    // MARK: - Rendering

    private func render() {
        let state = viewModel.state
        guard renderedState != state else { return }
        renderedState = state
        quoteRows.removeAll()
        contentStack.arrangedSubviews.forEach {
            contentStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }

        switch state {
        case .idle:
            contentStack.addArrangedSubview(makeLoadingView())
        case .loading(let isPolling):
            let view = makeLoadingView()
            view.accessibilityValue = isPolling ? "Checking progress" : nil
            contentStack.addArrangedSubview(view)
        case .loaded(let payload):
            addSections(for: payload)
        case .failed(let message, let requiresLogin, let retryable):
            contentStack.addArrangedSubview(
                makeErrorView(message: message, requiresLogin: requiresLogin, retryable: retryable)
            )
        }
    }

    private func addSections(for payload: V2SummaryPayload) {
        let tldr = payload.tldr.trimmingCharacters(in: .whitespacesAndNewlines)
        if !tldr.isEmpty {
            let card = makeCard(
                background: Theme.primary.withAlphaComponent(0.12),
                content: [makeBodyLabel(tldr, color: Theme.playerText)]
            )
            let section = makeSection(title: "TL;DR", tint: Theme.primary, content: [card])
            contentStack.addArrangedSubview(section)
            section.accessibilityIdentifier = "summary-tldr"
        }

        let overview = payload.overview.trimmingCharacters(in: .whitespacesAndNewlines)
        if !overview.isEmpty, overview != tldr {
            contentStack.addArrangedSubview(makeSection(
                title: "Overview",
                content: [makeBodyLabel(overview, color: Theme.playerSecondary)]
            ))
        }

        if !payload.chapters.isEmpty {
            var rows: [UIView] = []
            for (index, chapter) in payload.chapters.enumerated() {
                if index > 0 { rows.append(makeDivider()) }
                let row = SummaryChapterRow(chapter: chapter)
                row.onJump = { [weak self] seconds in self?.jump(toSeconds: seconds) }
                rows.append(row)
            }
            let plate = makePlate(rows)
            contentStack.addArrangedSubview(makeSection(title: "Chapters", content: [plate]))
        }

        if !payload.takeaways.isEmpty {
            var rows: [UIView] = []
            for (index, takeaway) in payload.takeaways.enumerated() {
                if index > 0 { rows.append(makeDivider()) }
                let row = SummaryTakeawayRow(takeaway: takeaway)
                row.onJump = { [weak self] seconds in self?.jump(toSeconds: seconds) }
                rows.append(row)
            }
            let plate = makePlate(rows)
            contentStack.addArrangedSubview(makeSection(title: "Key Takeaways", content: [plate]))
        }

        if !payload.quotes.isEmpty {
            var rows: [UIView] = []
            for (index, quote) in payload.quotes.enumerated() {
                if index > 0 { rows.append(makeDivider()) }
                let row = SummaryQuoteRow(quote: quote)
                let canToggle = isMomentsSessionReady
                row.isKeepEnabled = canToggle
                row.isKept = canToggle && EpisodeSummaryMomentFactory.existingMoment(
                    for: quote, episode: episode, in: moments
                ) != nil
                row.onJump = { [weak self] seconds in self?.jump(toSeconds: seconds) }
                row.onKeep = { [weak self] in self?.toggleMoment(quote) }
                row.onShare = { [weak self] in self?.shareQuote(quote) }
                quoteRows.append((quote, row))
                rows.append(row)
            }
            let plate = makePlate(rows)
            contentStack.addArrangedSubview(makeSection(title: "Notable Quotes", content: [plate]))
        }

        if contentStack.arrangedSubviews.isEmpty {
            let label = makeBodyLabel("This episode has no summary details.", color: Theme.playerSecondary)
            label.textAlignment = .center
            contentStack.addArrangedSubview(label)
        }
    }

    private func makeSection(
        title: String,
        tint: UIColor = Theme.playerText,
        content: [UIView]
    ) -> UIStackView {
        let header = UILabel()
        header.text = title
        header.font = TypographyV2.emphasis.font(traits: traitCollection)
        header.textColor = tint
        header.adjustsFontForContentSizeCategory = true
        header.numberOfLines = 0
        header.accessibilityTraits = .header

        let stack = UIStackView(arrangedSubviews: [header] + content)
        stack.axis = .vertical
        stack.spacing = Layout.sectionHeaderGap
        return stack
    }

    private func makeBodyLabel(_ text: String, color: UIColor) -> UILabel {
        let label = UILabel()
        label.text = text
        label.font = TypographyV2.body.font(traits: traitCollection)
        label.textColor = color
        label.adjustsFontForContentSizeCategory = true
        label.numberOfLines = 0
        return label
    }

    private func makeCard(background: UIColor, content: [UIView]) -> UIView {
        let card = UIView()
        card.backgroundColor = background
        card.layer.cornerRadius = Layout.cardRadius
        card.layer.cornerCurve = .continuous
        let stack = UIStackView(arrangedSubviews: content)
        stack.axis = .vertical
        stack.spacing = Spacing.md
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

    private func makePlate(_ rows: [UIView]) -> UIView {
        makeCard(background: Theme.playerText.withAlphaComponent(0.06), content: rows)
    }

    private func makeDivider() -> UIView {
        let holder = UIView()
        let line = UIView()
        line.backgroundColor = Theme.playerText.withAlphaComponent(0.1)
        line.translatesAutoresizingMaskIntoConstraints = false
        holder.addSubview(line)
        NSLayoutConstraint.activate([
            holder.heightAnchor.constraint(equalToConstant: Spacing.hairline),
            line.topAnchor.constraint(equalTo: holder.topAnchor),
            line.bottomAnchor.constraint(equalTo: holder.bottomAnchor),
            line.leadingAnchor.constraint(equalTo: holder.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: holder.trailingAnchor),
        ])
        return holder
    }

    private func makeLoadingView() -> UIView {
        let host = UIView()
        host.translatesAutoresizingMaskIntoConstraints = false
        let capsule = TranscriptStatusCapsuleView()
        capsule.show(.init(
            id: "summary-loading",
            leading: .spinner,
            message: EpisodeSummaryViewModel.Copy.loading
        ))
        capsule.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(capsule)
        NSLayoutConstraint.activate([
            host.heightAnchor.constraint(greaterThanOrEqualToConstant: Layout.loadingMinHeight),
            capsule.centerXAnchor.constraint(equalTo: host.centerXAnchor),
            capsule.centerYAnchor.constraint(equalTo: host.centerYAnchor),
        ])
        return host
    }

    private func makeErrorView(
        message: String,
        requiresLogin: Bool,
        retryable: Bool
    ) -> UIView {
        let icon = UIImageView(image: AppIcons.transcriptFailed)
        icon.tintColor = Theme.playerSecondary
        icon.contentMode = .scaleAspectFit
        icon.preferredSymbolConfiguration = UIImage.SymbolConfiguration(
            pointSize: 24, weight: .regular
        )
        icon.translatesAutoresizingMaskIntoConstraints = false

        let label = makeBodyLabel(message, color: Theme.playerText)
        label.textAlignment = .center

        var views: [UIView] = [icon, label]
        let actionTitle: String?
        if requiresLogin {
            actionTitle = "Sign in"
        } else if retryable {
            actionTitle = "Try again"
        } else {
            actionTitle = nil
        }
        if let actionTitle {
            let button = makeActionButton(title: actionTitle) { [weak self] in
                guard let self else { return }
                if requiresLogin {
                    if let onSignIn = self.onSignIn {
                        onSignIn()
                    } else {
                        self.context.presentLogin()
                    }
                } else {
                    Task { await self.viewModel.retry() }
                }
            }
            views.append(button)
        }

        let stack = UIStackView(arrangedSubviews: views)
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = Spacing.gap
        stack.translatesAutoresizingMaskIntoConstraints = false

        let host = UIView()
        host.addSubview(stack)
        NSLayoutConstraint.activate([
            host.heightAnchor.constraint(greaterThanOrEqualToConstant: Layout.errorMinHeight),
            stack.centerXAnchor.constraint(equalTo: host.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: host.centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: host.leadingAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: host.trailingAnchor),
            label.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
            icon.widthAnchor.constraint(equalToConstant: 28),
            icon.heightAnchor.constraint(equalToConstant: 28),
        ])
        return host
    }

    private func makeActionButton(title: String, action: @escaping () -> Void) -> UIButton {
        var configuration = UIButton.Configuration.filled()
        configuration.title = title
        configuration.baseBackgroundColor = Theme.primary
        configuration.baseForegroundColor = Theme.onPrimary
        configuration.cornerStyle = .capsule
        configuration.contentInsets = NSDirectionalEdgeInsets(
            top: Spacing.md, leading: Spacing.pageHeader, bottom: Spacing.md, trailing: Spacing.pageHeader
        )
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = TypographyV2.emphasis.font()
            return outgoing
        }
        let button = UIButton(configuration: configuration)
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        button.addPressFeedback()
        return button
    }

    // MARK: - Moments

    private func toggleMoment(_ quote: V2SummaryQuote) {
        guard let moment = EpisodeSummaryMomentFactory.moment(for: quote, episode: episode) else {
            return
        }
        guard context.momentsImportGate.isResolved else {
            showToast("Couldn't keep this moment")
            return
        }
        guard let session = loadedMomentsSession, isMomentsSessionReady else {
            return
        }
        if let existing = EpisodeSummaryMomentFactory.existingMoment(
            for: quote, episode: episode, in: moments
        ) {
            let task = momentWriteQueue.remove(id: existing.id, session: session)
            Task { @MainActor [weak self] in
                let result = await task.value
                guard let self else { return }
                switch result {
                case .success(let removed):
                    self.showToast(removed ? "Moment removed" : "Couldn't remove this moment")
                case .failure:
                    self.showToast("Couldn't remove this moment")
                }
                await self.reloadMoments()
            }
        } else {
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
                await self.reloadMoments()
            }
        }
    }

    private var isMomentsSessionReady: Bool {
        guard let session = loadedMomentsSession else { return false }
        let current = momentWriteQueue.currentSession()
        return session == current
            && session.ownerScope == (context.auth.currentUID ?? "")
            && session.generation == context.auth.authGeneration
            && momentWriteQueue.isCurrent(session)
    }

    private func invalidateMomentsForOwnerChange() {
        let scope = context.auth.currentUID ?? ""
        momentsOwnerScope = scope
        moments = []
        loadedMomentsSession = nil
        refreshMomentState()
        Task { [weak self] in
            await self?.reloadMoments()
        }
    }

    private func reloadMoments() async {
        let scope = context.auth.currentUID ?? ""
        let generation = context.auth.authGeneration
        let session = MomentsWriteSession(ownerScope: scope, generation: generation)
        if scope != momentsOwnerScope || loadedMomentsSession != session {
            momentsOwnerScope = scope
            loadedMomentsSession = nil
            moments = []
            refreshMomentState()
        }
        guard context.momentsImportGate.isResolved else {
            guard scope == (context.auth.currentUID ?? ""),
                  generation == context.auth.authGeneration,
                  scope == momentsOwnerScope
            else { return }
            refreshMomentState()
            return
        }
        do {
            let loaded = try await momentRepository.listActiveMoments(ownerScope: scope)
            guard scope == (context.auth.currentUID ?? ""),
                  generation == context.auth.authGeneration,
                  scope == momentsOwnerScope
            else { return }
            moments = loaded
            loadedMomentsSession = session
        } catch {
            guard scope == (context.auth.currentUID ?? ""),
                  generation == context.auth.authGeneration,
                  scope == momentsOwnerScope
            else { return }
            moments = []
            loadedMomentsSession = session
        }
        refreshMomentState()
    }

    private func refreshMomentState() {
        let canToggle = isMomentsSessionReady
        for (quote, row) in quoteRows {
            row.isKeepEnabled = canToggle
            row.isKept = canToggle && EpisodeSummaryMomentFactory.existingMoment(
                for: quote, episode: episode, in: moments
            ) != nil
        }
    }

    // MARK: - Actions

    private func shareQuote(_ quote: V2SummaryQuote) {
        let target = quote.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let original = quote.originalText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasOriginal = !original.isEmpty && original != target
        let lines = QuoteShareCardModel.lines(
            original: hasOriginal ? original : target,
            translation: hasOriginal ? target : nil
        )
        guard !lines.isEmpty else { return }
        let start = quote.timestampSeconds.map { max(0, $0) * 1_000 }
        let model = QuoteShareCardModel(
            showTitle: episode.showTitle,
            episodeTitle: episode.title,
            artworkURL: episode.artworkURL,
            lines: lines,
            note: nil,
            includeNote: false,
            languageMode: hasOriginal ? .bilingual : .original,
            startMilliseconds: start,
            endMilliseconds: start,
            rssFeedURL: episode.rssFeedURL,
            enclosureURL: episode.enclosureURL,
            resolvedShortLink: nil,
            template: .cover
        )
        let sheet = QuoteShareSheetViewController(context: context, model: model)
        topMostPresented().present(sheet, animated: true)
    }

    /// Chapter and timestamp taps close the sheet first so the transcript's
    /// jump (and its Undo) are in view, the same handoff the chat citations use.
    private func jump(toSeconds seconds: Int) {
        let milliseconds = max(0, seconds) * 1_000
        let onJump = onJumpToMilliseconds
        dismiss(animated: true) { onJump?(milliseconds) }
    }

    private func showToast(_ message: String) {
        guard let window = view.window else { return }
        ToastPresenter.shared.show(message, in: window, duration: 2)
    }
}

// MARK: - Timestamp badge

/// The gold play pill used by chapters, takeaways and quotes. The formatted
/// time is the app's shared position clock (`m:ss` / `h:mm:ss`).
@MainActor
private enum SummaryTimestampBadge {

    static func make(seconds: Int, onJump: @escaping (Int) -> Void) -> UIButton {
        let time = PlayerProgressClock.positionText(Int64(seconds) * 1_000)
        var configuration = UIButton.Configuration.filled()
        configuration.baseBackgroundColor = Theme.playerText.withAlphaComponent(0.1)
        configuration.baseForegroundColor = Theme.primary
        configuration.cornerStyle = .capsule
        configuration.image = AppIcons.play
        configuration.imagePadding = Spacing.sm
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(
            font: TypographyV2.meta.font(), scale: .small
        )
        configuration.contentInsets = NSDirectionalEdgeInsets(
            top: 0, leading: Spacing.gap, bottom: 0, trailing: Spacing.gap
        )
        configuration.attributedTitle = AttributedString(
            time, attributes: AttributeContainer([.font: TypographyV2.meta.font().monospacedDigits()])
        )
        let button = UIButton(configuration: configuration)
        button.accessibilityLabel = "Play from \(time)"
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 32).isActive = true
        button.addAction(UIAction { _ in onJump(seconds) }, for: .touchUpInside)
        return button
    }
}

// MARK: - Chapter row

@MainActor
private final class SummaryChapterRow: UIControl {

    var onJump: ((Int) -> Void)?

    private let chapter: V2SummaryChapter

    init(chapter: V2SummaryChapter) {
        self.chapter = chapter
        super.init(frame: .zero)

        let timeButton = SummaryTimestampBadge.make(seconds: chapter.startSeconds) { [weak self] seconds in
            self?.onJump?(seconds)
        }
        timeButton.setContentHuggingPriority(.required, for: .horizontal)

        let title = UILabel()
        title.text = chapter.title
        title.font = TypographyV2.emphasis.font()
        title.textColor = Theme.playerText
        title.adjustsFontForContentSizeCategory = true
        title.numberOfLines = 0

        let summary = UILabel()
        summary.text = chapter.summary
        summary.font = TypographyV2.meta.font()
        summary.textColor = Theme.playerSecondary
        summary.adjustsFontForContentSizeCategory = true
        summary.numberOfLines = 0

        let textStack = UIStackView(arrangedSubviews: [title, summary])
        textStack.axis = .vertical
        textStack.spacing = Spacing.xs
        textStack.isUserInteractionEnabled = false

        let row = UIStackView(arrangedSubviews: [timeButton, textStack])
        row.axis = .horizontal
        row.alignment = .top
        row.spacing = Spacing.gap
        row.isUserInteractionEnabled = false
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: topAnchor, constant: Spacing.chip),
            row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Spacing.chip),
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Spacing.cardInner),
            row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Spacing.cardInner),
        ])

        addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.onJump?(self.chapter.startSeconds)
        }, for: .touchUpInside)
        addPressFeedback(scale: Motion.pressScaleSubtle)

        isAccessibilityElement = true
        accessibilityTraits = .button
        accessibilityLabel = "\(chapter.title), \(PlayerProgressClock.positionText(Int64(chapter.startSeconds) * 1_000))"
        accessibilityHint = "Plays from this chapter"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

// MARK: - Takeaway row

@MainActor
private final class SummaryTakeawayRow: UIView {

    var onJump: ((Int) -> Void)?

    init(takeaway: V2SummaryTakeaway) {
        super.init(frame: .zero)

        let title = UILabel()
        title.text = takeaway.title
        title.font = TypographyV2.emphasis.font()
        title.textColor = Theme.playerText
        title.adjustsFontForContentSizeCategory = true
        title.numberOfLines = 0

        let detail = UILabel()
        detail.text = takeaway.detail
        detail.font = TypographyV2.meta.font()
        detail.textColor = Theme.playerSecondary
        detail.adjustsFontForContentSizeCategory = true
        detail.numberOfLines = 0

        let stack = UIStackView(arrangedSubviews: [title, detail])
        stack.axis = .vertical
        stack.spacing = Spacing.xs
        if let seconds = takeaway.timestampSeconds {
            let badge = SummaryTimestampBadge.make(seconds: seconds) { [weak self] value in
                self?.onJump?(value)
            }
            let holder = UIStackView(arrangedSubviews: [badge, UIView()])
            holder.axis = .horizontal
            stack.addArrangedSubview(holder)
        }
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: Spacing.chip),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Spacing.chip),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Spacing.cardInner),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Spacing.cardInner),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

// MARK: - Quote row

@MainActor
private final class SummaryQuoteRow: UIView {

    var onJump: ((Int) -> Void)?
    var onKeep: (() -> Void)?
    var onShare: (() -> Void)?

    var isKept = false {
        didSet {
            guard isKept != oldValue else { return }
            renderKeepButton()
        }
    }

    var isKeepEnabled = true {
        didSet {
            guard isKeepEnabled != oldValue else { return }
            renderKeepButton()
        }
    }

    private let quote: V2SummaryQuote
    private let keepButton = UIButton(type: .system)
    private let shareButton = UIButton(type: .system)

    init(quote: V2SummaryQuote) {
        self.quote = quote
        super.init(frame: .zero)

        let text = UILabel()
        text.text = quote.text
        text.font = TypographyV2.body.font()
        text.textColor = Theme.playerText
        text.adjustsFontForContentSizeCategory = true
        text.numberOfLines = 0

        var views: [UIView] = [text]
        let original = quote.originalText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !original.isEmpty, original != quote.text {
            let originalLabel = UILabel()
            originalLabel.text = original
            originalLabel.font = TypographyV2.meta.font()
            originalLabel.textColor = Theme.playerSecondary
            originalLabel.adjustsFontForContentSizeCategory = true
            originalLabel.numberOfLines = 0
            views.append(originalLabel)
        }

        var shareConfig = UIButton.Configuration.plain()
        shareConfig.title = "Share"
        shareConfig.image = AppIcons.share
        shareConfig.imagePadding = 5
        shareConfig.baseForegroundColor = Theme.playerText
        shareConfig.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 8, bottom: 0, trailing: 8)
        shareConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = TypographyV2.meta.font()
            return outgoing
        }
        shareButton.configuration = shareConfig
        shareButton.accessibilityLabel = "Share"
        shareButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 32).isActive = true
        shareButton.addAction(
            UIAction { [weak self] _ in self?.onShare?() }, for: .touchUpInside
        )

        if let seconds = quote.timestampSeconds {
            let badge = SummaryTimestampBadge.make(seconds: seconds) { [weak self] value in
                self?.onJump?(value)
            }
            keepButton.addAction(
                UIAction { [weak self] _ in self?.onKeep?() }, for: .touchUpInside
            )
            keepButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 32).isActive = true
            renderKeepButton()
            let holder = UIStackView(arrangedSubviews: [badge, keepButton, shareButton, UIView()])
            holder.axis = .horizontal
            holder.spacing = Spacing.row
            holder.alignment = .center
            views.append(holder)
        } else {
            let holder = UIStackView(arrangedSubviews: [shareButton, UIView()])
            holder.axis = .horizontal
            holder.alignment = .center
            views.append(holder)
        }

        let stack = UIStackView(arrangedSubviews: views)
        stack.axis = .vertical
        stack.spacing = Spacing.sm
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: Spacing.chip),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Spacing.chip),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Spacing.cardInner),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Spacing.cardInner),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func renderKeepButton() {
        var configuration = UIButton.Configuration.filled()
        configuration.cornerStyle = .capsule
        configuration.imagePadding = Spacing.sm
        configuration.image = isKept ? AppIcons.check : AppIcons.keepMoment
        configuration.title = isKept ? "Kept" : "Keep Moment"
        configuration.baseBackgroundColor = isKept
            ? Theme.playerText.withAlphaComponent(0.1)
            : Theme.primary
        configuration.baseForegroundColor = isKept ? Theme.playerText : Theme.onPrimary
        configuration.contentInsets = NSDirectionalEdgeInsets(
            top: 0, leading: Spacing.chip, bottom: 0, trailing: Spacing.chip
        )
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(
            font: TypographyV2.meta.font(), scale: .small
        )
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = TypographyV2.meta.font()
            return outgoing
        }
        keepButton.configuration = configuration
        keepButton.accessibilityLabel = isKept ? "Moment kept" : "Keep this moment"
        keepButton.isEnabled = isKeepEnabled
        keepButton.alpha = isKeepEnabled ? 1 : 0.4
    }
}
