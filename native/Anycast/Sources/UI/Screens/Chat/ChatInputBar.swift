import UIKit

/// Hand-written plain-text input bar (07 §2.6: InputBarAccessoryView is
/// deliberately NOT used) on the player's always-dark palette: ONE glass pill
/// (the same surface as the search field) holding the text view and, at its
/// trailing end, a round send button that only appears once there is
/// something to send. 48 pt for a single line, multi-line up to 3 lines
/// then it scrolls; the button hides while a request is in flight.
final class ChatInputBar: UIView {

    private enum Metrics {
        static let secondary = Theme.playerSecondary
        static let pillRadius: CGFloat = 24
        /// Single-line height, shared with the search field.
        static let pillHeight: CGFloat = 48
        /// Disc matches the standard icon button. Inset keeps a 48 pt pill:
        /// (48 - 44) / 2. Trailing text padding stays 48.
        static let sendSide: CGFloat = 44
        /// Send button inset from the pill's trailing and bottom edges.
        static let sendInset: CGFloat = 2
        static let barPadding: CGFloat = 8
        /// Sheet content inset: the pill sits 28 pt from the sides; the
        /// owner positions the bar's bottom edge.
        static let sideInset: CGFloat = 28
        static let minVerticalPadding: CGFloat = 8
        static let fieldHorizontalPadding: CGFloat = 20
        /// Text always stops short of the send button's slot, so the text
        /// does not reflow when the button appears.
        static let textTrailingPadding: CGFloat = sendSide + 2 * sendInset
        static let hiddenSendScale: CGFloat = 0.6
        static let chipHeight: CGFloat = 32
        static let chipGap: CGFloat = 8
        /// Characters of the quoted line shown on the chip.
        static let chipPreviewLength = 20
    }

    var onSend: ((String) -> Void)?
    var onStop: (() -> Void)?

    private let glass = GlassContainerView(cornerRadius: Metrics.pillRadius)
    private let textView = UITextView()
    private let placeholderLabel = UILabel()
    private let sendButton = UIButton(type: .custom)
    private var fieldHeightLimit: NSLayoutConstraint?
    /// Pins the field at the cap while it scrolls (a scrolling text view has
    /// no intrinsic height to grow with).
    private var fieldScrollHeight: NSLayoutConstraint?
    private var placeholderTop: NSLayoutConstraint?
    /// The quoted transcript line above the pill (nil = no chip).
    private(set) var quote: String?
    private let chip = UIView()
    private let chipLabel = UILabel()
    private let chipClose = UIButton(type: .system)
    private var glassTopPlain: NSLayoutConstraint?
    private var glassTopBelowChip: NSLayoutConstraint?
    private var basePlaceholder: String? = "Ask about this episode"
    /// Top/bottom text inset: makes one body line exactly `pillHeight`.
    private var verticalPadding = Metrics.minVerticalPadding

