import UIKit
import AnycastKit

/// The dedicated Moments surface: header with Markdown export, signed-out
/// sync banner, truthful signed-in sync status, All/episode filter chips,
/// and multi-line cards with notes and UUID-scoped actions. Uses the sand /
/// gold theme in Light and Dark appearance.
final class MomentsViewController: UIViewController {

    private enum Layout {
        static let horizontal: CGFloat = Spacing.pageH
        static let headerTop: CGFloat = Spacing.md
        static let headerBottom: CGFloat = Spacing.sm
        static let cardRadius: CGFloat = Radius.card
        static let artworkSide: CGFloat = 48
    }

    private let context: UIContext
    private let database: AppDatabase
    private let momentRepository: MomentRepository
    private let momentWriteQueue: MomentsWriteQueue

    private(set) var moments: [Moment] = []
    private(set) var displayedOwnerScope: String = ""
    private(set) var displayedFilter: MomentsPageModel.Filter = .all
    private var model = MomentsPageModel()

    private let titleLabel = UILabel()
    private let closeButton = AnycastIconButton(
        style: .tonal, icon: AppIcons.close, accessibilityLabel: "Close"
    )
    private let exportButton = UIButton(type: .system)
    private let scrollView = UIScrollView()
    private let contentStack = UIStackView()
    private let syncLoop = ObservationLoop()
    private nonisolated(unsafe) var momentsObserver: NSObjectProtocol?
    private nonisolated(unsafe) var uidObserverToken: UUID?
    private var activeRejectedAlert: UIAlertController?
    private var activeExport: (
        activity: UIActivityViewController,
        fileURL: URL,
        directory: URL,
        session: MomentsWriteSession
    )?

