import AnycastKit
import Photos
import UIKit

/// Photos authorization/save seam so the sheet can be tested without touching
/// the real Photos library or opening Settings.
struct QuoteSharePhotoAccess {
    var authorizationStatus: () -> PHAuthorizationStatus
    var requestAuthorization: () async -> PHAuthorizationStatus
    var saveImage: (UIImage) async -> Bool
    var openSettings: () -> Void

    static func production() -> QuoteSharePhotoAccess {
        QuoteSharePhotoAccess(
            authorizationStatus: {
                PHPhotoLibrary.authorizationStatus(for: .addOnly)
            },
            requestAuthorization: {
                await PHPhotoLibrary.requestAuthorization(for: .addOnly)
            },
            saveImage: { image in
                await withCheckedContinuation { continuation in
                    PHPhotoLibrary.shared().performChanges({
                        PHAssetChangeRequest.creationRequestForAsset(from: image)
                    }, completionHandler: { success, _ in
                        continuation.resume(returning: success)
                    })
                }
            },
            openSettings: {
                guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
                UIApplication.shared.open(url)
            }
        )
    }
}

/// Frozen export payload: the exact image and PNG bytes captured when the
/// listener taps Share Image or Save, so late short-link resolution can never
/// mutate an in-flight export.
struct QuoteShareCardSnapshot {
    let image: UIImage
    let pngData: Data
    let wasTruncated: Bool
    let model: QuoteShareCardModel
}

/// Reusable quote card preview sheet shared by transcript selection, AI
/// Summary notable quotes, and saved Moments. Renders immediately with the
/// generic Anycast destination, upgrades the preview when a privacy-approved
/// public short link resolves, and freezes an export snapshot synchronously
/// on Share Image / Save.
final class QuoteShareSheetViewController: UIViewController {

    private enum Layout {
        static let horizontal: CGFloat = Spacing.pageH
        static let topInset: CGFloat = Spacing.md
        static let previewHeight: CGFloat = 360
        static let previewCorner: CGFloat = 18
        static let contentGap: CGFloat = Spacing.gap
    }

    private let context: UIContext
    private let dismissOnAuthChange: Bool
    private let shareResolver: (String, String, Int?) async -> URL?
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

    private var baseModel: QuoteShareCardModel
    private var artwork: UIImage?
    private var paletteRGB: UInt32
    private var selectedTemplate: QuoteShareCardTemplate
    private var resolvedShortLink: URL?
    private var pendingResolvedShortLink: URL?
    private var pendingPreviewRender = false
    private var activeExport: ExportOperation?
    private var nextExportToken = 0
    private var shareTask: Task<Void, Never>?
    private var artworkTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var shareRequestToken: Int = 0
    private var openingUID: String?
    private var openingGeneration: UInt64 = 0
    private var authObserverToken: UUID?
    private(set) var isInvalidated = false

    // MARK: - State exposed to hosted tests

    private(set) var latestRenderResult: QuoteShareCardRenderResult?
    private(set) var lastRenderedModel: QuoteShareCardModel?
    private(set) var frozenExportSnapshot: QuoteShareCardSnapshot?
    var resolvedShortLinkForTests: URL? { resolvedShortLink }
    private(set) var shareResolutionCallCount = 0
    private(set) var renderCount = 0
    var isExporting: Bool { activeExport != nil }
    var activeExportToken: Int? { activeExport?.token }
    var hasPendingPreviewRenderForTests: Bool { pendingPreviewRender }

    // MARK: - Views

