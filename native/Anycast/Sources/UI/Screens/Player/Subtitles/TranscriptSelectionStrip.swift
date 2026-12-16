import UIKit

/// Pure formatting for the selection range summary pill.
enum TranscriptSelectionSummary {
    struct Content: Equatable {
        let lineCount: Int
        let startMilliseconds: Int
        let endMilliseconds: Int
        let text: String
        let accessibilityText: String

        init(lineCount: Int, startMilliseconds: Int, endMilliseconds: Int) {
            let count = max(lineCount, 1)
            self.lineCount = count
            self.startMilliseconds = startMilliseconds
            self.endMilliseconds = endMilliseconds
            let lines = count == 1 ? "1 line" : "\(count) lines"
            let start = LyricsTimestamp.string(milliseconds: startMilliseconds)
            let end = LyricsTimestamp.string(milliseconds: max(startMilliseconds, endMilliseconds))
            if count > 1, endMilliseconds != startMilliseconds {
                let range = "\(start) – \(end)"
                self.text = "\(lines) · \(range)"
                self.accessibilityText = "\(lines) selected, \(start) to \(end)"
            } else {
                self.text = "\(lines) · \(start)"
                self.accessibilityText = "\(lines) selected, \(start)"
            }
        }
    }
}

/// The floating primary action bar shown while a transcript passage is
/// selected: a compact range summary pill over a dark player action bar with
/// first-class Keep/Edit, Share, Ask AI, ••• (Copy, Play from here), and ×.
final class TranscriptSelectionStrip: UIView {

    enum KeepMode: Equatable {
        case keep
        case edit
    }

    private enum Metrics {
        static let actionHeight: CGFloat = 52
        static let inset: CGFloat = 4
        static let summaryHeight: CGFloat = 28
        static let summaryGap: CGFloat = 8
        static let riseOffset: CGFloat = 12
        static let riseDuration: TimeInterval = 0.25
        static let crossfade: TimeInterval = 0.15
    }

    var onAsk: (() -> Void)?
    var onClear: (() -> Void)?
    var onPlay: (() -> Void)?
    var onKeep: (() -> Void)?
    var onCopy: (() -> Void)?
    var onShare: (() -> Void)?

    private(set) var isShown = false
    private(set) var currentSummary: TranscriptSelectionSummary.Content?

    private let summaryPill = UIView()
    private let summaryLabel = UILabel()
    private let actionBar = UIView()
    private let buttonScroll = UIScrollView()
    private let actionStack = UIStackView()
    private let keepButton = UIButton(type: .system)
    private let shareButton = UIButton(type: .system)
    private let askButton = UIButton(type: .system)
    private let moreButton = AnycastIconButton(
        style: .plain, icon: AppIcons.more, accessibilityLabel: "More actions",
        diameter: 44, glyphSize: 17
    )
    private let clearButton = AnycastIconButton(
        style: .plain, icon: AppIcons.close, accessibilityLabel: "Clear selection",
        diameter: 44, glyphSize: 13
    )
    private var keepMode: KeepMode = .keep
    private var keepEnabled = true