    init(
        context: UIContext,
        database: AppDatabase? = nil,
        momentRepository: MomentRepository? = nil,
        momentWriteQueue: MomentsWriteQueue? = nil
    ) {
        self.context = context
        let paired = MomentsWriteQueue.paired(
            context: context,
            repository: momentRepository,
            queue: momentWriteQueue,
            database: database
        )
        self.momentRepository = paired.repository
        self.momentWriteQueue = paired.queue
        self.database = paired.repository.database
        self.displayedOwnerScope = context.auth.currentUID ?? ""
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit {
        if let momentsObserver {
            NotificationCenter.default.removeObserver(momentsObserver)
        }
        if let uidObserverToken {
            MainActor.assumeIsolated {
                context.auth.removeUIDObserver(uidObserverToken)
            }
        }
    }

    static func present(from presenter: UIViewController, context: UIContext) {
        let controller = MomentsViewController(context: context)
        controller.modalPresentationStyle = .fullScreen
        presenter.present(controller, animated: true)
    }

    var filter: MomentsPageModel.Filter { displayedFilter }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        Theme.installPageBase(on: view)
        buildChrome()
        observeState()
        momentsObserver = NotificationCenter.default.addObserver(
            forName: MomentRepository.didChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.reloadMoments()
            }
        }
        uidObserverToken = context.auth.addUIDObserver { [weak self] _ in
            self?.ownerScopeDidChange()
        }
        if let sync = context.momentsSync {
            syncLoop.track(
                read: {
                    _ = sync.status
                    _ = sync.rejectedCount
                },
                onChange: { [weak self] in
                    self?.refreshSyncStatus()
                }
            )
        }
        render()
        Task { [weak self] in
            await self?.reloadMoments()
        }
    }

    // MARK: - Chrome

    private func buildChrome() {
        titleLabel.text = "Moments"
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

        var export = UIButton.Configuration.plain()
        export.title = "Export Markdown"
        export.image = AppIcons.exportFile
        export.imagePadding = 5
        export.baseForegroundColor = Theme.primary
        export.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 8)
        export.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = TypographyV2.emphasis.font()
            return outgoing
        }
        exportButton.configuration = export
        exportButton.accessibilityLabel = "Export Markdown"
        exportButton.addPressFeedback()
        exportButton.addAction(UIAction { [weak self] _ in
            self?.exportMarkdown()
        }, for: .touchUpInside)

        for view in [titleLabel, closeButton, exportButton, scrollView] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        view.addSubview(closeButton)
        view.addSubview(titleLabel)
        view.addSubview(exportButton)
        view.addSubview(scrollView)

        contentStack.axis = .vertical
        contentStack.spacing = Spacing.gap
        contentStack.alignment = .fill
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(contentStack)
        scrollView.alwaysBounceVertical = true
        scrollView.showsVerticalScrollIndicator = false
        scrollView.contentInsetAdjustmentBehavior = .never

        NSLayoutConstraint.activate([
            closeButton.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: Layout.horizontal),
            closeButton.topAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.topAnchor, constant: Layout.headerTop
            ),

            titleLabel.leadingAnchor.constraint(equalTo: closeButton.trailingAnchor, constant: Spacing.gap),
            titleLabel.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: exportButton.leadingAnchor, constant: -Spacing.sm),

            exportButton.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -Layout.horizontal),
            exportButton.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            exportButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),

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

    private func observeState() {
        // The repository/auth observers above drive reloads; sync status is
        // observed through `ObservationLoop` in viewDidLoad.
    }

    // MARK: - Data

    private func ownerScopeDidChange() {
        invalidateActivePresentations()
        displayedOwnerScope = context.auth.currentUID ?? ""
        moments = []
        displayedFilter = .all
        model = MomentsPageModel(moments: moments, filter: displayedFilter)
        render()
        Task { [weak self] in
            await self?.reloadMoments()
        }
    }

    /// Immediately dismisses and invalidates any composer, share sheet, or
    /// Markdown export opened under the previous UID, cleaning staged files.
    private func invalidateActivePresentations() {
        if let alert = activeRejectedAlert {
            activeRejectedAlert = nil
            alert.dismiss(animated: false)
        }
        if let export = activeExport {
            activeExport = nil
            export.activity.dismiss(animated: false)
            Self.cleanUpMarkdownExport(fileURL: export.fileURL, directory: export.directory)
        }
        if let quoteShare = presentedViewController as? QuoteShareSheetViewController {
            quoteShare.invalidateAndDismiss()
        }
        if let composer = presentedViewController as? MomentNoteComposerSheetViewController {
            composer.invalidateAndDismiss()
        }
    }

    func reloadMoments() async {
        let scope = context.auth.currentUID ?? ""
        let generation = context.auth.authGeneration
        if scope != displayedOwnerScope {
            displayedOwnerScope = scope
            moments = []
            displayedFilter = .all
            model = MomentsPageModel(moments: moments, filter: displayedFilter)
            render()
        }
        guard context.momentsImportGate.isResolved else {
            if scope == displayedOwnerScope {
                moments = []
                model = MomentsPageModel(moments: moments, filter: displayedFilter)
                render()
            }
            return
        }
        do {
            let loaded = try await momentRepository.listActiveMoments(ownerScope: scope)
            guard scope == (context.auth.currentUID ?? ""),
                  generation == context.auth.authGeneration,
                  scope == displayedOwnerScope
            else { return }
            moments = loaded
        } catch {
            guard scope == (context.auth.currentUID ?? ""),
                  generation == context.auth.authGeneration,
                  scope == displayedOwnerScope
            else { return }
            moments = []
        }
        if let episodeURL = displayedFilter.episodeURL,
           !moments.contains(where: { $0.enclosureURL == episodeURL }) {
            displayedFilter = .all
        }
        model = MomentsPageModel(moments: moments, filter: displayedFilter)
        render()
    }

    private func refreshSyncStatus() {
        render()
    }

    func setFilter(_ filter: MomentsPageModel.Filter) {
        guard filter != displayedFilter else { return }
        Haptics.selection()
        displayedFilter = filter
        model = MomentsPageModel(moments: moments, filter: filter)
        render()
    }

    // MARK: - Rendering

    private func render() {
        contentStack.arrangedSubviews.forEach {
            contentStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        exportButton.isEnabled = !moments.isEmpty
        exportButton.alpha = moments.isEmpty ? 0.4 : 1

        if displayedOwnerScope.isEmpty {
            contentStack.addArrangedSubview(makeSignedOutBanner())
        } else if let sync = context.momentsSync, let pill = makeSyncPill() {
            contentStack.addArrangedSubview(pillRow(
                pill, status: sync.status, rejectedCount: sync.rejectedCount
            ))
        }

        let options = model.episodeOptions
        if !moments.isEmpty {
            contentStack.addArrangedSubview(makeFilterChips(options: options))
        }

        let visible = model.filteredMoments
        if visible.isEmpty {
            contentStack.addArrangedSubview(makeEmptyState())
        } else {
            let session = MomentsWriteSession(
                ownerScope: displayedOwnerScope,
                generation: context.auth.authGeneration
            )
            for moment in visible {
                contentStack.addArrangedSubview(makeCard(for: moment, session: session))
            }
        }
    }

    private func makeSignedOutBanner() -> UIView {
        let banner = UIView()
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
        subtitle.text = "Sign in to sync your Moments across devices."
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

    private func makeSyncPill() -> MomentsPageModel.SyncPill? {
        guard !displayedOwnerScope.isEmpty, let sync = context.momentsSync else { return nil }
        let pill = MomentsPageModel.syncPill(
            status: sync.status, rejectedCount: sync.rejectedCount
        )
        if case .hidden = pill { return nil }
        return pill
    }

    private func pillRow(
        _ pill: MomentsPageModel.SyncPill,
        status: MomentsSyncController.SyncStatus,
        rejectedCount: Int
    ) -> UIView {
        guard let text = pill.text else { return UIView() }
        var configuration = UIButton.Configuration.plain()
        configuration.title = text
        configuration.baseForegroundColor = Theme.onSurfaceVariant
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 12, bottom: 6, trailing: 12)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = TypographyV2.meta.font()
            return outgoing
        }
        let button = UIButton(configuration: configuration)
        button.backgroundColor = Theme.surfaceContainer
        button.layer.cornerRadius = Radius.pill
        button.layer.cornerCurve = .continuous
        button.accessibilityLabel = text
        let tapAction = MomentsPageModel.syncTapAction(
            status: status, rejectedCount: rejectedCount
        )
        switch tapAction {
        case .none:
            button.isUserInteractionEnabled = false
        case .retrySync:
            button.accessibilityHint = "Retries sync"
            button.addAction(UIAction { [weak self] _ in
                Haptics.tap()
                self?.context.momentsSync?.requestSync()
            }, for: .touchUpInside)
        case .reviewRejected:
            button.accessibilityHint = "Review Moments that need attention"
            button.addAction(UIAction { [weak self] _ in
                Haptics.tap()
                self?.reviewRejectedMoments()
            }, for: .touchUpInside)
        }
        button.translatesAutoresizingMaskIntoConstraints = false
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 32).isActive = true

        let row = UIStackView(arrangedSubviews: [button, UIView()])
        row.axis = .horizontal
        row.alignment = .center
        return row
    }

    private func makeFilterChips(options: [MomentsPageModel.EpisodeOption]) -> UIView {
        let stack = UIStackView()
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = Spacing.sm
        stack.translatesAutoresizingMaskIntoConstraints = false

        let allChip = makeChip(title: "All", selected: displayedFilter == .all) { [weak self] in
            self?.setFilter(.all)
        }
        allChip.accessibilityIdentifier = "moments-filter-all"
        stack.addArrangedSubview(allChip)

        for option in options {
            let selected = displayedFilter == .episode(option.id)
            let chip = makeChip(title: option.title, selected: selected) { [weak self] in
                self?.setFilter(.episode(option.id))
            }
            chip.accessibilityLabel = "Filter by \(option.title)"
            chip.accessibilityIdentifier = "moments-filter-\(option.id)"
            stack.addArrangedSubview(chip)
        }

        let scroll = UIScrollView()
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.alwaysBounceHorizontal = false
        scroll.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
            stack.heightAnchor.constraint(equalTo: scroll.frameLayoutGuide.heightAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 40),
        ])
        return scroll
    }

    private func makeChip(
        title: String,
        selected: Bool,
        action: @escaping () -> Void
    ) -> UIButton {
        var configuration = UIButton.Configuration.filled()
        configuration.title = title
        configuration.cornerStyle = .capsule
        configuration.baseBackgroundColor = selected ? Theme.primary : Theme.surfaceContainer
        configuration.baseForegroundColor = selected ? Theme.onPrimary : Theme.onSurfaceVariant
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 7, leading: 14, bottom: 7, trailing: 14)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = TypographyV2.emphasis.font()
            return outgoing
        }
        let button = UIButton(configuration: configuration)
        button.accessibilityLabel = title
        button.accessibilityTraits = selected ? [.button, .selected] : .button
        button.addPressFeedback()
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 36).isActive = true
        return button
    }

    private func makeEmptyState() -> UIView {
        let label = UILabel()
        label.text = "Long-press any transcript line to keep a Moment."
        label.font = TypographyV2.meta.font()
        label.adjustsFontForContentSizeCategory = true
        label.textColor = Theme.onSurfaceVariant
        label.textAlignment = .center
        label.numberOfLines = 0
        let host = UIView()
        label.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: host.topAnchor, constant: Spacing.xxl),
            label.bottomAnchor.constraint(equalTo: host.bottomAnchor, constant: -Spacing.xxl),
            label.leadingAnchor.constraint(equalTo: host.leadingAnchor, constant: Spacing.pageH),
            label.trailingAnchor.constraint(equalTo: host.trailingAnchor, constant: -Spacing.pageH),
        ])
        return host
    }

    private func makeCard(for moment: Moment, session: MomentsWriteSession) -> UIView {
        let card = MomentCardView(moment: moment, artworkSide: Layout.artworkSide)
        card.layer.cornerRadius = Layout.cardRadius
        card.onPlay = { [weak self] in
            guard let self else { return }
            Haptics.tap()
            Task { await MomentPlayback.play(moment, context: self.context) }
        }
        card.onEditNote = { [weak self] in
            self?.editNote(for: moment, session: session)
        }
        card.onShare = { [weak self] in
            self?.shareMoment(moment, session: session)
        }
        card.onDelete = { [weak self] in
            self?.deleteMoment(moment, session: session)
        }
        return card
    }

    // MARK: - Actions

    private func editNote(for moment: Moment, session: MomentsWriteSession) {
        guard momentWriteQueue.isCurrent(session) else {
            showToast("Couldn't edit this moment")
            return
        }
        Haptics.tap()
        let sheet = MomentNoteComposerSheetViewController(
            context: context,
            mode: .edit(moment),
            writeQueue: momentWriteQueue,
            onFinish: { [weak self] in
                Task { [weak self] in await self?.reloadMoments() }
            }
        )
        topMostPresented().present(sheet, animated: true)
    }

    private func shareMoment(_ moment: Moment, session: MomentsWriteSession) {
        guard momentWriteQueue.isCurrent(session) else { return }
        Haptics.tap()
        let lines = QuoteShareCardModel.lines(
            original: moment.text, translation: moment.translation
        )
        guard !lines.isEmpty else { return }
        let model = QuoteShareCardModel(
            showTitle: moment.showTitle,
            episodeTitle: moment.episodeTitle,
            artworkURL: moment.artworkURL,
            lines: lines,
            note: moment.note,
            includeNote: false,
            languageMode: lines.contains(where: \.hasTranslation) ? .bilingual : .original,
            startMilliseconds: moment.startMilliseconds,
            endMilliseconds: moment.endMilliseconds,
            rssFeedURL: moment.rssFeedURL,
            enclosureURL: moment.enclosureURL,
            resolvedShortLink: nil,
            template: .cover
        )
        let sheet = QuoteShareSheetViewController(
            context: context,
            model: model,
            dismissOnAuthChange: true
        )
        topMostPresented().present(sheet, animated: true)
    }

    private func deleteMoment(_ moment: Moment, session: MomentsWriteSession) {
        guard momentWriteQueue.isCurrent(session) else {
            showToast("Couldn't remove this moment")
            return
        }
        Haptics.tap()
        let task = momentWriteQueue.remove(id: moment.id, session: session)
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
    }

    private func reviewRejectedMoments() {
        let scope = displayedOwnerScope
        let generation = context.auth.authGeneration
        let session = MomentsWriteSession(ownerScope: scope, generation: generation)
        guard momentWriteQueue.isCurrent(session) else { return }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let rows = (try? await self.momentRepository.listRejected(ownerScope: scope)) ?? []
            guard scope == self.displayedOwnerScope,
                  scope == (self.context.auth.currentUID ?? ""),
                  generation == self.context.auth.authGeneration
            else { return }
            let active = rows.filter { $0.deletedAt == nil }
            let alert = UIAlertController(
                title: "Moments need attention",
                message: active.isEmpty
                    ? "Some Moments couldn't sync. Retry syncing now?"
                    : "These Moments couldn't sync. Edit one to try again, or retry all.",
                preferredStyle: .alert
            )
            for row in active {
                let moment = row.moment
                let raw = moment.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let preview = raw.count > 28 ? String(raw.prefix(28)) + "…" : raw
                let shortID = String(row.id.prefix(8))
                alert.addAction(UIAlertAction(
                    title: "Edit “\(preview)” · \(shortID)",
                    style: .default
                ) { [weak self] _ in
                    guard let self else { return }
                    if self.activeRejectedAlert === alert { self.activeRejectedAlert = nil }
                    self.editNote(for: moment, session: session)
                })
            }
            alert.addAction(UIAlertAction(title: "Retry All", style: .default) { [weak self] _ in
                guard let self else { return }
                if self.activeRejectedAlert === alert { self.activeRejectedAlert = nil }
                self.retryRejectedMoments(session: session)
            })
            alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
                if self?.activeRejectedAlert === alert { self?.activeRejectedAlert = nil }
            })
            self.activeRejectedAlert = alert
            self.topMostPresented().present(alert, animated: true)
        }
    }

    private func retryRejectedMoments(session: MomentsWriteSession) {
        guard momentWriteQueue.isCurrent(session) else {
            showToast("Couldn't retry sync")
            return
        }
        let task = momentWriteQueue.requeueRejected(session: session)
        Task { @MainActor [weak self] in
            let result = await task.value
            guard let self else { return }
            switch result {
            case .success(let count):
                self.context.momentsSync?.requestSync()
                if count > 0 {
                    self.showToast("Retrying \(count) \(count == 1 ? "Moment" : "Moments")")
                }
                await self.reloadMoments()
            case .failure:
                self.showToast("Couldn't retry sync")
            }
        }
    }

    /// Writes the Markdown document into `Moments.md` inside a unique
    /// per-export temporary directory.
    static func writeMarkdownExport(moments: [Moment]) throws -> (fileURL: URL, directory: URL) {
        let fileManager = FileManager.default
        let directory = fileManager.temporaryDirectory
            .appendingPathComponent("moments-export-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let fileURL = directory.appendingPathComponent("Moments.md")
        do {
            try MomentMarkdownExporter.markdown(for: moments)
                .write(to: fileURL, atomically: true, encoding: .utf8)
        } catch {
            try? fileManager.removeItem(at: directory)
            throw error
        }
        return (fileURL, directory)
    }

    static func cleanUpMarkdownExport(fileURL: URL, directory: URL) {
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: fileURL)
        try? fileManager.removeItem(at: directory)
    }

    private func exportMarkdown() {
        guard !moments.isEmpty else { return }
        let session = momentWriteQueue.currentSession()
        guard momentWriteQueue.isCurrent(session),
              session.ownerScope == displayedOwnerScope
        else { return }
        let fileURL: URL
        let directory: URL
        do {
            (fileURL, directory) = try Self.writeMarkdownExport(moments: moments)
        } catch {
            showToast("Couldn't export Moments")
            return
        }
        let activity = UIActivityViewController(activityItems: [fileURL], applicationActivities: nil)
        activeExport = (activity, fileURL, directory, session)
        activity.completionWithItemsHandler = { [weak self, weak activity] _, _, _, _ in
            Self.cleanUpMarkdownExport(fileURL: fileURL, directory: directory)
            Task { @MainActor in
                guard let self, self.activeExport?.activity === activity else { return }
                self.activeExport = nil
            }
        }
        configurePopover(activity)
        topMostPresented().present(activity, animated: true)
    }

    private func configurePopover(_ controller: UIActivityViewController) {
        if let popover = controller.popoverPresentationController {
            popover.sourceView = view
            popover.sourceRect = CGRect(
                x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1
            )
            popover.permittedArrowDirections = []
        }
    }

    private func showToast(_ message: String) {
        guard let window = view.window else { return }
        ToastPresenter.shared.show(message, in: window, duration: 2)
    }
}