    let previewImageView = UIImageView()
    let truncationNoticeLabel = UILabel()
    let languageControl = UISegmentedControl(items: QuoteShareCardLanguageMode.allCases.map(\.title))
    let noteToggleRow = UIView()
    let includeNoteSwitch = UISwitch()
    let shareImageButton = UIButton(type: .system)
    let saveButton = UIButton(type: .system)
    let copyTextButton = UIButton(type: .system)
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
        model: QuoteShareCardModel,
        dismissOnAuthChange: Bool = false,
        shareResolver: ((String, String, Int?) async -> URL?)? = nil,
        artworkLoader: ((String) async -> UIImage?)? = nil,
        photoAccess: QuoteSharePhotoAccess? = nil
    ) {
        self.context = context
        // A Moment or any note-bearing quote is account-bound content and must
        // disappear if the active account changes or signs out.
        self.dismissOnAuthChange = dismissOnAuthChange || model.trimmedNote != nil
        self.openingUID = context.auth.currentUID
        self.openingGeneration = context.auth.authGeneration
        var normalized = model
        // Personal notes are strictly opt-in and start off even when present.
        normalized.includeNote = false
        self.baseModel = normalized
        self.selectedTemplate = model.template
        self.paletteRGB = model.paletteRGB
        self.artwork = model.artwork
        self.resolvedShortLink = model.validResolvedShortLink
        self.shareResolver = shareResolver ?? { rssFeedURL, enclosureURL, startSeconds in
            await context.api.createEpisodeShareV2(
                rssFeedURL: rssFeedURL,
                enclosureURL: enclosureURL,
                startSeconds: startSeconds
            )
        }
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
        overrideUserInterfaceStyle = .dark
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit {
        MainActor.assumeIsolated {
            shareTask?.cancel()
            artworkTask?.cancel()
            saveTask?.cancel()
            if let authObserverToken {
                context.auth.removeUIDObserver(authObserverToken)
            }
        }
    }

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        Theme.installPlayerBase(on: view)
        if dismissOnAuthChange {
            authObserverToken = context.auth.addUIDObserver { [weak self] _ in
                self?.authDidChange()
            }
        }
        buildChrome()
        configureControls()
        // Render immediately with the generic fallback so export never waits
        // on networking.
        renderPreview()
        startArtworkLoadIfNeeded()
        startShortLinkResolutionIfNeeded()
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
            pendingResolvedShortLink = nil
            pendingPreviewRender = false
        }
    }

    private func cancelAsyncWork() {
        shareRequestToken &+= 1
        shareTask?.cancel()
        shareTask = nil
        artworkTask?.cancel()
        artworkTask = nil
        saveTask?.cancel()
        saveTask = nil
    }

    // MARK: - Account safety

    private func authDidChange() {
        guard dismissOnAuthChange, !isInvalidated else { return }
        let uid = context.auth.currentUID
        let generation = context.auth.authGeneration
        guard uid != openingUID || generation != openingGeneration else { return }
        invalidateAndDismiss()
    }

    /// Immediately closes any presented activity/alert and the sheet itself.
    /// Used on account transitions and by Moments' existing invalidation path.
    func invalidateAndDismiss() {
        guard !isInvalidated else { return }
        isInvalidated = true
        cancelAsyncWork()
        activeExport = nil
        frozenExportSnapshot = nil
        pendingResolvedShortLink = nil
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
        titleLabel.text = "Share Quote"
        titleLabel.font = TypographyV2.emphasis.font()
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textColor = Theme.playerText
        titleLabel.numberOfLines = 1
        titleLabel.accessibilityTraits = .header

        closeButton.configuration?.baseBackgroundColor = Theme.playerText.withAlphaComponent(0.08)
        closeButton.configuration?.baseForegroundColor = Theme.playerText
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
        scrollView.keyboardDismissMode = .interactive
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
        buildTruncationNotice()
        buildTemplatePicker()
        buildLanguageControl()
        buildNoteToggle()
        buildActions()
    }

    private func buildPreview() {
        let container = UIView()
        container.backgroundColor = Theme.playerText.withAlphaComponent(0.06)
        container.layer.cornerRadius = Layout.previewCorner
        container.layer.cornerCurve = .continuous
        container.translatesAutoresizingMaskIntoConstraints = false

        previewImageView.contentMode = .scaleAspectFit
        previewImageView.clipsToBounds = true
        previewImageView.layer.cornerRadius = 12
        previewImageView.layer.cornerCurve = .continuous
        previewImageView.backgroundColor = .clear
        previewImageView.isAccessibilityElement = true
        previewImageView.accessibilityLabel = "Quote card preview"
        previewImageView.accessibilityIdentifier = "quote-share-preview"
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

    private func buildTruncationNotice() {
        truncationNoticeLabel.text = "Long passage trimmed to fit card"
        truncationNoticeLabel.font = TypographyV2.meta.font()
        truncationNoticeLabel.adjustsFontForContentSizeCategory = true
        truncationNoticeLabel.textColor = Theme.primary
        truncationNoticeLabel.textAlignment = .center
        truncationNoticeLabel.numberOfLines = 0
        truncationNoticeLabel.isHidden = true
        truncationNoticeLabel.accessibilityIdentifier = "quote-share-truncation-notice"
        contentStack.addArrangedSubview(truncationNoticeLabel)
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
            button.accessibilityIdentifier = "quote-share-template-\(template.rawValue)"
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

    private func buildLanguageControl() {
        languageControl.selectedSegmentIndex = 0
        languageControl.backgroundColor = Theme.playerText.withAlphaComponent(0.08)
        languageControl.selectedSegmentTintColor = Theme.primary
        languageControl.setTitleTextAttributes([
            .foregroundColor: Theme.playerText,
            .font: TypographyV2.meta.font(maximumPointSize: 20),
        ], for: .normal)
        languageControl.setTitleTextAttributes([
            .foregroundColor: Theme.onPrimary,
            .font: TypographyV2.emphasis.font(maximumPointSize: 20),
        ], for: .selected)
        languageControl.accessibilityIdentifier = "quote-share-language"
        languageControl.accessibilityLabel = "Language"
        languageControl.addAction(UIAction { [weak self] _ in
            self?.languageChanged()
        }, for: .valueChanged)
        languageControl.isHidden = !baseModel.hasTranslation
        contentStack.addArrangedSubview(languageControl)
    }

    private func buildNoteToggle() {
        noteToggleRow.translatesAutoresizingMaskIntoConstraints = false

        let label = UILabel()
        label.text = "Include note"
        label.font = TypographyV2.body.font()
        label.adjustsFontForContentSizeCategory = true
        label.textColor = Theme.playerText
        label.numberOfLines = 1
        label.translatesAutoresizingMaskIntoConstraints = false

        includeNoteSwitch.isOn = false
        includeNoteSwitch.onTintColor = Theme.primary
        includeNoteSwitch.accessibilityLabel = "Include note"
        includeNoteSwitch.accessibilityIdentifier = "quote-share-include-note"
        includeNoteSwitch.translatesAutoresizingMaskIntoConstraints = false
        includeNoteSwitch.addAction(UIAction { [weak self] _ in
            self?.noteToggleChanged()
        }, for: .valueChanged)

        noteToggleRow.addSubview(label)
        noteToggleRow.addSubview(includeNoteSwitch)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: noteToggleRow.leadingAnchor),
            label.centerYAnchor.constraint(equalTo: noteToggleRow.centerYAnchor),
            label.trailingAnchor.constraint(
                lessThanOrEqualTo: includeNoteSwitch.leadingAnchor, constant: -Spacing.gap
            ),
            includeNoteSwitch.trailingAnchor.constraint(equalTo: noteToggleRow.trailingAnchor),
            includeNoteSwitch.topAnchor.constraint(equalTo: noteToggleRow.topAnchor, constant: 2),
            includeNoteSwitch.bottomAnchor.constraint(equalTo: noteToggleRow.bottomAnchor, constant: -2),
            noteToggleRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
        ])
        noteToggleRow.isHidden = !baseModel.hasNote
        contentStack.addArrangedSubview(noteToggleRow)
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
        shareImageButton.accessibilityIdentifier = "quote-share-share-image"
        shareImageButton.addAction(UIAction { [weak self] _ in
            self?.shareImageTapped()
        }, for: .touchUpInside)

        var saveConfig = UIButton.Configuration.filled()
        saveConfig.title = "Save"
        saveConfig.baseBackgroundColor = Theme.playerText.withAlphaComponent(0.12)
        saveConfig.baseForegroundColor = Theme.playerText
        saveConfig.cornerStyle = .capsule
        saveConfig.contentInsets = NSDirectionalEdgeInsets(
            top: 12, leading: 16, bottom: 12, trailing: 16
        )
        saveConfig.titleTextAttributesTransformer = Self.emphasisTransformer
        saveButton.configuration = saveConfig
        saveButton.accessibilityLabel = "Save"
        saveButton.accessibilityIdentifier = "quote-share-save"
        saveButton.addAction(UIAction { [weak self] _ in
            self?.saveTapped()
        }, for: .touchUpInside)

        var copyConfig = UIButton.Configuration.plain()
        copyConfig.title = "Copy Text"
        copyConfig.image = AppIcons.copy
        copyConfig.imagePadding = 5
        copyConfig.baseForegroundColor = Theme.playerSecondary
        copyConfig.contentInsets = NSDirectionalEdgeInsets(
            top: 12, leading: 12, bottom: 12, trailing: 12
        )
        copyConfig.titleTextAttributesTransformer = Self.emphasisTransformer
        copyTextButton.configuration = copyConfig
        copyTextButton.accessibilityLabel = "Copy Text"
        copyTextButton.accessibilityIdentifier = "quote-share-copy-text"
        copyTextButton.addAction(UIAction { [weak self] _ in
            self?.copyTextTapped()
        }, for: .touchUpInside)

        let secondaryRow = UIStackView(arrangedSubviews: [saveButton, copyTextButton])
        secondaryRow.axis = .horizontal
        secondaryRow.alignment = .center
        secondaryRow.spacing = Spacing.gap
        secondaryRow.distribution = .fillEqually

        for button in [shareImageButton, saveButton, copyTextButton] {
            button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
            button.addPressFeedback()
        }
        contentStack.addArrangedSubview(shareImageButton)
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
        var controls: [UIControl] = [
            languageControl, includeNoteSwitch, shareImageButton, saveButton, copyTextButton,
        ]
        for button in templateButtons.values {
            controls.append(button)
        }
        for control in controls {
            control.isEnabled = enabled
        }
        let buttonAlpha: CGFloat = enabled ? 1 : 0.45
        shareImageButton.alpha = buttonAlpha
        saveButton.alpha = buttonAlpha
        let templateAlpha: CGFloat = enabled ? 1 : 0.55
        for button in templateButtons.values {
            button.alpha = templateAlpha
        }
    }

    private func configureControls() {
        if let mode = QuoteShareCardLanguageMode.allCases.firstIndex(of: baseModel.effectiveLanguageMode) {
            languageControl.selectedSegmentIndex = mode
        } else {
            languageControl.selectedSegmentIndex = 0
        }
        languageControl.isHidden = !baseModel.hasTranslation
        includeNoteSwitch.isOn = false
        noteToggleRow.isHidden = !baseModel.hasNote
        refreshTemplateSelection()
    }

    private func selectTemplate(_ template: QuoteShareCardTemplate) {
        guard activeExport == nil else { return }
        guard selectedTemplate != template else { return }
        selectedTemplate = template
        refreshTemplateSelection()
        renderPreview()
    }

    private func languageChanged() {
        guard activeExport == nil else {
            restoreLanguageSelection()
            return
        }
        renderPreview()
    }

    private func restoreLanguageSelection() {
        let mode = lastRenderedModel?.effectiveLanguageMode ?? baseModel.effectiveLanguageMode
        if let index = QuoteShareCardLanguageMode.allCases.firstIndex(of: mode) {
            languageControl.selectedSegmentIndex = index
        }
    }

    func noteToggleChanged() {
        guard activeExport == nil else {
            includeNoteSwitch.isOn = lastRenderedModel?.includeNote ?? false
            return
        }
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

    private var selectedLanguageMode: QuoteShareCardLanguageMode {
        guard baseModel.hasTranslation else { return .original }
        let index = languageControl.selectedSegmentIndex
        guard QuoteShareCardLanguageMode.allCases.indices.contains(index) else { return .original }
        return QuoteShareCardLanguageMode.allCases[index]
    }

    private func renderPreview() {
        guard activeExport == nil else {
            pendingPreviewRender = true
            return
        }
        var model = baseModel
        model.template = selectedTemplate
        model.languageMode = selectedLanguageMode
        model.includeNote = includeNoteSwitch.isOn
        model.artwork = artwork
        model.paletteRGB = paletteRGB
        model.resolvedShortLink = resolvedShortLink
        let result = QuoteShareCardRenderer.render(model)
        renderCount += 1
        latestRenderResult = result
        lastRenderedModel = model
        previewImageView.image = result.image
        let truncated = result.wasTruncated
        truncationNoticeLabel.isHidden = !truncated
        previewImageView.accessibilityValue = truncated
            ? "Long passage trimmed to fit card"
            : nil
    }

    // MARK: - Async enrichment

    private func startArtworkLoadIfNeeded() {
        guard artwork == nil,
              let rawURL = baseModel.artworkURL?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawURL.isEmpty
        else { return }
        let token = shareRequestToken
        artworkTask = Task { [weak self] in
            guard let self else { return }
            let loaded = await self.artworkLoader(rawURL)
            guard !Task.isCancelled, let loaded else { return }
            guard token == self.shareRequestToken, !self.isInvalidated else { return }
            // Downsample palette input as well so no full-resolution image is
            // retained or quantized.
            var rgb = self.paletteRGB
            if let data = loaded.pngData() {
                rgb = await self.context.palette.dominantRGB(
                    fromArtworkData: data, cacheKey: rawURL
                )
            }
            guard !Task.isCancelled, token == self.shareRequestToken, !self.isInvalidated else { return }
            self.artwork = loaded
            self.paletteRGB = rgb
            if self.activeExport != nil {
                self.pendingPreviewRender = true
            } else {
                self.renderPreview()
            }
        }
    }

    private func startShortLinkResolutionIfNeeded() {
        guard let rss = baseModel.rssFeedURL,
              let enclosure = baseModel.enclosureURL,
              SharePrivacyFilter.allowsPublicShare(
                  rssFeedURL: rss, enclosureURL: enclosure
              )
        else { return }
        let startSeconds: Int? = {
            guard let start = baseModel.startMilliseconds, start > 0 else { return nil }
            return start / 1000
        }()
        let token = shareRequestToken
        shareResolutionCallCount += 1
        shareTask = Task { [weak self] in
            guard let self else { return }
            let resolved = await self.shareResolver(rss, enclosure, startSeconds)
            guard !Task.isCancelled else { return }
            guard token == self.shareRequestToken, !self.isInvalidated else { return }
            guard let resolved, self.isValidResolvedLink(resolved) else { return }
            self.applyResolvedShortLink(resolved)
        }
    }

    private func isValidResolvedLink(_ url: URL) -> Bool {
        guard SharePrivacyFilter.allowsPublicShare(
            rssFeedURL: baseModel.rssFeedURL,
            enclosureURL: baseModel.enclosureURL
        ),
        SharePrivacyFilter.isApprovedPublicShareDestination(url)
        else { return false }
        return true
    }

    private func applyResolvedShortLink(_ url: URL) {
        guard !isInvalidated, isValidResolvedLink(url) else { return }
        if activeExport != nil {
            pendingResolvedShortLink = url
            pendingPreviewRender = true
            return
        }
        resolvedShortLink = url
        baseModel.resolvedShortLink = url
        renderPreview()
    }

    private func applyPendingPreviewChangesIfNeeded() {
        guard activeExport == nil else { return }
        var needsRender = pendingPreviewRender
        if let pending = pendingResolvedShortLink {
            pendingResolvedShortLink = nil
            if isValidResolvedLink(pending), pending != resolvedShortLink {
                resolvedShortLink = pending
                baseModel.resolvedShortLink = pending
                needsRender = true
            }
        }
        pendingPreviewRender = false
        if needsRender {
            renderPreview()
        }
    }

    // MARK: - Export lifecycle (strictly exclusive, token-owned)

    private func makeCurrentSnapshot() -> QuoteShareCardSnapshot? {
        guard let result = latestRenderResult,
              let png = result.image.pngData(),
              let model = lastRenderedModel
        else { return nil }
        return QuoteShareCardSnapshot(
            image: result.image,
            pngData: png,
            wasTruncated: result.wasTruncated,
            model: model
        )
    }

    private func beginExport(
        _ kind: ExportOperation.Kind
    ) -> (snapshot: QuoteShareCardSnapshot, operation: ExportOperation)? {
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
                      !self.isInvalidated,
                      self.isActive(operation)
                else { return }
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
        _ snapshot: QuoteShareCardSnapshot,
        operation: ExportOperation
    ) {
        guard !isInvalidated, isActive(operation) else { return }
        saveTask = Task { [weak self] in
            guard let self,
                  !Task.isCancelled,
                  !self.isInvalidated,
                  self.isActive(operation)
            else { return }
            let saved = await self.photoAccess.saveImage(snapshot.image)
            guard !Task.isCancelled,
                  !self.isInvalidated,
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
            message: "To save a quote card, allow Anycast to add photos in Settings.",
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

    private func copyTextTapped() {
        guard !isInvalidated, activeExport == nil else { return }
        var parts = (lastRenderedModel ?? baseModel).displayEntries().map(\.text)
        let includeNote = lastRenderedModel?.includeNote ?? includeNoteSwitch.isOn
        if includeNote, let note = baseModel.trimmedNote {
            parts.append("Note: \(note)")
        }
        let text = parts.joined(separator: "\n")
        guard !text.isEmpty else { return }
        UIPasteboard.general.string = text
        showToast("Copied")
    }

    private func showToast(_ message: String) {
        guard let window = view.window ?? presentingViewController?.view.window else { return }
        ToastPresenter.shared.show(message, in: window, duration: 2)
    }
}
