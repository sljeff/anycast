import UIKit

/// Inline expansion with a measured trailing token. The host owns expansion
/// state and height animation; this view only renders and measures text.
final class ExpandableText: UIView {
    var maxLines: Int { didSet { invalidateMeasurement() } }
    var text: String { didSet { if text != oldValue { invalidateMeasurement() } } }
    var style: Typography.Style { didSet { invalidateMeasurement() } }
    var onToggle: ((Bool) -> Void)?
    private(set) var isExpanded = false
    private(set) var isTruncated = false

    private let label = UILabel()
    private var retainsExpandedText = false
    private var measurementKey: String?
    private var collapsed = NSAttributedString(string: "")
    private var expanded = NSAttributedString(string: "")
    private var measuredWidth: CGFloat = 0

    init(text: String, style: Typography.Style = .defaultText, maxLines: Int = 2) {
        self.text = text
        self.style = style
        self.maxLines = maxLines
        super.init(frame: .zero)
        label.numberOfLines = 0
        label.isAccessibilityElement = false
        addSubview(label)
        isAccessibilityElement = true
        layoutMargins = .zero
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(handleTap)))
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (view: ExpandableText, _) in
            view.invalidateMeasurement()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    var normalizedText: String {
        text.replacingOccurrences(of: "\\n[\\t ]*\\n+", with: "\n", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func setExpanded(_ expanded: Bool, retainingFullText: Bool = false) {
        isExpanded = expanded
        retainsExpandedText = retainingFullText
        refreshPresentation()
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    func finishTransition() {
        retainsExpandedText = false
        refreshPresentation()
        setNeedsLayout()
    }

    @objc func handleTap() {
        guard isTruncated else { return }
        if let onToggle { onToggle(!isExpanded) }
        else { setExpanded(!isExpanded) }
    }

    override func accessibilityActivate() -> Bool {
        guard isTruncated else { return false }
        handleTap()
        return true
    }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        measure(width: size.width)
        return CGSize(width: size.width, height: height(of: isExpanded ? expanded : collapsed, width: size.width))
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: sizeThatFits(CGSize(
            width: max(bounds.width, measuredWidth), height: .greatestFiniteMagnitude
        )).height)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        measure(width: bounds.width)
        let displayed = isExpanded || retainsExpandedText ? expanded : collapsed
        label.frame = CGRect(x: 0, y: 0, width: bounds.width, height: height(of: displayed, width: bounds.width))
    }

    private func invalidateMeasurement() {
        measurementKey = nil
        measure(width: bounds.width)
        invalidateIntrinsicContentSize()
        setNeedsLayout()
    }

    private func height(of text: NSAttributedString, width: CGFloat) -> CGFloat {
        guard width > 0, text.length > 0 else { return 0 }
        return ceil(text.boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil
        ).height)
    }

    /// Count actual line fragments so emoji and fallback CJK fonts can have
    /// taller metrics without being mistaken for additional lines.
    private func lineCount(of text: NSAttributedString, width: CGFloat) -> Int {
        let storage = NSTextStorage(attributedString: text)
        let manager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        storage.addLayoutManager(manager)
        manager.addTextContainer(container)
        let glyphs = manager.glyphRange(for: container)
        var count = 0
        manager.enumerateLineFragments(forGlyphRange: glyphs) { _, _, _, _, _ in count += 1 }
        if manager.extraLineFragmentTextContainer != nil { count += 1 }
        return count
    }

    private func measure(width: CGFloat) {
        guard width > 0 else { return }
        let plain = normalizedText
        let key = "\(width)|\(traitCollection.preferredContentSizeCategory.rawValue)|\(maxLines)|\(plain)"
        guard key != measurementKey else { return }
        measurementKey = key
        measuredWidth = width
        let attributes = style.attributes(traits: traitCollection)
        let full = NSAttributedString(string: plain, attributes: attributes)
        isTruncated = lineCount(of: full, width: width) > maxLines
        func withToken(_ body: String, _ token: String) -> NSAttributedString {
            let result = NSMutableAttributedString(string: body, attributes: attributes)
            var tokenAttributes = attributes
            tokenAttributes[.foregroundColor] = Theme.primary
            result.append(NSAttributedString(string: token, attributes: tokenAttributes))
            return result
        }
        if isTruncated {
            let token = String(localized: "… more")
            // Search Character boundaries, preserving emoji and composed scripts.
            let characters = Array(plain)
            var low = 0
            var high = characters.count
            while low < high {
                let middle = (low + high + 1) / 2
                let candidate = withToken(String(characters.prefix(middle)), token)
                if lineCount(of: candidate, width: width) <= maxLines { low = middle }
                else { high = middle - 1 }
            }
            collapsed = withToken(String(characters.prefix(low)), token)
            expanded = withToken(plain, String(localized: " less"))
        } else {
            collapsed = full
            expanded = full
        }
        refreshPresentation()
    }

    private func refreshPresentation() {
        label.attributedText = isExpanded || retainsExpandedText ? expanded : collapsed
        accessibilityLabel = normalizedText
        accessibilityTraits = isTruncated ? [.button] : [.staticText]
        accessibilityValue = isTruncated
            ? (isExpanded ? String(localized: "Expanded") : String(localized: "Collapsed")) : nil
        isUserInteractionEnabled = isTruncated
    }
}