// MARK: - Moment card

/// One Moments card: artwork and titles, timestamp pill, quoted passage with
/// a 2.5 pt gold accent bar, optional translation and note, source metadata,
/// and UUID-targeted actions.
final class MomentCardView: UIView {

    var onPlay: (() -> Void)?
    var onEditNote: (() -> Void)?
    var onShare: (() -> Void)?
    var onDelete: (() -> Void)?

    let timestampButton = UIButton(type: .system)
    let quoteLabel = UILabel()
    let translationLabel = UILabel()
    let noteLabel = UILabel()
    let sourceLabel = UILabel()
    let episodeLabel = UILabel()
    let showLabel = UILabel()
    let artworkView = UIImageView()

    private let accentBar = UIView()
    private let noteBlock = UIView()
    private let moment: Moment

    init(moment: Moment, artworkSide: CGFloat) {
        self.moment = moment
        super.init(frame: .zero)
        backgroundColor = Theme.surface
        layer.borderWidth = Spacing.hairline
        layer.cornerCurve = .continuous
        setDynamicBorderColor(Theme.outlineVariant)
        build(artworkSide: artworkSide)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func build(artworkSide: CGFloat) {
        artworkView.contentMode = .scaleAspectFill
        artworkView.clipsToBounds = true
        artworkView.layer.cornerRadius = Radius.artwork
        artworkView.layer.cornerCurve = .continuous
        artworkView.backgroundColor = Theme.surfaceContainerHigh
        artworkView.translatesAutoresizingMaskIntoConstraints = false
        artworkView.widthAnchor.constraint(equalToConstant: artworkSide).isActive = true
        artworkView.heightAnchor.constraint(equalToConstant: artworkSide).isActive = true
        artworkView.setArtwork(
            URL(string: moment.artworkURL ?? ""), title: moment.showTitle, side: artworkSide
        )

        showLabel.text = moment.showTitle
        showLabel.font = TypographyV2.meta.font()
        showLabel.adjustsFontForContentSizeCategory = true
        showLabel.textColor = Theme.onSurfaceVariant
        showLabel.numberOfLines = 1

        episodeLabel.text = moment.episodeTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Untitled episode" : moment.episodeTitle
        episodeLabel.font = TypographyV2.emphasis.font()
        episodeLabel.adjustsFontForContentSizeCategory = true
        episodeLabel.textColor = Theme.onSurface
        episodeLabel.numberOfLines = 2

        let titles = UIStackView(arrangedSubviews: [showLabel, episodeLabel])
        titles.axis = .vertical
        titles.spacing = Spacing.xxs
        titles.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let header = UIStackView(arrangedSubviews: [artworkView, titles])
        header.axis = .horizontal
        header.alignment = .center
        header.spacing = Spacing.gap

        var timestampConfig = UIButton.Configuration.filled()
        let rangeText = MomentsPageModel.timestampRangeText(for: moment)
        timestampConfig.title = rangeText
        timestampConfig.image = AppIcons.play
        timestampConfig.imagePadding = 5
        timestampConfig.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(
            pointSize: 11, weight: .semibold
        )
        timestampConfig.baseBackgroundColor = Theme.primary.withAlphaComponent(0.14)
        timestampConfig.baseForegroundColor = Theme.primary
        timestampConfig.cornerStyle = .capsule
        timestampConfig.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 10, bottom: 6, trailing: 11)
        timestampConfig.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = TypographyV2.meta.font().monospacedDigits()
            return outgoing
        }
        timestampButton.configuration = timestampConfig
        timestampButton.accessibilityLabel = "Play from \(rangeText)"
        timestampButton.accessibilityHint = "Plays from this Moment"
        timestampButton.heightAnchor.constraint(greaterThanOrEqualToConstant: 32).isActive = true
        timestampButton.addPressFeedback()
        timestampButton.addAction(UIAction { [weak self] _ in self?.onPlay?() }, for: .touchUpInside)
        let timestampRow = UIStackView(arrangedSubviews: [timestampButton, UIView()])
        timestampRow.axis = .horizontal

