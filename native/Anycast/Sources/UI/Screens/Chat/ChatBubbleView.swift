import UIKit
import ChatLayout

/// Chat message view on the player's always-dark palette: the listener's
/// messages sit in a quiet filled bubble, while the assistant's replies render
/// Markdown directly on the sheet with inline tappable timestamps. A message
/// that failed to send is dimmed and carries an inline "Not sent · Tap to
/// resend" button under it.
final class ChatBubbleView: UIView {

    private enum Metrics {
        static let bubbleRadius = Radius.md
        static let bubbleHorizontalPadding: CGFloat = 16
        static let bubbleVerticalPadding: CGFloat = 10
        static let resendGap: CGFloat = 2
        static let resendHeight: CGFloat = 44
        static let failedAlpha: CGFloat = 0.6
        /// Cap on the bubble width as a fraction of the list width
        /// (ChatLayout example's Constants.maxWidth role).
        static let maxBubbleWidthFraction: CGFloat = 0.75
    }

    /// Fill of the listener's bubble (playerText at ~12%).
    static let humanFill = Theme.playerText.withAlphaComponent(0.12)

    /// Called when the failed-message button is tapped.
    var onResend: (() -> Void)?
    /// Called when Retry is tapped under an interrupted assistant reply.
    var onRetry: (() -> Void)?
    /// Called with the cited moment (milliseconds) when an inline timestamp is tapped.
    var onJump: ((Int) -> Void)?

    /// The filled rounded bubble (clear for assistant replies).
    let bubble = UIView()
    private let textView = ChatMessageTextView()
    private let streamStatusLabel = UILabel()
    private let resendButton = UIButton(type: .system)
    private let stack = UIStackView()
    private var bubbleWidthConstraint: NSLayoutConstraint?
    private var viewportWidth: CGFloat = 320
    /// The listener's bubble is capped; the assistant's flush text spans the
    /// full content width.
    private var isHuman = true
    private var isAssistantInterrupted = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        setUpSubviews()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private func setUpSubviews() {
        bubble.insetsLayoutMarginsFromSafeArea = false
        bubble.layer.cornerRadius = Metrics.bubbleRadius
        bubble.layer.cornerCurve = .continuous

        textView.isEditable = false
        textView.isScrollEnabled = false
        textView.isSelectable = true
        textView.backgroundColor = .clear
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.textContainer.lineBreakMode = .byWordWrapping
        textView.adjustsFontForContentSizeCategory = true
        textView.linkTextAttributes = [
            .foregroundColor: Theme.primary,
        ]
        textView.delegate = self
        textView.setContentHuggingPriority(.required, for: .horizontal)
        textView.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        textView.translatesAutoresizingMaskIntoConstraints = false
        bubble.addSubview(textView)

        var buttonConfig = UIButton.Configuration.plain()
        buttonConfig.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 12, bottom: 0, trailing: 12)
        buttonConfig.baseForegroundColor = Theme.playerSecondary
        buttonConfig.attributedTitle = AttributedString(
            "Not sent · Tap to resend",
            attributes: AttributeContainer([.font: TypographyV2.meta.font()])
        )
        resendButton.configuration = buttonConfig
        resendButton.titleLabel?.adjustsFontForContentSizeCategory = true
        resendButton.isHidden = true
        resendButton.addAction(
            UIAction { [weak self] _ in
                guard let self else { return }
                if self.isAssistantInterrupted {
                    self.onRetry?()
                } else {
                    self.onResend?()
                }
            },
            for: .touchUpInside
        )

        streamStatusLabel.font = TypographyV2.meta.font()
        streamStatusLabel.adjustsFontForContentSizeCategory = true
        streamStatusLabel.textColor = Theme.playerSecondary
        streamStatusLabel.numberOfLines = 0
        streamStatusLabel.isHidden = true

        stack.axis = .vertical
        stack.spacing = Metrics.resendGap
        stack.translatesAutoresizingMaskIntoConstraints = false

        stack.addArrangedSubview(bubble)
        stack.addArrangedSubview(streamStatusLabel)
        stack.addArrangedSubview(resendButton)
        addSubview(stack)