    override init(frame: CGRect) {
        super.init(frame: frame)
        overrideUserInterfaceStyle = .dark
        alpha = 0
        isHidden = true
        isUserInteractionEnabled = false

        summaryPill.backgroundColor = Theme.playerBackground
        summaryPill.layer.cornerRadius = Metrics.summaryHeight / 2
        summaryPill.layer.cornerCurve = .continuous
        summaryPill.layer.shadowColor = UIColor.black.cgColor
        summaryPill.layer.shadowOpacity = 0.22
        summaryPill.layer.shadowRadius = 10
        summaryPill.layer.shadowOffset = CGSize(width: 0, height: 3)

        summaryLabel.font = TypographyV2.meta.font()
        summaryLabel.adjustsFontForContentSizeCategory = true
        summaryLabel.textColor = Theme.playerSecondary
        summaryLabel.numberOfLines = 1
        summaryLabel.lineBreakMode = .byTruncatingTail
        summaryLabel.isAccessibilityElement = false
        summaryPill.isAccessibilityElement = true
        summaryPill.accessibilityTraits = .staticText

        actionBar.backgroundColor = Theme.playerBackground
        actionBar.layer.cornerRadius = Metrics.actionHeight / 2
        actionBar.layer.cornerCurve = .continuous
        actionBar.layer.shadowColor = UIColor.black.cgColor
        actionBar.layer.shadowOpacity = 0.25
        actionBar.layer.shadowRadius = 12
        actionBar.layer.shadowOffset = CGSize(width: 0, height: 4)

        configureButtons()
        rebuildMenu()

        buttonScroll.showsHorizontalScrollIndicator = false
        buttonScroll.showsVerticalScrollIndicator = false
        buttonScroll.alwaysBounceHorizontal = false
        buttonScroll.backgroundColor = .clear
        actionStack.axis = .horizontal
        actionStack.alignment = .center
        actionStack.spacing = 2
        actionStack.translatesAutoresizingMaskIntoConstraints = false

        for view in [summaryPill, actionBar, summaryLabel, buttonScroll, moreButton, clearButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        addSubview(summaryPill)
        summaryPill.addSubview(summaryLabel)
        addSubview(actionBar)
        actionBar.addSubview(buttonScroll)
        buttonScroll.addSubview(actionStack)
        for button in [keepButton, shareButton, askButton] {
            actionStack.addArrangedSubview(button)
        }
        actionStack.addArrangedSubview(moreButton)
        actionStack.addArrangedSubview(clearButton)

        let barHeight = actionBar.heightAnchor.constraint(equalToConstant: Metrics.actionHeight)
        barHeight.priority = .defaultHigh
        NSLayoutConstraint.activate([
            summaryPill.topAnchor.constraint(equalTo: topAnchor),
            summaryPill.centerXAnchor.constraint(equalTo: centerXAnchor),
            summaryPill.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor),
            summaryPill.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor),
            summaryPill.heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.summaryHeight),

            summaryLabel.leadingAnchor.constraint(equalTo: summaryPill.leadingAnchor, constant: 12),
            summaryLabel.trailingAnchor.constraint(equalTo: summaryPill.trailingAnchor, constant: -12),
            summaryLabel.centerYAnchor.constraint(equalTo: summaryPill.centerYAnchor),
            summaryLabel.topAnchor.constraint(greaterThanOrEqualTo: summaryPill.topAnchor, constant: 4),
            summaryLabel.bottomAnchor.constraint(lessThanOrEqualTo: summaryPill.bottomAnchor, constant: -4),

            actionBar.topAnchor.constraint(equalTo: summaryPill.bottomAnchor, constant: Metrics.summaryGap),
            actionBar.leadingAnchor.constraint(equalTo: leadingAnchor),
            actionBar.trailingAnchor.constraint(equalTo: trailingAnchor),
            actionBar.bottomAnchor.constraint(equalTo: bottomAnchor),
            actionBar.heightAnchor.constraint(greaterThanOrEqualToConstant: 44),
            barHeight,

            buttonScroll.leadingAnchor.constraint(equalTo: actionBar.leadingAnchor, constant: Metrics.inset),
            buttonScroll.trailingAnchor.constraint(equalTo: actionBar.trailingAnchor, constant: -Metrics.inset),
            buttonScroll.topAnchor.constraint(equalTo: actionBar.topAnchor, constant: Metrics.inset),
            buttonScroll.bottomAnchor.constraint(equalTo: actionBar.bottomAnchor, constant: -Metrics.inset),

            actionStack.leadingAnchor.constraint(equalTo: buttonScroll.contentLayoutGuide.leadingAnchor),
            actionStack.trailingAnchor.constraint(equalTo: buttonScroll.contentLayoutGuide.trailingAnchor),
            actionStack.topAnchor.constraint(equalTo: buttonScroll.contentLayoutGuide.topAnchor),
            actionStack.bottomAnchor.constraint(equalTo: buttonScroll.contentLayoutGuide.bottomAnchor),
            actionStack.heightAnchor.constraint(equalTo: buttonScroll.frameLayoutGuide.heightAnchor),
            actionStack.widthAnchor.constraint(greaterThanOrEqualTo: buttonScroll.frameLayoutGuide.widthAnchor),
        ])

        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) {
            (strip: TranscriptSelectionStrip, _: UITraitCollection) in
            strip.refreshButtonTypography()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    // MARK: - Configuration

    private func configureButtons() {
        configure(keepButton, title: "Keep", icon: AppIcons.keepMoment, emphasized: true)
        configure(shareButton, title: "Share", icon: AppIcons.share, emphasized: false)
        configure(askButton, title: "Ask AI", icon: AppIcons.aiChat, emphasized: false)

        keepButton.addAction(UIAction { [weak self] _ in self?.onKeep?() }, for: .touchUpInside)
        shareButton.addAction(UIAction { [weak self] _ in self?.onShare?() }, for: .touchUpInside)
        askButton.addAction(UIAction { [weak self] _ in self?.onAsk?() }, for: .touchUpInside)

        moreButton.configuration?.baseForegroundColor = Theme.playerText
        moreButton.showsMenuAsPrimaryAction = true
        clearButton.configuration?.baseForegroundColor = Theme.playerText
        clearButton.addAction(UIAction { [weak self] _ in self?.onClear?() }, for: .touchUpInside)

        keepButton.accessibilityLabel = "Keep"
        shareButton.accessibilityLabel = "Share"
        askButton.accessibilityLabel = "Ask AI"
        moreButton.accessibilityLabel = "More actions"
        clearButton.accessibilityLabel = "Clear selection"
    }

    private func configure(_ button: UIButton, title: String, icon: UIImage?, emphasized: Bool) {
        var configuration = emphasized ? UIButton.Configuration.filled() : UIButton.Configuration.plain()
        configuration.title = title
        configuration.image = icon
        configuration.imagePadding = 5
        if let icon {
            configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(
                pointSize: 13, weight: .medium
            )
            _ = icon
        }
        if emphasized {
            configuration.baseBackgroundColor = Theme.primary
            configuration.baseForegroundColor = Theme.onPrimary
            configuration.cornerStyle = .capsule
            configuration.contentInsets = NSDirectionalEdgeInsets(
                top: 8, leading: 12, bottom: 8, trailing: 14
            )
        } else {
            configuration.baseForegroundColor = Theme.playerText
            configuration.contentInsets = NSDirectionalEdgeInsets(
                top: 8, leading: 9, bottom: 8, trailing: 9
            )
        }
        configuration.titleTextAttributesTransformer = Self.titleTransformer
        button.configuration = configuration
        button.titleLabel?.adjustsFontForContentSizeCategory = true
        button.titleLabel?.numberOfLines = 1
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.heightAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        button.addPressFeedback()
    }

    private static var titleTransformer: UIConfigurationTextAttributesTransformer {
        UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = TypographyV2.emphasis.font(maximumPointSize: 24)
            return outgoing
        }
    }

    private func refreshButtonTypography() {
        for button in [keepButton, shareButton, askButton] {
            button.configuration?.titleTextAttributesTransformer = Self.titleTransformer
        }
    }

    private func rebuildMenu() {
        moreButton.menu = UIMenu(children: [
            UIAction(title: "Copy", image: AppIcons.copy) { [weak self] _ in self?.onCopy?() },
            UIAction(title: "Play from here", image: AppIcons.play) { [weak self] _ in self?.onPlay?() },
        ])
    }

    /// Updates the compact summary pill ("3 lines · 12:11 – 12:34").
    func setSummary(lineCount: Int, startMilliseconds: Int, endMilliseconds: Int, animated: Bool = true) {
        let content = TranscriptSelectionSummary.Content(
            lineCount: lineCount, startMilliseconds: startMilliseconds, endMilliseconds: endMilliseconds
        )
        currentSummary = content
        summaryPill.accessibilityLabel = content.accessibilityText
        guard summaryLabel.text != content.text else { return }
        if animated, window != nil, !UIAccessibility.isReduceMotionEnabled {
            UIView.transition(
                with: summaryLabel, duration: Metrics.crossfade, options: .transitionCrossDissolve
            ) {
                self.summaryLabel.text = content.text
            }
        } else {
            summaryLabel.text = content.text
        }
    }

    /// Keeps the primary action title truthful: Keep for a new passage, Edit
    /// when the exact range matches an existing Moment.
    func setKeep(_ mode: KeepMode, enabled: Bool) {
        keepMode = mode
        keepEnabled = enabled
        let title = mode == .edit ? "Edit" : "Keep"
        var configuration = keepButton.configuration ?? .filled()
        configuration.title = title
        keepButton.configuration = configuration
        keepButton.isEnabled = enabled
        keepButton.accessibilityLabel = title
        if mode == .edit {
            keepButton.accessibilityHint = "Edit or delete this Moment"
        } else {
            keepButton.accessibilityHint = "Keep this passage as a Moment"
        }
        shareButton.isEnabled = enabled
        askButton.isEnabled = enabled
    }

    /// Compatibility accessor for callers that only know whether a moment is
    /// kept; editing still means the primary action targets that Moment.
    func setKept(_ kept: Bool, enabled: Bool) {
        setKeep(kept ? .edit : .keep, enabled: enabled)
    }

    // MARK: - Appearance

    /// Rises in (fade + 12 pt slide up) or sinks out; Reduce Motion fades only.
    func setShown(_ shown: Bool) {
        guard shown != isShown else { return }
        isShown = shown
        isUserInteractionEnabled = shown
        layer.removeAllAnimations()
        let offset = Motion.reduceMotion ? 0 : Metrics.riseOffset
        if shown {
            isHidden = false
            transform = CGAffineTransform(translationX: 0, y: offset)
        }
        let apply = {
            self.alpha = shown ? 1 : 0
            self.transform = shown ? .identity : CGAffineTransform(translationX: 0, y: offset)
        }
        guard window != nil else {
            apply()
            isHidden = !shown
            return
        }
        UIView.animate(
            withDuration: Metrics.riseDuration, delay: 0, options: [.curveEaseOut, .beginFromCurrentState],
            animations: apply,
            completion: { _ in
                if !self.isShown { self.isHidden = true }
            }
        )
    }
}