        accentBar.backgroundColor = Theme.primary
        accentBar.layer.cornerRadius = 1.25
        accentBar.layer.cornerCurve = .continuous
        accentBar.translatesAutoresizingMaskIntoConstraints = false
        accentBar.widthAnchor.constraint(equalToConstant: 2.5).isActive = true

        quoteLabel.text = moment.text
        quoteLabel.font = TypographyV2.body.font()
        quoteLabel.adjustsFontForContentSizeCategory = true
        quoteLabel.textColor = Theme.onSurface
        quoteLabel.numberOfLines = 0

        translationLabel.text = moment.translation?.trimmingCharacters(in: .whitespacesAndNewlines)
        translationLabel.font = TypographyV2.meta.font()
        translationLabel.adjustsFontForContentSizeCategory = true
        translationLabel.textColor = Theme.onSurfaceVariant
        translationLabel.numberOfLines = 0
        translationLabel.isHidden = (translationLabel.text ?? "").isEmpty

        let quoteTextStack = UIStackView(arrangedSubviews: [quoteLabel, translationLabel])
        quoteTextStack.axis = .vertical
        quoteTextStack.spacing = Spacing.sm
        quoteTextStack.setCustomSpacing(0, after: quoteLabel)

        let quoteRow = UIStackView(arrangedSubviews: [accentBar, quoteTextStack])
        quoteRow.axis = .horizontal
        quoteRow.alignment = .fill
        quoteRow.spacing = Spacing.gap

