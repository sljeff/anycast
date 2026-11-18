import UIKit
import AnycastKit

/// Shared measurement for the invisible header slots and the persistent bar
/// nodes. Width and content size determine line breaks without a live cell.
struct ChannelHeaderLayout: Equatable {
    var cover: CGRect
    var titleBlock: CGRect
    var titleHeight: CGFloat
    var authorHeight: CGFloat
    var rowBottom: CGFloat { max(cover.maxY, titleBlock.maxY) }

    static func author(title: String, author: String?) -> String? {
        guard let author = author?.trimmingCharacters(in: .whitespacesAndNewlines),
              !author.isEmpty,
              author.caseInsensitiveCompare(title.trimmingCharacters(in: .whitespacesAndNewlines)) != .orderedSame
        else { return nil }
        return author
    }

    static func titleAttributes(traits: UITraitCollection) -> [NSAttributedString.Key: Any] {
        TypographyV2.headlineMedium.attributes(traits: traits)
    }

    static func measure(width: CGFloat, title: String, author: String?, category: UIContentSizeCategory) -> Self {
        let traits = UITraitCollection(preferredContentSizeCategory: category)
        let titleWidth = max(1, width - 2 * Spacing.pageH - ChannelBarGeometry.coverSize - 12)
        let style = TypographyV2.headlineMedium
        let font = style.font(traits: traits)
        let line = style.resolvedLineHeight(for: font, traits: traits)
        let measured = NSAttributedString(string: title, attributes: style.attributes(traits: traits))
            .boundingRect(with: CGSize(width: titleWidth, height: .greatestFiniteMagnitude),
                          options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil).height
        let titleHeight = ceil(min(max(line, measured), 2 * line))
        let authorHeight = Self.author(title: title, author: author) == nil ? 0
            : ceil(TypographyV2.meta.font(traits: traits).lineHeight)
        let height = titleHeight + (authorHeight > 0 ? 4 + authorHeight : 0)
        let cover = CGRect(x: Spacing.pageH, y: 24, width: ChannelBarGeometry.coverSize, height: ChannelBarGeometry.coverSize)
        return Self(
            cover: cover,
            titleBlock: CGRect(x: cover.maxX + 12, y: cover.minY + max(0, (cover.height - height) / 2),
                               width: titleWidth, height: height),
            titleHeight: titleHeight, authorHeight: authorHeight
        )
    }
}

final class ChannelHeaderCell: UICollectionViewCell {
    static let reuseIdentifier = "ChannelHeaderCell"
    let descriptionText = ExpandableText(text: "", style: Typography.Style(
        postScriptName: "SFPro-Regular", size: 15, kern: 0,
        color: Theme.onSurface, scalingTextStyle: .subheadline
    ))
    let actionRow = UIStackView()
    let latestButton = AnycastButton.make(.primary, title: "Play latest", image: AppIcons.play)
    let subscribeButton = AnycastButton.make(.secondary, title: "Follow", image: AppIcons.subscribe)
    let shareButton = AnycastIconButton(
        style: .glass, icon: AppIcons.share, accessibilityLabel: "Share",
        diameter: AnycastIconButton.largeDiameter, glyphSize: 20
    )
    var onPlay: (() -> Void)?
    var onFollow: ((UIView) -> Void)?
    var onShare: ((UIView) -> Void)?
    var onCopyRSS: (() -> Void)?

    private let coverPlaceholder = UIView()
    private let titlePlaceholder = UILabel()
    private let authorPlaceholder = UILabel()
    private var channel = SubscriptionRow()
    private var subscribeWidth: NSLayoutConstraint!
    private var stackedButtonWidths: [NSLayoutConstraint] = []
    private var lastLoading: Bool?
    private static var followWidths: [UIContentSizeCategory: CGFloat] = [:]
    private var descriptionHTML: String?
    var headerAccessibilityElements: (() -> [Any])?