    override init(frame: CGRect) {
        super.init(frame: frame)
        setUpSubviews()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func setUpSubviews() {
        backgroundColor = .clear
        insetsLayoutMarginsFromSafeArea = false
        directionalLayoutMargins = NSDirectionalEdgeInsets(
            top: Metrics.barPadding, leading: Metrics.sideInset, bottom: 0, trailing: Metrics.sideInset
        )

        textView.font = TypographyV2.body.font()
        textView.adjustsFontForContentSizeCategory = true
        textView.textColor = Theme.playerText
        textView.backgroundColor = .clear
        textView.textContainer.lineFragmentPadding = 0
        textView.keyboardAppearance = .dark
        textView.isScrollEnabled = false
        textView.delegate = self
        textView.isAccessibilityElement = true
        textView.accessibilityLabel = "Message"
        textView.accessibilityHint = "Message the AI about this episode"

        placeholderLabel.text = basePlaceholder
        placeholderLabel.font = textView.font
        placeholderLabel.textColor = Metrics.secondary
        placeholderLabel.isUserInteractionEnabled = false

        sendButton.setImage(UIImage(systemName: "arrow.up"), for: .normal)
        applySendGlyph()
        sendButton.tintColor = Theme.playerBackground
        sendButton.backgroundColor = Theme.playerText
        sendButton.layer.cornerRadius = Metrics.sendSide / 2
        sendButton.isEnabled = false
        sendButton.isAccessibilityElement = true
        sendButton.accessibilityLabel = "Send message"
        sendButton.enableIconLargeContentViewer()
        sendButton.addAction(
            UIAction { [weak self] _ in self?.submit() },
            for: .touchUpInside
        )
        applySendVisibility(false)

        setUpChip()
        glass.translatesAutoresizingMaskIntoConstraints = false
        textView.translatesAutoresizingMaskIntoConstraints = false
        placeholderLabel.translatesAutoresizingMaskIntoConstraints = false
        sendButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)
        glass.addSubview(textView)
        glass.addSubview(placeholderLabel)
        glass.addSubview(sendButton)
        let placeholderTop = placeholderLabel.topAnchor.constraint(equalTo: glass.topAnchor)
        let plainTop = glass.topAnchor.constraint(equalTo: layoutMarginsGuide.topAnchor)
        glassTopPlain = plainTop
        glassTopBelowChip = glass.topAnchor.constraint(equalTo: chip.bottomAnchor, constant: Metrics.chipGap)
        plainTop.isActive = true
        self.placeholderTop = placeholderTop
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: layoutMarginsGuide.leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: layoutMarginsGuide.trailingAnchor),
            glass.bottomAnchor.constraint(equalTo: layoutMarginsGuide.bottomAnchor),
            glass.heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.pillHeight),

            textView.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
            textView.topAnchor.constraint(equalTo: glass.topAnchor),
            textView.bottomAnchor.constraint(equalTo: glass.bottomAnchor),

            placeholderLabel.leadingAnchor.constraint(
                equalTo: glass.leadingAnchor, constant: Metrics.fieldHorizontalPadding
            ),
            placeholderTop,

            sendButton.trailingAnchor.constraint(equalTo: glass.trailingAnchor, constant: -Metrics.sendInset),
            sendButton.bottomAnchor.constraint(equalTo: glass.bottomAnchor, constant: -Metrics.sendInset),
            sendButton.widthAnchor.constraint(equalToConstant: Metrics.sendSide),
            sendButton.heightAnchor.constraint(equalToConstant: Metrics.sendSide),
        ])
        // Cap growth at 3 text lines; beyond that the field scrolls. The
        // cap is recomputed on Dynamic Type changes — a limit sized once
        // at the launch category drifts as the body font scales.
        fieldHeightLimit = textView.heightAnchor.constraint(lessThanOrEqualToConstant: 0)
        fieldHeightLimit?.isActive = true
        fieldScrollHeight = textView.heightAnchor.constraint(equalToConstant: 0)
        refreshFieldHeightCap()
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) {
            (view: ChatInputBar, _: UITraitCollection) in
            view.refreshFieldHeightCap()
        }
        refreshSendState()
    }

    /// The compact quote chip: a quote glyph, the first words of the line
    /// and a close button. Hidden until `setQuote` gives it text.
    private func setUpChip() {
        chip.backgroundColor = Theme.playerText.withAlphaComponent(0.08)
        chip.layer.cornerRadius = Metrics.chipHeight / 2
        chip.layer.cornerCurve = .continuous
        chip.isHidden = true
        chip.alpha = 0

        let glyph = UIImageView(image: UIImage(systemName: "quote.opening"))
        glyph.tintColor = Metrics.secondary
        glyph.contentMode = .scaleAspectFit
        glyph.preferredSymbolConfiguration = UIImage.SymbolConfiguration(pointSize: 12, weight: .semibold)
        glyph.setContentHuggingPriority(.required, for: .horizontal)

        chipLabel.font = TypographyV2.meta.font()
        chipLabel.adjustsFontForContentSizeCategory = true
        chipLabel.textColor = Theme.playerText
        chipLabel.lineBreakMode = .byTruncatingTail
        chipLabel.isAccessibilityElement = true

        var close = UIButton.Configuration.plain()
        close.image = AppIcons.close.withConfiguration(UIImage.SymbolConfiguration(pointSize: 10, weight: .bold))
        close.baseForegroundColor = Metrics.secondary
        close.contentInsets = .zero
        chipClose.configuration = close
        chipClose.accessibilityLabel = "Remove quote"
        chipClose.enableIconLargeContentViewer()
        chipClose.addAction(UIAction { [weak self] _ in self?.setQuote(nil) }, for: .touchUpInside)

        for view in [chip, glyph, chipLabel, chipClose] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        addSubview(chip)
        chip.addSubview(glyph)
        chip.addSubview(chipLabel)
        chip.addSubview(chipClose)
        NSLayoutConstraint.activate([
            chip.leadingAnchor.constraint(equalTo: layoutMarginsGuide.leadingAnchor),
            chip.trailingAnchor.constraint(lessThanOrEqualTo: layoutMarginsGuide.trailingAnchor),
            chip.topAnchor.constraint(equalTo: layoutMarginsGuide.topAnchor),
            chip.heightAnchor.constraint(equalToConstant: Metrics.chipHeight),
            glyph.leadingAnchor.constraint(equalTo: chip.leadingAnchor, constant: Spacing.gap),
            glyph.centerYAnchor.constraint(equalTo: chip.centerYAnchor),
            chipLabel.leadingAnchor.constraint(equalTo: glyph.trailingAnchor, constant: Spacing.sm),
            chipLabel.centerYAnchor.constraint(equalTo: chip.centerYAnchor),
            chipClose.leadingAnchor.constraint(equalTo: chipLabel.trailingAnchor, constant: Spacing.xs),
            chipClose.trailingAnchor.constraint(equalTo: chip.trailingAnchor, constant: -Spacing.xs),
            chipClose.centerYAnchor.constraint(equalTo: chip.centerYAnchor),
            chipClose.widthAnchor.constraint(equalToConstant: Metrics.chipHeight - Spacing.sm),
            chipClose.heightAnchor.constraint(equalToConstant: Metrics.chipHeight - Spacing.sm),
        ])
    }

    /// Attaches (or, with nil, removes) the quoted transcript line. The
    /// field's prompt becomes "Ask about this part".
    func setQuote(_ newQuote: String?) {
        let trimmed = newQuote?.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = (trimmed?.isEmpty ?? true) ? nil : trimmed
        guard value != quote else { return }
        quote = value
        if let value {
            let preview = String(value.prefix(Metrics.chipPreviewLength))
            chipLabel.text = preview + (preview.count < value.count ? "…" : "")
            chipLabel.accessibilityLabel = "Quoting: \(value)"
        }
        let visible = value != nil
        let apply = {
            self.chip.alpha = visible ? 1 : 0
            if visible {
                self.chip.isHidden = false
                self.glassTopPlain?.isActive = false
                self.glassTopBelowChip?.isActive = true
            } else {
                self.glassTopBelowChip?.isActive = false
                self.glassTopPlain?.isActive = true
            }
        }
        refreshPlaceholder()
        refreshSendState()
        guard window != nil else {
            apply()
            chip.isHidden = !visible
            return
        }
        UIView.animate(withDuration: Motion.quick, animations: {
            apply()
            self.window?.layoutIfNeeded()
        }, completion: { _ in
            if self.quote == nil { self.chip.isHidden = true }
        })
    }

    private func refreshPlaceholder() {
        placeholderLabel.text = quote != nil ? "Ask about this part" : basePlaceholder
    }

    /// Recomputes the text insets and the 3-line height cap from the
    /// CURRENT body font.
    private func refreshFieldHeightCap() {
        let font = textView.font ?? TypographyV2.body.font()
        verticalPadding = max(Metrics.minVerticalPadding, ((Metrics.pillHeight - font.lineHeight) / 2).rounded(.down))
        textView.textContainerInset = UIEdgeInsets(
            top: verticalPadding,
            left: Metrics.fieldHorizontalPadding,
            bottom: verticalPadding,
            right: Metrics.textTrailingPadding
        )
        placeholderTop?.constant = verticalPadding
        fieldHeightLimit?.constant = 3 * font.lineHeight + 2 * verticalPadding
        fieldScrollHeight?.constant = fieldHeightLimit?.constant ?? 0
        applySendGlyph()
    }

    /// 15 pt medium at the default size, growing with body metrics inside the 44 pt disc.
    private func applySendGlyph() {
        let point = IconMetrics.scaledUp(15, style: TypographyV2.body, compatibleWith: traitCollection)
        sendButton.setPreferredSymbolConfiguration(
            UIImage.SymbolConfiguration(pointSize: point, weight: .medium),
            forImageIn: .normal
        )
    }

    private var isSending = false
    private var isInteractionEnabled = true

    /// Current composer text.
    var text: String { textView.text }

    /// The empty-field prompt ("Ask about this episode" / "Ask a follow-up").
    var placeholder: String? {
        get { placeholderLabel.text }
        set {
            basePlaceholder = newValue
            refreshPlaceholder()
        }
    }

    /// Pre-fills the composer without sending.
    func setText(_ text: String) {
        textView.text = text
        textViewDidChange(textView)
    }

    func focus() {
        textView.becomeFirstResponder()
    }

    /// isLoading gating (states/chat.dart onMessageSend): no sending while
    /// a request is in flight.
    func setSending(_ sending: Bool) {
        isSending = sending
        refreshSendState()
    }

    /// Hydration gate: no composing/sending until the episode thread has
    /// finished loading (or when loading failed).
    func setInteractionEnabled(_ enabled: Bool) {
        isInteractionEnabled = enabled
        textView.isUserInteractionEnabled = enabled
        sendButton.isUserInteractionEnabled = enabled
        refreshSendState()
    }

    /// Dart Composer InputClearMode.always: the field clears whenever a
    /// send is submitted.
    func clearText() {
        textView.text = String()
        setScrolling(false)
        refreshSendState()
    }

    private var hasText: Bool {
        textView.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
    }

    private func submit() {
        guard isInteractionEnabled else { return }
        if isSending {
            onStop?()
            return
        }
        guard hasText || quote != nil else { return }
        onSend?(textView.text)
    }

    private func setScrolling(_ scrolling: Bool) {
        textView.isScrollEnabled = scrolling
        fieldScrollHeight?.isActive = scrolling
    }

    private func refreshSendState() {
        let showStop = isSending
        let isVisible = isInteractionEnabled && (showStop || hasText || quote != nil)
        let glyphName = showStop ? "stop.fill" : "arrow.up"
        sendButton.setImage(UIImage(systemName: glyphName), for: .normal)
        sendButton.accessibilityLabel = showStop ? "Stop generating" : "Send message"
        let changed = sendButton.isEnabled != isVisible
        sendButton.isEnabled = isVisible
        placeholderLabel.isHidden = !textView.text.isEmpty
        guard changed else { return }
        guard window != nil else {
            applySendVisibility(isVisible)
            return
        }
        UIView.animate(withDuration: Motion.quick) {
            self.applySendVisibility(isVisible)
        }
    }

    /// Fade/scale only: the button's slot is always reserved, so showing it
    /// never moves layout.
    private func applySendVisibility(_ visible: Bool) {
        sendButton.alpha = visible ? 1 : 0
        let scale = visible ? 1 : Metrics.hiddenSendScale
        sendButton.transform = CGAffineTransform(scaleX: scale, y: scale)
    }
}

extension ChatInputBar: UITextViewDelegate {

    func textViewDidChange(_ textView: UITextView) {
        let limit = fieldHeightLimit?.constant ?? .greatestFiniteMagnitude
        // sizeThatFits, not contentSize: the latter is stale right after a
        // programmatic text change (draft pre-fill) until the next layout.
        let width = textView.bounds.width
        let needed = width > 0
            ? textView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude)).height
            : textView.contentSize.height
        setScrolling(needed > limit)
        refreshSendState()
    }
}