        let hasNote = !(moment.note ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        noteBlock.isHidden = !hasNote
        if hasNote {
            let noteHeader = UILabel()
            noteHeader.text = "Note"
            noteHeader.font = TypographyV2.meta.font()
            noteHeader.adjustsFontForContentSizeCategory = true
            noteHeader.textColor = Theme.onSurfaceVariant
            noteHeader.numberOfLines = 1

            noteLabel.text = moment.note?.trimmingCharacters(in: .whitespacesAndNewlines)
            noteLabel.font = TypographyV2.body.font()
            noteLabel.adjustsFontForContentSizeCategory = true
            noteLabel.textColor = Theme.onSurface
            noteLabel.numberOfLines = 0

            let noteStack = UIStackView(arrangedSubviews: [noteHeader, noteLabel])
            noteStack.axis = .vertical
            noteStack.spacing = Spacing.xxs
            noteStack.translatesAutoresizingMaskIntoConstraints = false
            noteBlock.backgroundColor = Theme.surfaceContainer
            noteBlock.layer.cornerRadius = Radius.md
            noteBlock.layer.cornerCurve = .continuous
            noteBlock.addSubview(noteStack)
            NSLayoutConstraint.activate([
                noteStack.topAnchor.constraint(equalTo: noteBlock.topAnchor, constant: Spacing.gap),
                noteStack.bottomAnchor.constraint(equalTo: noteBlock.bottomAnchor, constant: -Spacing.gap),
                noteStack.leadingAnchor.constraint(equalTo: noteBlock.leadingAnchor, constant: Spacing.gap),
                noteStack.trailingAnchor.constraint(equalTo: noteBlock.trailingAnchor, constant: -Spacing.gap),
            ])
        }

        sourceLabel.text = MomentsPageModel.sourceMeta(for: moment)
        sourceLabel.font = TypographyV2.meta.font()
        sourceLabel.adjustsFontForContentSizeCategory = true
        sourceLabel.textColor = Theme.onSurfaceVariant
        sourceLabel.numberOfLines = 1

        let editButton = makeActionButton(
            title: "Edit Note", image: nil, color: Theme.primary
        ) { [weak self] in self?.onEditNote?() }
        let shareButton = makeActionButton(
            title: "Share", image: AppIcons.share, color: Theme.onSurface
        ) { [weak self] in self?.onShare?() }
        let deleteButton = makeActionButton(
            title: "Delete", image: AppIcons.delete, color: Theme.error
        ) { [weak self] in self?.onDelete?() }
        editButton.accessibilityLabel = "Edit Note"
        shareButton.accessibilityLabel = "Share"
        deleteButton.accessibilityLabel = "Delete"
        let actions = UIStackView(arrangedSubviews: [editButton, shareButton, deleteButton])
        actions.axis = .horizontal
        actions.alignment = .center
        actions.distribution = .fillProportionally
        actions.spacing = Spacing.xs

        let stack = UIStackView(arrangedSubviews: [
            header, timestampRow, quoteRow, noteBlock, sourceLabel, actions,
        ])
        stack.axis = .vertical
        stack.spacing = Spacing.gap
        stack.setCustomSpacing(Spacing.sm, after: header)
        stack.setCustomSpacing(Spacing.gap, after: timestampRow)
        stack.setCustomSpacing(Spacing.sm, after: quoteRow)
        stack.setCustomSpacing(Spacing.sm, after: noteBlock)
        stack.setCustomSpacing(Spacing.gap, after: sourceLabel)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: Spacing.cardInner),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -Spacing.gap),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Spacing.cardInner),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Spacing.cardInner),
        ])

        isAccessibilityElement = false
        quoteLabel.accessibilityLabel = moment.text
        if hasNote {
            noteLabel.accessibilityLabel = "Note: \(noteLabel.text ?? "")"
        }
    }

    private func makeActionButton(
        title: String,
        image: UIImage?,
        color: UIColor,
        action: @escaping () -> Void
    ) -> UIButton {
        var configuration = UIButton.Configuration.plain()
        configuration.title = title
        configuration.image = image
        if image != nil {
            configuration.imagePadding = 5
            configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(
                pointSize: 13, weight: .medium
            )
        }
        configuration.baseForegroundColor = color
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 8, leading: 8, bottom: 8, trailing: 8)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = TypographyV2.emphasis.font()
            return outgoing
        }
        let button = UIButton(configuration: configuration)
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.addPressFeedback()
        button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        return button
    }
}