    override var accessibilityElements: [Any]? {
        get {
            (headerAccessibilityElements?() ?? [])
                + (descriptionText.isHidden ? [] : [descriptionText])
                + [latestButton, subscribeButton, shareButton]
        }
        set { super.accessibilityElements = newValue }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityIdentifier = "channel-header"
        contentView.backgroundColor = Theme.background
        clipsToBounds = false
        contentView.clipsToBounds = false
        for placeholder in [coverPlaceholder, titlePlaceholder, authorPlaceholder] {
            placeholder.isAccessibilityElement = false
            placeholder.accessibilityElementsHidden = true
            placeholder.alpha = 0
            contentView.addSubview(placeholder)
        }
        titlePlaceholder.numberOfLines = 2
        titlePlaceholder.lineBreakMode = .byTruncatingTail
        authorPlaceholder.numberOfLines = 1
        descriptionText.accessibilityIdentifier = "channel-description"
        contentView.addSubview(descriptionText)
        contentView.addSubview(actionRow)
        actionRow.alignment = .fill
        actionRow.spacing = Spacing.md
        for button in [latestButton, subscribeButton, shareButton] as [UIView] {
            actionRow.addArrangedSubview(button)
        }
        latestButton.accessibilityIdentifier = "channel-play"
        latestButton.accessibilityLabel = "Play latest episode"
        subscribeButton.accessibilityIdentifier = "channel-follow"
        shareButton.accessibilityIdentifier = "channel-share"
        latestButton.addAction(UIAction { [weak self] _ in self?.onPlay?() }, for: .touchUpInside)
        subscribeButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.onFollow?(self.subscribeButton)
        }, for: .touchUpInside)
        shareButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.onShare?(self.shareButton)
        }, for: .touchUpInside)
        shareButton.menu = UIMenu(children: [
            UIAction(title: "Copy RSS URL", image: AppIcons.copy) { [weak self] _ in self?.onCopyRSS?() },
        ])
        shareButton.showsMenuAsPrimaryAction = false
        shareButton.accessibilityCustomActions = [
            UIAccessibilityCustomAction(name: "Copy RSS URL") { [weak self] _ in
                self?.onCopyRSS?()
                return true
            },
        ]
        subscribeButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        subscribeButton.setContentHuggingPriority(.required, for: .horizontal)
        subscribeWidth = subscribeButton.widthAnchor.constraint(equalToConstant: 0)
        stackedButtonWidths = [latestButton, subscribeButton].map {
            $0.widthAnchor.constraint(equalTo: actionRow.widthAnchor)
        }
        subscribeButton.heightAnchor.constraint(greaterThanOrEqualToConstant: AnycastIconButton.largeDiameter).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(channel: SubscriptionRow, plainDescription: String? = nil, expanded: Bool, subscription: ChannelSubscriptionDisplay, loading: Bool, resumes: Bool = false) {
        self.channel = channel
        let title = channel.title ?? ""
        titlePlaceholder.attributedText = NSAttributedString(
            string: title, attributes: ChannelHeaderLayout.titleAttributes(traits: traitCollection)
        )
        authorPlaceholder.text = ChannelHeaderLayout.author(title: title, author: channel.author)
        authorPlaceholder.font = TypographyV2.meta.font(traits: traitCollection)
        let html = channel.description ?? ""
        if descriptionHTML != html {
            descriptionHTML = html
            descriptionText.text = plainDescription ?? DisplayText.plainText(fromHTML: html)
        }
        descriptionText.isHidden = descriptionText.normalizedText.isEmpty
        // A collapse mask retains the full text until its host completes it.
        if descriptionText.isExpanded != expanded { descriptionText.setExpanded(expanded) }
        configureActions(subscription: subscription, loading: loading, resumes: resumes)
        setNeedsLayout()
    }

    private func followConfiguration(_ display: ChannelSubscriptionDisplay) -> UIButton.Configuration {
        var configuration = AnycastButton.configuration(.secondary, title: display.followTitle, image: display.toggleIcon)
        configuration.imagePadding = Spacing.xs
        configuration.contentInsets.leading = Spacing.chip
        configuration.contentInsets.trailing = Spacing.chip
        return configuration
    }

    private func configureActions(subscription: ChannelSubscriptionDisplay, loading: Bool, resumes: Bool) {
        let stacks = traitCollection.preferredContentSizeCategory.isAccessibilityCategory
        subscribeWidth.isActive = false
        NSLayoutConstraint.deactivate(stackedButtonWidths)
        actionRow.axis = stacks ? .vertical : .horizontal
        actionRow.alignment = stacks ? .leading : .fill
        if stacks { NSLayoutConstraint.activate(stackedButtonWidths) }
        subscribeWidth.isActive = !stacks
        let category = traitCollection.preferredContentSizeCategory
        if Self.followWidths[category] == nil {
            let probe = UIButton(configuration: followConfiguration(.subscribe))
            probe.traitOverrides.preferredContentSizeCategory = category
            Self.followWidths[category] = ceil([ChannelSubscriptionDisplay.subscribe, .unsubscribe].map {
                probe.configuration = followConfiguration($0)
                return probe.systemLayoutSizeFitting(UIView.layoutFittingCompressedSize).width
            }.max() ?? 0)
        }
        subscribeWidth.constant = Self.followWidths[category] ?? 0
        subscribeButton.configuration = followConfiguration(subscription)
        subscribeButton.titleLabel?.numberOfLines = 1
        subscribeButton.accessibilityLabel = subscription.toggleAccessibilityLabel
        if subscription == .unsubscribe { subscribeButton.accessibilityTraits.insert(.selected) }
        else { subscribeButton.accessibilityTraits.remove(.selected) }
        subscribeButton.isEnabled = subscription != .loading
        subscribeButton.alpha = subscription == .loading ? 0.5 : 1
        var configuration = AnycastButton.configuration(.primary, title: resumes ? "Resume" : "Play latest", image: AppIcons.play)
        configuration.imagePadding = Spacing.xs
        configuration.contentInsets.leading = Spacing.pageH
        configuration.contentInsets.trailing = Spacing.pageH
        configuration.showsActivityIndicator = loading
        if lastLoading != nil, lastLoading != loading, window != nil, !Motion.reduceMotion {
            UIView.transition(with: latestButton, duration: Motion.quick, options: .transitionCrossDissolve) {
                self.latestButton.configuration = configuration
            }
        } else { latestButton.configuration = configuration }
        lastLoading = loading
        latestButton.accessibilityLabel = resumes ? "Resume latest episode" : "Play latest episode"
    }

    private func layoutContent(width: CGFloat, apply: Bool) -> CGFloat {
        let slots = ChannelHeaderLayout.measure(width: width, title: channel.title ?? "", author: channel.author,
                                               category: traitCollection.preferredContentSizeCategory)
        let textWidth = max(1, width - 2 * Spacing.pageH)
        var y = slots.rowBottom
        if !descriptionText.isHidden {
            y += 16
            let height = descriptionText.sizeThatFits(CGSize(width: textWidth, height: .greatestFiniteMagnitude)).height
            if apply { descriptionText.frame = CGRect(x: Spacing.pageH, y: y, width: textWidth, height: height) }
            y += height
        }
        y += 16
        let actionHeight = max(AnycastIconButton.largeDiameter, actionRow.systemLayoutSizeFitting(
            CGSize(width: textWidth, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
        ).height)
        if apply {
            coverPlaceholder.frame = slots.cover
            titlePlaceholder.frame = CGRect(origin: slots.titleBlock.origin,
                                            size: CGSize(width: slots.titleBlock.width, height: slots.titleHeight))
            authorPlaceholder.frame = CGRect(x: slots.titleBlock.minX, y: titlePlaceholder.frame.maxY + 4,
                                             width: slots.titleBlock.width, height: slots.authorHeight)
            actionRow.frame = CGRect(x: Spacing.pageH, y: y, width: textWidth, height: actionHeight)
        }
        return y + actionHeight + 8
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        _ = layoutContent(width: bounds.width, apply: true)
    }

    override func preferredLayoutAttributesFitting(_ layoutAttributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        let attributes = layoutAttributes.copy() as! UICollectionViewLayoutAttributes
        attributes.size.height = ceil(layoutContent(width: attributes.size.width, apply: false))
        return attributes
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        descriptionText.layer.mask?.removeAllAnimations()
        descriptionText.layer.mask = nil
        descriptionText.finishTransition()
        descriptionText.setExpanded(false)
        descriptionText.onToggle = nil
        actionRow.layer.removeAllAnimations()
        headerAccessibilityElements = nil
        onPlay = nil
        onFollow = nil
        onShare = nil
        onCopyRSS = nil
        lastLoading = nil
    }
}
