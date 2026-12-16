import AnycastKit
import Photos
import UIKit

/// Frozen export payload for a listening summary card: the exact rendered
/// image, PNG bytes and model captured when an export begins.
struct ListeningSummaryShareSnapshot {
    let image: UIImage
    let pngData: Data
    let model: ListeningSummaryShareModel
}

/// Sheet previewing and exporting a bounded 1080×1350 listening summary
/// card. The snapshot is frozen synchronously when presented; template
/// switching re-renders locally, and exports are strictly exclusive and
/// token-owned. Any account switch or data clear immediately dismisses the
/// sheet and any presented child.
final class ListeningSummaryShareSheetViewController: UIViewController {

    private enum Layout {
        static let horizontal: CGFloat = Spacing.pageH
        static let topInset: CGFloat = Spacing.md
        static let previewHeight: CGFloat = 380
        static let previewCorner: CGFloat = 18
        static let contentGap: CGFloat = Spacing.gap
    }

    private let context: UIContext
    private let artworkLoader: (String) async -> UIImage?
    private let photoAccess: QuoteSharePhotoAccess

    private struct ExportOperation: Equatable {
        enum Kind: Equatable {
            case share
            case save
        }

        let kind: Kind
        let token: Int
    }

    private var baseModel: ListeningSummaryShareModel
    private var selectedTemplate: QuoteShareCardTemplate
    private var activeExport: ExportOperation?
    private var nextExportToken = 0
    private var artworkTasks: [Task<Void, Never>] = []
    private var saveTask: Task<Void, Never>?
    private var pendingPreviewRender = false
    private var paletteResolvedFromArtwork = false
    private var openingUID: String?
    private var openingGeneration: UInt64 = 0
    private var openingClearRevision: Int = 0
    private var authObserverToken: UUID?
    private nonisolated(unsafe) var clearObserver: NSObjectProtocol?
    private var lastClearRevision: Int?
    private let observationLoop = ObservationLoop()
    private(set) var isInvalidated = false

    // MARK: - State exposed to hosted tests

    private(set) var latestRenderResult: ListeningSummaryShareRenderResult?
    private(set) var lastRenderedModel: ListeningSummaryShareModel?
    private(set) var frozenExportSnapshot: ListeningSummaryShareSnapshot?
    private(set) var renderCount = 0
    var isExporting: Bool { activeExport != nil }
    var activeExportToken: Int? { activeExport?.token }
    var hasPendingPreviewRenderForTests: Bool { pendingPreviewRender }

    // MARK: - Views

    let previewImageView = UIImageView()
    let shareImageButton = UIButton(type: .system)
    let saveButton = UIButton(type: .system)
    private(set) var templateButtons: [QuoteShareCardTemplate: UIButton] = [:]

    private let closeButton = AnycastIconButton(
        style: .tonal, icon: AppIcons.close, accessibilityLabel: "Close"
    )
    private let scrollView = UIScrollView()
    private let contentStack = UIStackView()
    private var activeActivity: UIActivityViewController?
    private var activeAlert: UIAlertController?

    // MARK: - Init

    init(
        context: UIContext,
        model: ListeningSummaryShareModel,
        artworkLoader: ((String) async -> UIImage?)? = nil,
        photoAccess: QuoteSharePhotoAccess? = nil
    ) {
        self.context = context
        self.baseModel = model
        self.selectedTemplate = model.template
        self.openingUID = context.auth.currentUID
        self.openingGeneration = context.auth.authGeneration
        self.openingClearRevision = context.listeningSync?.clearRevision ?? 0
        self.artworkLoader = artworkLoader ?? { url in
            await QuoteShareArtworkLoader.load(urlString: url)
        }
        self.photoAccess = photoAccess ?? .production()
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = .pageSheet
        if let sheet = sheetPresentationController {
            sheet.detents = [.large()]
            sheet.prefersGrabberVisible = true
            sheet.prefersScrollingExpandsWhenScrolledToEdge = false
        }
    }