        bubbleWidthConstraint = bubble.widthAnchor.constraint(lessThanOrEqualToConstant: viewportWidth)
        bubbleWidthConstraint?.isActive = true
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            resendButton.heightAnchor.constraint(greaterThanOrEqualToConstant: Metrics.resendHeight),
            textView.leadingAnchor.constraint(equalTo: bubble.layoutMarginsGuide.leadingAnchor),
            textView.trailingAnchor.constraint(equalTo: bubble.layoutMarginsGuide.trailingAnchor),
            textView.topAnchor.constraint(equalTo: bubble.layoutMarginsGuide.topAnchor),
            textView.bottomAnchor.constraint(equalTo: bubble.layoutMarginsGuide.bottomAnchor),
        ])
    }

    private func updateWidthCap() {
        bubbleWidthConstraint?.constant = isHuman
            ? viewportWidth * Metrics.maxBubbleWidthFraction
            : viewportWidth
        let padding = isHuman ? Metrics.bubbleHorizontalPadding * 2 : 0
        textView.preferredMaxLayoutWidth = max((bubbleWidthConstraint?.constant ?? 0) - padding, 0)
    }

    func configure(with message: ChatMessage) {
        let isHuman = message.author == .human
        self.isHuman = isHuman
        let isInterrupted = message.streamState == .interrupted
        self.isAssistantInterrupted = isInterrupted
        updateWidthCap()
        let isFailed = message.deliveryState == .failed
        bubble.backgroundColor = isHuman ? Self.humanFill : .clear
        // The assistant's text sits flush with the sheet inset: no bubble,
        // no padding.
        bubble.layoutMargins = isHuman
            ? UIEdgeInsets(
                top: Metrics.bubbleVerticalPadding, left: Metrics.bubbleHorizontalPadding,
                bottom: Metrics.bubbleVerticalPadding, right: Metrics.bubbleHorizontalPadding
            )
            : .zero
        stack.alignment = isHuman ? .trailing : .leading
        bubble.alpha = isFailed ? Metrics.failedAlpha : 1
        resendButton.isHidden = !(isFailed || isInterrupted)
        updateResendButtonTitle(isInterrupted ? "Retry" : "Not sent · Tap to resend")

        // The model/DB store an empty assistant text until the first token;
        // "..." is purely the view-layer streaming placeholder.
        let displayText = message.streamState == .streaming && message.text.isEmpty
            ? "..."
            : message.text
        if isHuman {
            textView.attributedText = NSAttributedString(
                string: displayText,
                attributes: [
                    .font: TypographyV2.body.font(),
                    .foregroundColor: Theme.playerText,
                ]
            )
        } else {
            let rendered = ChatMarkdownRenderer.render(displayText)
            textView.attributedText = EpisodeChapters.linkingTimestamps(in: rendered)
        }
        textView.invalidateIntrinsicContentSize()

        switch message.streamState {
        case .truncated(let reason):
            streamStatusLabel.text = reason
            streamStatusLabel.isHidden = false
        case .interrupted:
            streamStatusLabel.text = ChatInterruption.note
            streamStatusLabel.isHidden = false
        case .complete, .streaming:
            streamStatusLabel.text = nil
            streamStatusLabel.isHidden = true
        }
        textView.accessibilityLabel = "\(ChatConversation.displayName(for: message.author)): \(displayText)"
    }

    private func updateResendButtonTitle(_ title: String) {
        var config = resendButton.configuration ?? UIButton.Configuration.plain()
        config.attributedTitle = AttributedString(
            title,
            attributes: AttributeContainer([.font: TypographyV2.meta.font()])
        )
        resendButton.configuration = config
    }
}

extension ChatBubbleView: UITextViewDelegate {

    /// Handles an inline timestamp link tap (also exercised directly by the
    /// restored-history timestamp click test).
    @discardableResult
    func handleLink(_ url: URL) -> Bool {
        guard let target = EpisodeChapters.seekTarget(of: url) else { return false }
        onJump?(target)
        return true
    }

    func textView(
        _ textView: UITextView,
        primaryActionFor textItem: UITextItem,
        defaultAction: UIAction
    ) -> UIAction? {
        if case .link(let url) = textItem.content,
           handleLink(url) {
            return UIAction { _ in }
        }
        return defaultAction
    }
}

extension ChatBubbleView: ContainerCollectionViewCellDelegate {

    func prepareForReuse() {
        onResend = nil
        onRetry = nil
        onJump = nil
    }

    func apply(_ layoutAttributes: ChatLayoutAttributes) {
        viewportWidth = layoutAttributes.layoutFrame.width
        updateWidthCap()
    }
}

// MARK: - Self-sizing text view

/// Non-scrolling `UITextView` that honours `preferredMaxLayoutWidth` when
/// computing its `intrinsicContentSize` so reconfigured chat cells never
/// collapse to a narrow strip.
private final class ChatMessageTextView: UITextView {

    var preferredMaxLayoutWidth: CGFloat = 0 {
        didSet {
            guard abs(oldValue - preferredMaxLayoutWidth) > 0.5 else { return }
            invalidateIntrinsicContentSize()
        }
    }

    override var intrinsicContentSize: CGSize {
        let cap = preferredMaxLayoutWidth > 0 ? preferredMaxLayoutWidth : bounds.width
        guard cap > 0 else { return super.intrinsicContentSize }
        let fitted = sizeThatFits(CGSize(width: cap, height: .greatestFiniteMagnitude))
        return CGSize(width: min(ceil(fitted.width), cap), height: ceil(fitted.height))
    }
}

// MARK: - Markdown renderer

/// Renders assistant Markdown replies (headings, bullet/numbered lists, bold,
/// italic, inline code, links) into an `NSAttributedString` styled for the
/// player's dark palette.
enum ChatMarkdownRenderer {

