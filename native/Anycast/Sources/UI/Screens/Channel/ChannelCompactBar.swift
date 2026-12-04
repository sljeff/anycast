import UIKit
import Kingfisher
import AnycastKit

/// Persistent artwork and text nodes follow the header's invisible slots,
/// then dock. They never change parents or wrap at the compact width.
final class ChannelCompactBar: UIView {
    var onTap: (() -> Void)?
    private let backdrop = UIView()
    private let hairline = UIView()
    private let edgeFade = ScrollEdgeFade(edge: .top)
    private let coverView = UIImageView()
    private let titleBlock = UIView()
    private let titleLabel = UILabel()
    private let authorLabel = UILabel()
    private var renderedCoverURL: URL?
    private var didRenderCover = false
    private(set) var progress: CGFloat = 0

    var headerIsVisible = false

    var headerAccessibilityElements: [Any] {
        [titleLabel] + (authorLabel.isHidden || authorLabel.accessibilityElementsHidden ? [] : [authorLabel])
    }

    override var accessibilityElements: [Any]? {
        get { headerIsVisible ? [] : headerAccessibilityElements }
        set { super.accessibilityElements = newValue }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        accessibilityIdentifier = "channel-bar"
        clipsToBounds = false
        backdrop.backgroundColor = Theme.background
        hairline.backgroundColor = Theme.onSurface.withAlphaComponent(0.12)
        addSubview(backdrop)
        addSubview(hairline)
        addSubview(edgeFade)
        NSLayoutConstraint.activate([
            edgeFade.leadingAnchor.constraint(equalTo: leadingAnchor),
            edgeFade.trailingAnchor.constraint(equalTo: trailingAnchor),
            edgeFade.topAnchor.constraint(equalTo: bottomAnchor),
            edgeFade.heightAnchor.constraint(equalToConstant: 12),
        ])
        coverView.contentMode = .scaleAspectFill
        coverView.clipsToBounds = true
        coverView.layer.cornerRadius = Radius.md
        coverView.layer.cornerCurve = .continuous
        coverView.backgroundColor = Theme.surfaceContainerHigh
        coverView.applyArtworkHairline()
        coverView.isAccessibilityElement = false
        titleLabel.numberOfLines = 2
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.accessibilityTraits.insert(.header)
        authorLabel.numberOfLines = 1
        authorLabel.textColor = TypographyV2.meta.color
        titleBlock.addSubview(titleLabel)
        titleBlock.addSubview(authorLabel)
        addSubview(coverView)
        addSubview(titleBlock)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped)))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(channel: SubscriptionRow) {
        let imageURL = channel.imageUrl.flatMap(URL.init(string:))
        if !didRenderCover || imageURL != renderedCoverURL {
            didRenderCover = true
            renderedCoverURL = imageURL
            coverView.kf.cancelDownloadTask()
            coverView.setArtwork(imageURL, title: channel.title, side: ChannelBarGeometry.coverSize)
        }
        titleLabel.attributedText = NSAttributedString(
            string: channel.title ?? "", attributes: ChannelHeaderLayout.titleAttributes(traits: traitCollection)
        )
        authorLabel.text = ChannelHeaderLayout.author(title: channel.title ?? "", author: channel.author)
        authorLabel.isHidden = authorLabel.text == nil
        authorLabel.font = TypographyV2.meta.font(traits: traitCollection)
    }

    func apply(_ placement: ChannelBarGeometry.Placement, slots: ChannelHeaderLayout) {
        progress = placement.progress
        backdrop.alpha = placement.backdropAlpha
        edgeFade.alpha = progress
        authorLabel.alpha = placement.authorAlpha
        let authorHidden = placement.authorAlpha == 0
        if authorLabel.accessibilityElementsHidden != authorHidden {
            authorLabel.accessibilityElementsHidden = authorHidden
        }
        hairline.alpha = progress
        func place(_ node: UIView, size: CGSize, frame: CGRect) {
            node.bounds = CGRect(origin: .zero, size: size)
            node.transform = CGAffineTransform(scaleX: placement.scale, y: placement.scale)
            node.center = CGPoint(x: frame.midX, y: frame.midY)
        }
        place(coverView, size: slots.cover.size, frame: placement.cover)
        place(titleBlock, size: slots.titleBlock.size, frame: placement.titleBlock)
        titleLabel.frame = CGRect(x: 0, y: 0, width: slots.titleBlock.width, height: slots.titleHeight)
        authorLabel.frame = CGRect(x: 0, y: slots.titleHeight + 4,
                                   width: slots.titleBlock.width, height: slots.authorHeight)
    }

    func removeTranslation() {
        for node in [coverView, titleBlock] {
            node.layer.removeAnimation(forKey: ListActionMotion.translationKey)
        }
    }

    func animateTranslation(from delta: CGFloat) {
        guard abs(delta) > 0.5, !ListActionMotion.reduceMotion else { return }
        for node in [coverView, titleBlock] {
            let animation = CABasicAnimation(keyPath: "position.y")
            animation.isAdditive = true
            animation.fromValue = delta
            animation.toValue = 0
            animation.duration = ListActionMotion.duration
            animation.timingFunction = ListActionMotion.timingFunction
            node.layer.add(animation, forKey: ListActionMotion.translationKey)
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        backdrop.frame = bounds
        let pixel = 1 / traitCollection.displayScale
        hairline.frame = CGRect(x: 0, y: bounds.height - pixel, width: bounds.width, height: pixel)
    }

    @objc private func tapped() { onTap?() }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard !isHidden, alpha > 0.01, isUserInteractionEnabled else { return nil }
        // Nodes may still be below the bar bounds while tracking the header.
        if progress > 0, coverView.frame.contains(point) || titleBlock.frame.contains(point) { return self }
        return backdrop.alpha > 0.5 && bounds.contains(point) ? self : nil
    }
}
