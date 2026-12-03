import UIKit

/// The bottom strip of a selected transcript line: a field-looking button
/// ("Ask about "…"") with a clear (×) inside it, then Play from here, Keep
/// moment, Copy and Share. It rises in (fade + slide up) when a selection
/// appears and sinks out when it clears; the strip itself never moves while
/// the selection hops between lines — only the placeholder crossfades.
/// Player colours only: the player is always dark.
final class TranscriptSelectionStrip: UIView {

    private enum Metrics {
        static let height: CGFloat = 52
        static let inset: CGFloat = 4
        static let fieldHeight: CGFloat = height - 2 * inset
        static let fieldPadding: CGFloat = 16
        /// Hit targets are the standard 44 pt.
        static let hit: CGFloat = 44
        /// Characters of the line quoted in the placeholder.
        static let previewLength = 24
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

    /// Opaque: the player surface under a light player-text wash, so
    /// transcript text never shows through.
    private let wash = UIView()
    private let field = UIView()
    private let placeholderLabel = UILabel()
    private let askButton = UIButton(type: .custom)
    private let clearButton = UIButton(type: .system)
    private let moreButton = AnycastIconButton(
        style: .plain, icon: AppIcons.more, accessibilityLabel: "More actions",
        diameter: Metrics.hit, glyphSize: 17
    )
    private var isKept = false
    private var keepEnabled = true

    override init(frame: CGRect) {
        super.init(frame: frame)
        alpha = 0
        isHidden = true
        isUserInteractionEnabled = false

        backgroundColor = Theme.playerBackground
        layer.cornerRadius = Metrics.height / 2
        layer.cornerCurve = .continuous
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.25
        layer.shadowRadius = 12
        layer.shadowOffset = CGSize(width: 0, height: 4)
        wash.backgroundColor = Theme.playerText.withAlphaComponent(0.1)
        wash.layer.cornerRadius = Metrics.height / 2
        wash.layer.cornerCurve = .continuous
        wash.isUserInteractionEnabled = false

        field.backgroundColor = Theme.playerText.withAlphaComponent(0.08)
        field.layer.cornerRadius = Metrics.fieldHeight / 2
        field.layer.cornerCurve = .continuous

        placeholderLabel.font = TypographyV2.meta.font()
        placeholderLabel.adjustsFontForContentSizeCategory = true
        placeholderLabel.textColor = Theme.playerSecondary
        placeholderLabel.lineBreakMode = .byTruncatingTail
        placeholderLabel.isUserInteractionEnabled = false

        askButton.accessibilityLabel = "Ask AI about this line"
        askButton.addAction(UIAction { [weak self] _ in self?.onAsk?() }, for: .touchUpInside)

        var clear = UIButton.Configuration.plain()
        clear.image = AppIcons.close.withConfiguration(UIImage.SymbolConfiguration(pointSize: 12, weight: .bold))
        clear.baseForegroundColor = Theme.playerSecondary
        clear.contentInsets = .zero
        clearButton.configuration = clear
        clearButton.accessibilityLabel = "Clear selection"
        clearButton.enableIconLargeContentViewer()
        clearButton.addAction(UIAction { [weak self] _ in self?.onClear?() }, for: .touchUpInside)

        moreButton.configuration?.baseForegroundColor = Theme.playerText
        moreButton.showsMenuAsPrimaryAction = true
        rebuildMenu()

        for view in [wash, field, placeholderLabel, askButton, clearButton, moreButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        addSubview(wash)
        addSubview(field)
        field.addSubview(placeholderLabel)
        field.addSubview(askButton)
        field.addSubview(clearButton)
        addSubview(moreButton)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: Metrics.height),
            wash.leadingAnchor.constraint(equalTo: leadingAnchor),
            wash.trailingAnchor.constraint(equalTo: trailingAnchor),
            wash.topAnchor.constraint(equalTo: topAnchor),
            wash.bottomAnchor.constraint(equalTo: bottomAnchor),

            field.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Metrics.inset),
            field.centerYAnchor.constraint(equalTo: centerYAnchor),
            field.heightAnchor.constraint(equalToConstant: Metrics.fieldHeight),
            moreButton.leadingAnchor.constraint(equalTo: field.trailingAnchor),
            moreButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Metrics.inset),
            moreButton.centerYAnchor.constraint(equalTo: centerYAnchor),

            placeholderLabel.leadingAnchor.constraint(equalTo: field.leadingAnchor, constant: Metrics.fieldPadding),
            placeholderLabel.centerYAnchor.constraint(equalTo: field.centerYAnchor),
            clearButton.leadingAnchor.constraint(equalTo: placeholderLabel.trailingAnchor),
            clearButton.trailingAnchor.constraint(equalTo: field.trailingAnchor),
            clearButton.centerYAnchor.constraint(equalTo: field.centerYAnchor),
            clearButton.widthAnchor.constraint(equalToConstant: Metrics.hit),
            clearButton.heightAnchor.constraint(equalToConstant: Metrics.hit),

            askButton.leadingAnchor.constraint(equalTo: field.leadingAnchor),
            askButton.topAnchor.constraint(equalTo: field.topAnchor),
            askButton.bottomAnchor.constraint(equalTo: field.bottomAnchor),
            askButton.trailingAnchor.constraint(equalTo: clearButton.leadingAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func rebuildMenu() {
        let keep = UIAction(
            title: isKept ? "Remove moment" : "Keep moment",
            image: isKept ? AppIcons.remove : AppIcons.keepMoment,
            attributes: isKept || keepEnabled ? [] : .disabled
        ) { [weak self] _ in self?.onKeep?() }
        moreButton.menu = UIMenu(children: [
            UIAction(title: "Play from here", image: AppIcons.play) { [weak self] _ in self?.onPlay?() },
            keep,
            UIAction(title: "Copy", image: AppIcons.copy) { [weak self] _ in self?.onCopy?() },
            UIAction(title: "Share quote", image: AppIcons.share) { [weak self] _ in self?.onShare?() },
        ])
    }

    // MARK: - Content

    /// Updates the placeholder to quote `text`; crossfades when the strip is
    /// already on screen.
    func setLine(_ text: String, animated: Bool) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let preview = String(trimmed.prefix(Metrics.previewLength))
        let ellipsis = preview.count < trimmed.count ? "…" : ""
        let value = "Ask about \"\(preview)\(ellipsis)\""
        askButton.accessibilityValue = trimmed
        guard placeholderLabel.text != value else { return }
        if animated, window != nil {
            UIView.transition(
                with: placeholderLabel, duration: Metrics.crossfade, options: .transitionCrossDissolve
            ) { self.placeholderLabel.text = value }
        } else {
            placeholderLabel.text = value
        }
    }

    /// The menu's Keep item reads "Remove moment" for a line that is kept.
    func setKept(_ kept: Bool, enabled: Bool) {
        isKept = kept
        keepEnabled = enabled
        rebuildMenu()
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