    private static let headingRegex = try! NSRegularExpression(pattern: #"^(#{1,6})\s+(.+)$"#)
    private static let bulletRegex = try! NSRegularExpression(pattern: #"^(\s*)[-*•]\s+(.+)$"#)
    private static let orderedRegex = try! NSRegularExpression(pattern: #"^(\s*)(\d+[.)])\s+(.+)$"#)

    static func render(_ markdown: String) -> NSAttributedString {
        let bodyFont = TypographyV2.body.font()
        let headingFont = TypographyV2.emphasis.font()
        let textColor = Theme.playerText
        let lines = markdown.components(separatedBy: "\n")
        let output = NSMutableAttributedString()

        var index = 0
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty {
                index += 1
                continue
            }

            if output.length > 0 {
                output.append(NSAttributedString(string: "\n", attributes: [
                    .font: bodyFont,
                    .foregroundColor: textColor,
                ]))
            }

            let nsLine = line as NSString
            let fullRange = NSRange(location: 0, length: nsLine.length)

            if let match = headingRegex.firstMatch(in: line, range: fullRange) {
                let content = nsLine.substring(with: match.range(at: 2))
                let styled = inlineAttributed(content, baseFont: headingFont, textColor: textColor)
                let paragraph = NSMutableParagraphStyle()
                paragraph.paragraphSpacingBefore = output.length > 0 ? 8 : 0
                paragraph.paragraphSpacing = 4
                paragraph.lineBreakMode = .byWordWrapping
                styled.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: styled.length))
                output.append(styled)
            } else if let match = bulletRegex.firstMatch(in: line, range: fullRange) {
                let content = nsLine.substring(with: match.range(at: 2))
                let styled = NSMutableAttributedString(string: "• ", attributes: [
                    .font: bodyFont,
                    .foregroundColor: Theme.playerSecondary,
                ])
                styled.append(inlineAttributed(content, baseFont: bodyFont, textColor: textColor))
                let paragraph = NSMutableParagraphStyle()
                paragraph.firstLineHeadIndent = 4
                paragraph.headIndent = 16
                paragraph.paragraphSpacing = 4
                paragraph.lineBreakMode = .byWordWrapping
                styled.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: styled.length))
                output.append(styled)
            } else if let match = orderedRegex.firstMatch(in: line, range: fullRange) {
                let marker = nsLine.substring(with: match.range(at: 2))
                let content = nsLine.substring(with: match.range(at: 3))
                let styled = NSMutableAttributedString(string: "\(marker) ", attributes: [
                    .font: bodyFont,
                    .foregroundColor: Theme.playerSecondary,
                ])
                styled.append(inlineAttributed(content, baseFont: bodyFont, textColor: textColor))
                let paragraph = NSMutableParagraphStyle()
                paragraph.firstLineHeadIndent = 4
                paragraph.headIndent = 20
                paragraph.paragraphSpacing = 4
                paragraph.lineBreakMode = .byWordWrapping
                styled.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: styled.length))
                output.append(styled)
            } else {
                let styled = inlineAttributed(line, baseFont: bodyFont, textColor: textColor)
                let paragraph = NSMutableParagraphStyle()
                paragraph.paragraphSpacing = 6
                paragraph.lineBreakMode = .byWordWrapping
                styled.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: styled.length))
                output.append(styled)
            }

            index += 1
        }

        if output.length == 0 {
            return NSAttributedString(string: markdown, attributes: [
                .font: bodyFont,
                .foregroundColor: textColor,
            ])
        }
        return output
    }

    private static func inlineAttributed(
        _ text: String,
        baseFont: UIFont,
        textColor: UIColor
    ) -> NSMutableAttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace
        )
        guard let parsed = try? AttributedString(markdown: text, options: options) else {
            return NSMutableAttributedString(string: text, attributes: [
                .font: baseFont,
                .foregroundColor: textColor,
            ])
        }
        let result = NSMutableAttributedString(attributedString: NSAttributedString(parsed))
        let fullRange = NSRange(location: 0, length: result.length)
        result.enumerateAttribute(.font, in: fullRange) { value, range, _ in
            let existing = (value as? UIFont)?.fontDescriptor.symbolicTraits ?? []
            var traits: UIFontDescriptor.SymbolicTraits = []
            if existing.contains(.traitBold) { traits.insert(.traitBold) }
            if existing.contains(.traitItalic) { traits.insert(.traitItalic) }
            if existing.contains(.traitMonoSpace) {
                let mono = UIFont.monospacedSystemFont(ofSize: baseFont.pointSize * 0.92, weight: .regular)
                result.addAttribute(.font, value: mono, range: range)
            } else if !traits.isEmpty, let descriptor = baseFont.fontDescriptor.withSymbolicTraits(traits) {
                result.addAttribute(.font, value: UIFont(descriptor: descriptor, size: baseFont.pointSize), range: range)
            } else {
                result.addAttribute(.font, value: baseFont, range: range)
            }
        }
        result.addAttribute(.foregroundColor, value: textColor, range: fullRange)
        return result
    }
}