    /// Convenience builder from a frozen stats snapshot for the selected period.
    convenience init(
        context: UIContext,
        snapshot: ListeningStatsSnapshot,
        periodTitle: String,
        now: Date = Date(),
        calendar: Calendar = .current,
        timeZone: TimeZone? = nil,
        template: QuoteShareCardTemplate = .cover,
        artworkLoader: ((String) async -> UIImage?)? = nil,
        photoAccess: QuoteSharePhotoAccess? = nil
    ) {
        let model = ListeningSummaryShareModel(
            snapshot: snapshot,
            periodTitle: periodTitle,
            now: now,
            calendar: calendar,
            timeZone: timeZone,
            template: template
        )
        self.init(
            context: context,
            model: model,
            artworkLoader: artworkLoader,
            photoAccess: photoAccess
        )
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit {
        MainActor.assumeIsolated {
            for task in artworkTasks { task.cancel() }
            saveTask?.cancel()
            if let authObserverToken {
                context.auth.removeUIDObserver(authObserverToken)
            }
            if let clearObserver {
                NotificationCenter.default.removeObserver(clearObserver)
            }
        }
    }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        Theme.installPageBase(on: view)
        authObserverToken = context.auth.addUIDObserver { [weak self] _ in
            self?.authDidChange()
        }
        clearObserver = NotificationCenter.default.addObserver(
            forName: ListeningSessionRepository.didClearNotification,
            object: nil,
            queue: nil
        ) { [weak self] note in
            let scope = note.userInfo?["ownerScope"] as? String
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.handleClear(ownerScope: scope)
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.handleClear(ownerScope: scope)
                }
            }
        }
        if let sync = context.listeningSync {
            lastClearRevision = sync.clearRevision
            observationLoop.track(
                read: { _ = sync.clearRevision },
                onChange: { [weak self] in
                    guard let self, !self.isInvalidated else { return }
                    if sync.clearRevision != self.lastClearRevision {
                        self.lastClearRevision = sync.clearRevision
                        self.invalidateAndDismiss()
                    }
                }
            )
        }
        buildChrome()
        configureControls()
        renderPreview()
        startArtworkLoadIfNeeded()
        authDidChange()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        authDidChange()
        if latestRenderResult == nil { renderPreview() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed || presentingViewController == nil {
            cancelAsyncWork()
            activeExport = nil
            frozenExportSnapshot = nil
            pendingPreviewRender = false
        }
    }

    private func cancelAsyncWork() {
        for task in artworkTasks { task.cancel() }
        artworkTasks.removeAll()
        saveTask?.cancel()
        saveTask = nil
    }

    // MARK: - Account and clear isolation

    private func currentIdentityMatchesOpening() -> Bool {
        context.auth.currentUID == openingUID
            && context.auth.authGeneration == openingGeneration
    }

    private func currentClearRevisionMatchesOpening() -> Bool {
        (context.listeningSync?.clearRevision ?? 0) == openingClearRevision
    }

    /// True while the opening account and clear generation are both still
    /// current; used before starting or continuing any export.
    private func exportStateIsCurrent() -> Bool {
        !isInvalidated
            && currentIdentityMatchesOpening()
            && currentClearRevisionMatchesOpening()
    }

    private func authDidChange() {
        guard !isInvalidated else { return }
        guard currentIdentityMatchesOpening(),
              currentClearRevisionMatchesOpening()
        else {
            invalidateAndDismiss()
            return
        }
    }

    private func handleClear(ownerScope: String?) {
        guard !isInvalidated else { return }
        let currentScope = openingUID ?? ""
        if ownerScope == nil || ownerScope == currentScope {
            invalidateAndDismiss()
        }
    }

    /// Immediately closes any presented activity/alert and the sheet itself.
    func invalidateAndDismiss() {
        guard !isInvalidated else { return }
        isInvalidated = true
        cancelAsyncWork()
        activeExport = nil
        frozenExportSnapshot = nil
        pendingPreviewRender = false
        if let alert = activeAlert {
            activeAlert = nil
            alert.dismiss(animated: false)
        }
        if let activity = activeActivity {
            activeActivity = nil
            activity.dismiss(animated: false)
        }
        if let presenting = presentingViewController {
            presenting.dismiss(animated: false)
        } else {
            dismiss(animated: false)
        }
    }

    // MARK: - Chrome

    private func buildChrome() {
        let titleLabel = UILabel()
        titleLabel.text = "Share Summary"
        titleLabel.font = TypographyV2.emphasis.font()
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = Theme.onSurface
        titleLabel.numberOfLines = 1
        titleLabel.accessibilityTraits = .header

        closeButton.addAction(UIAction { [weak self] _ in
            self?.dismiss(animated: true)
        }, for: .touchUpInside)

        let header = UIStackView(arrangedSubviews: [titleLabel, closeButton])
        header.axis = .horizontal
        header.alignment = .center
        header.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(header)

        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.alwaysBounceVertical = true
        scrollView.showsVerticalScrollIndicator = false
        view.addSubview(scrollView)

        contentStack.axis = .vertical
        contentStack.spacing = Layout.contentGap
        contentStack.alignment = .fill
        contentStack.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(contentStack)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(
                equalTo: view.safeAreaLayoutGuide.topAnchor, constant: Layout.topInset
            ),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: Layout.horizontal),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -Layout.horizontal),

            scrollView.topAnchor.constraint(equalTo: header.bottomAnchor, constant: Spacing.md),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

            contentStack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor, constant: Spacing.xs),
            contentStack.bottomAnchor.constraint(
                equalTo: scrollView.contentLayoutGuide.bottomAnchor, constant: -Spacing.pageHeader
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

        buildPreview()
        buildTemplatePicker()
        buildActions()
    }

    private func buildPreview() {
        let container = UIView()
        container.backgroundColor = Theme.surfaceContainer
        container.layer.cornerRadius = Layout.previewCorner
        container.layer.cornerCurve = .continuous
        container.translatesAutoresizingMaskIntoConstraints = false

        previewImageView.contentMode = .scaleAspectFit
        previewImageView.clipsToBounds = true
        previewImageView.layer.cornerRadius = 12
        previewImageView.layer.cornerCurve = .continuous
        previewImageView.backgroundColor = .clear
        previewImageView.isAccessibilityElement = true
        previewImageView.accessibilityLabel = "Listening summary preview"
        previewImageView.accessibilityIdentifier = "listening-summary-share-preview"
        previewImageView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(previewImageView)

        NSLayoutConstraint.activate([
            container.heightAnchor.constraint(equalToConstant: Layout.previewHeight),
            previewImageView.topAnchor.constraint(equalTo: container.topAnchor, constant: Spacing.md),
            previewImageView.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -Spacing.md),
            previewImageView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: Spacing.md),
            previewImageView.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -Spacing.md),
        ])
        contentStack.addArrangedSubview(container)
    }

    private func buildTemplatePicker() {
        let stack = UIStackView()
        stack.axis = .horizontal
        stack.spacing = Spacing.md
        stack.distribution = .fillEqually

        for template in QuoteShareCardTemplate.allCases {
            let button = UIButton(type: .system)
            var configuration = UIButton.Configuration.filled()
            configuration.title = template.title
            configuration.cornerStyle = .medium
            configuration.contentInsets = NSDirectionalEdgeInsets(
                top: 10, leading: 10, bottom: 10, trailing: 10
            )
            configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
                var outgoing = incoming
                outgoing.font = TypographyV2.emphasis.font(maximumPointSize: 20)
                return outgoing
            }
            switch template {
            case .cover:
                configuration.baseBackgroundColor = UIColor(red: 0.16, green: 0.17, blue: 0.20, alpha: 1) // preflight:allow fixed export template swatch
                configuration.baseForegroundColor = .white
            case .paper:
                configuration.baseBackgroundColor = UIColor(red: 0.957, green: 0.941, blue: 0.906, alpha: 1) // preflight:allow fixed export template swatch
                configuration.baseForegroundColor = UIColor(red: 0.12, green: 0.11, blue: 0.09, alpha: 1) // preflight:allow fixed export template swatch
            case .ink:
                configuration.baseBackgroundColor = UIColor(red: 0.067, green: 0.067, blue: 0.063, alpha: 1) // preflight:allow fixed export template swatch
                configuration.baseForegroundColor = UIColor(white: 0.95, alpha: 1) // preflight:allow fixed export template swatch
            }
            button.configuration = configuration
            button.layer.cornerRadius = 12
            button.layer.cornerCurve = .continuous
            button.layer.borderWidth = 2
            button.layer.borderColor = UIColor.clear.cgColor
            button.accessibilityLabel = template.title
            button.accessibilityIdentifier = "listening-summary-template-\(template.rawValue)"
            button.addAction(UIAction { [weak self] _ in
                self?.selectTemplate(template)
            }, for: .touchUpInside)
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
            button.addPressFeedback()
            templateButtons[template] = button
            stack.addArrangedSubview(button)
        }
        contentStack.addArrangedSubview(stack)
        refreshTemplateSelection()
    }

    private func buildActions() {
        var shareConfig = UIButton.Configuration.filled()
        shareConfig.title = "Share Image"
        shareConfig.image = AppIcons.share
        shareConfig.imagePadding = Spacing.sm
        shareConfig.baseBackgroundColor = Theme.primary
        shareConfig.baseForegroundColor = Theme.onPrimary
        shareConfig.cornerStyle = .capsule
        shareConfig.contentInsets = NSDirectionalEdgeInsets(
            top: 14, leading: 20, bottom: 14, trailing: 20
        )
        shareConfig.titleTextAttributesTransformer = Self.emphasisTransformer
        shareImageButton.configuration = shareConfig
        shareImageButton.accessibilityLabel = "Share Image"
        shareImageButton.accessibilityIdentifier = "listening-summary-share-image"
        shareImageButton.addAction(UIAction { [weak self] _ in
            self?.shareImageTapped()
        }, for: .touchUpInside)

        var saveConfig = UIButton.Configuration.filled()
        saveConfig.title = "Save"
        saveConfig.baseBackgroundColor = Theme.surfaceContainer
        saveConfig.baseForegroundColor = Theme.onSurface
        saveConfig.cornerStyle = .capsule
        saveConfig.contentInsets = NSDirectionalEdgeInsets(
            top: 12, leading: 16, bottom: 12, trailing: 16
        )
        saveConfig.titleTextAttributesTransformer = Self.emphasisTransformer
        saveButton.configuration = saveConfig
        saveButton.accessibilityLabel = "Save"
        saveButton.accessibilityIdentifier = "listening-summary-save"
        saveButton.addAction(UIAction { [weak self] _ in
            self?.saveTapped()
        }, for: .touchUpInside)

        let secondaryRow = UIStackView(arrangedSubviews: [shareImageButton, saveButton])
        secondaryRow.axis = .horizontal
        secondaryRow.alignment = .center
        secondaryRow.spacing = Spacing.gap
        secondaryRow.distribution = .fillEqually

        for button in [shareImageButton, saveButton] {
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
            button.addPressFeedback()
        }
        contentStack.addArrangedSubview(secondaryRow)
    }

    private static var emphasisTransformer: UIConfigurationTextAttributesTransformer {
        UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = TypographyV2.emphasis.font(maximumPointSize: 22)
            return outgoing
        }
    }

    private func setExportControlsEnabled(_ enabled: Bool) {
        shareImageButton.isEnabled = enabled
        saveButton.isEnabled = enabled
        let alpha: CGFloat = enabled ? 1 : 0.45
        shareImageButton.alpha = alpha
        saveButton.alpha = alpha
        for button in templateButtons.values {
            button.isEnabled = enabled
            button.alpha = enabled ? 1 : 0.55
        }
    }

    private func configureControls() {
        refreshTemplateSelection()
    }

    private func selectTemplate(_ template: QuoteShareCardTemplate) {
        guard activeExport == nil else { return }
        guard selectedTemplate != template else { return }
        selectedTemplate = template
        refreshTemplateSelection()
        renderPreview()
    }

    private func refreshTemplateSelection() {
        for (template, button) in templateButtons {
            let selected = template == selectedTemplate
            button.layer.borderColor = (selected ? Theme.primary : UIColor.clear).cgColor
            button.accessibilityTraits = selected ? [.button, .selected] : .button
        }
    }

    // MARK: - Rendering

    private func renderPreview() {
        guard activeExport == nil else {
            pendingPreviewRender = true
            return
        }
        var model = baseModel
        model.template = selectedTemplate
        let result = ListeningSummaryShareCardRenderer.renderResult(model)
        renderCount += 1
        latestRenderResult = result
        lastRenderedModel = model
        previewImageView.image = result.image
        previewImageView.accessibilityValue = "\(result.renderedShowCount) top shows"
    }

    // MARK: - Artwork

    private func startArtworkLoadIfNeeded() {
        for (index, show) in baseModel.topShows.enumerated() {
            guard show.artwork == nil,
                  let rawURL = show.artworkURL?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !rawURL.isEmpty
            else { continue }
            let key = show.key
            let expectedIndex = index
            artworkTasks.append(Task { [weak self] in
                guard let self else { return }
                let loaded = await self.artworkLoader(rawURL)
                guard !Task.isCancelled, !self.isInvalidated, let loaded else { return }
                var rgb = self.baseModel.paletteRGB
                if let data = loaded.pngData() {
                    rgb = await self.context.palette.dominantRGB(
                        fromArtworkData: data, cacheKey: rawURL
                    )
                }
                guard !Task.isCancelled, !self.isInvalidated else { return }
                self.applyLoadedArtwork(
                    loaded, rgb: rgb, forShowKey: key, expectedIndex: expectedIndex
                )
            })
        }
    }

    private func applyLoadedArtwork(
        _ image: UIImage,
        rgb: UInt32,
        forShowKey key: String,
        expectedIndex: Int
    ) {
        guard !isInvalidated else { return }
        if baseModel.topShows.indices.contains(expectedIndex),
           baseModel.topShows[expectedIndex].key == key {
            baseModel.topShows[expectedIndex].artwork = image
        } else if let index = baseModel.topShows.firstIndex(where: { $0.key == key }) {
            baseModel.topShows[index].artwork = image
        }
        if !paletteResolvedFromArtwork {
            paletteResolvedFromArtwork = true
            baseModel.paletteRGB = rgb
        }
        if activeExport != nil {
            pendingPreviewRender = true
        } else {
            renderPreview()
        }
    }

    private func applyPendingPreviewChangesIfNeeded() {
        guard activeExport == nil else { return }
        guard pendingPreviewRender else { return }
        pendingPreviewRender = false
        renderPreview()
    }

    // MARK: - Export lifecycle (strictly exclusive, token-owned)

    private func makeCurrentSnapshot() -> ListeningSummaryShareSnapshot? {
        guard let result = latestRenderResult,
              let png = result.image.pngData(),
              let model = lastRenderedModel
        else { return nil }
        return ListeningSummaryShareSnapshot(
            image: result.image,
            pngData: png,
            model: model
        )
    }

    private func beginExport(
        _ kind: ExportOperation.Kind
    ) -> (snapshot: ListeningSummaryShareSnapshot, operation: ExportOperation)? {
        guard exportStateIsCurrent() else {
            if !isInvalidated { invalidateAndDismiss() }
            return nil
        }
        guard !isInvalidated, activeExport == nil, presentedViewController == nil else {
            return nil
        }
        guard let snapshot = makeCurrentSnapshot() else { return nil }
        nextExportToken &+= 1
        let operation = ExportOperation(kind: kind, token: nextExportToken)
        activeExport = operation
        frozenExportSnapshot = snapshot
        setExportControlsEnabled(false)
        return (snapshot, operation)
    }

    private func isActive(_ operation: ExportOperation) -> Bool {
        activeExport == operation
    }

    private func completeExport(_ operation: ExportOperation) {
        guard activeExport == operation else { return }
        activeExport = nil
        frozenExportSnapshot = nil
        setExportControlsEnabled(true)
        applyPendingPreviewChangesIfNeeded()
    }

    func shareImageTapped() {
        guard let (snapshot, operation) = beginExport(.share) else { return }
        let activity = UIActivityViewController(
            activityItems: [snapshot.image], applicationActivities: nil
        )
        if let popover = activity.popoverPresentationController {
            popover.sourceView = shareImageButton
            popover.sourceRect = shareImageButton.bounds
            popover.permittedArrowDirections = []
        }
        activeActivity = activity
        activity.completionWithItemsHandler = { [weak self, weak activity] _, _, _, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.activeActivity === activity {
                    self.activeActivity = nil
                }
                self.completeExport(operation)
            }
        }
        present(activity, animated: true)
    }

    func saveTapped() {
        guard let (snapshot, operation) = beginExport(.save) else { return }
        let status = photoAccess.authorizationStatus()
        switch status {
        case .authorized, .limited:
            performPhotoSave(snapshot, operation: operation)
        case .notDetermined:
            saveTask = Task { [weak self] in
                guard let self else { return }
                let newStatus = await self.photoAccess.requestAuthorization()
                guard !Task.isCancelled,
                      self.exportStateIsCurrent(),
                      self.isActive(operation)
                else {
                    if !Task.isCancelled && !self.exportStateIsCurrent() {
                        self.invalidateAndDismiss()
                    }
                    return
                }
                if newStatus == .authorized || newStatus == .limited {
                    self.performPhotoSave(snapshot, operation: operation)
                } else {
                    self.completeExport(operation)
                    self.presentPhotoDeniedAlert()
                }
            }
        case .denied, .restricted:
            completeExport(operation)
            presentPhotoDeniedAlert()
        @unknown default:
            completeExport(operation)
            presentPhotoDeniedAlert()
        }
    }

    private func performPhotoSave(
        _ snapshot: ListeningSummaryShareSnapshot,
        operation: ExportOperation
    ) {
        guard exportStateIsCurrent(), isActive(operation) else {
            if !isInvalidated { invalidateAndDismiss() }
            return
        }
        saveTask = Task { [weak self] in
            guard let self,
                  !Task.isCancelled,
                  self.exportStateIsCurrent(),
                  self.isActive(operation)
            else { return }
            let saved = await self.photoAccess.saveImage(snapshot.image)
            guard !Task.isCancelled,
                  self.exportStateIsCurrent(),
                  self.isActive(operation)
            else { return }
            self.completeExport(operation)
            self.showToast(saved ? "Saved to Photos" : "Couldn't save image")
        }
    }

    private func presentPhotoDeniedAlert() {
        guard !isInvalidated, presentedViewController == nil else { return }
        let alert = UIAlertController(
            title: "Allow Photos Access",
            message: "To save a listening summary, allow Anycast to add photos in Settings.",
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: "Open Settings", style: .default) { [weak self] _ in
            self?.activeAlert = nil
            self?.photoAccess.openSettings()
        })
        alert.addAction(UIAlertAction(title: "Cancel", style: .cancel) { [weak self] _ in
            self?.activeAlert = nil
        })
        activeAlert = alert
        present(alert, animated: true)
    }

    private func showToast(_ message: String) {
        guard let window = view.window ?? presentingViewController?.view.window else { return }
        ToastPresenter.shared.show(message, in: window, duration: 2)
    }
}
