import UIKit
import AnycastKit

/// Empty, failed, and initial loading states participate in the list's flow.
final class ChannelStateCell: UICollectionViewCell {
    static let reuseIdentifier = "ChannelStateCell"
    static let accessRestrictedMessage =
        "This podcast's host restricts external apps from loading its feed."
    private let state = EmptyStateView()
    private let spinner = UIActivityIndicatorView(style: .large)
    private var kind = ChannelViewController.StateKind.waiting

    override init(frame: CGRect) {
        super.init(frame: frame)
        state.setAlignsContentToTop(true)
        state.layoutMargins = UIEdgeInsets(top: 24, left: 0, bottom: 24, right: 0)
        contentView.addSubview(state)
        spinner.color = Theme.primary
        spinner.hidesWhenStopped = true
        contentView.addSubview(spinner)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(kind: ChannelViewController.StateKind, retry: @escaping () -> Void) {
        self.kind = kind
        state.isHidden = false
        spinner.stopAnimating()
        switch kind {
        case .error, .accessRestricted:
            let button = AnycastButton.make(.secondary, title: "Retry", image: AppIcons.retry)
            button.accessibilityIdentifier = "channel-retry"
            button.addAction(UIAction { _ in retry() }, for: .touchUpInside)
            state.configure(.init(
                title: "Couldn’t load this show.",
                message: kind == .accessRestricted
                    ? Self.accessRestrictedMessage
                    : "This feed may no longer work.",
                actions: [button]
            ))
        case .retryBanner:
            let button = AnycastButton.make(.secondary, title: "Retry", image: AppIcons.retry)
            button.accessibilityIdentifier = "channel-retry"
            button.addAction(UIAction { _ in retry() }, for: .touchUpInside)
            state.configure(.init(
                title: "Couldn’t update this show.",
                message: "Showing saved episodes.",
                actions: [button]
            ))
        case .empty:
            state.configure(.init(title: "No episodes yet."))
        case .noChannel:
            state.configure(.init(title: "No channel"))
        case .loading:
            state.isHidden = true
            spinner.startAnimating()
        case .waiting, .skeleton:
            state.isHidden = true
        }
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        state.frame = contentView.bounds
        spinner.center = CGPoint(x: bounds.midX, y: bounds.midY)
    }

    override func preferredLayoutAttributesFitting(_ layoutAttributes: UICollectionViewLayoutAttributes) -> UICollectionViewLayoutAttributes {
        let attributes = layoutAttributes.copy() as! UICollectionViewLayoutAttributes
        switch kind {
        case .waiting: attributes.size.height = 1
        case .loading, .skeleton: attributes.size.height = 120
        default: attributes.size.height = max(120, state.contentHeight(fittingWidth: attributes.size.width))
        }
        return attributes
    }
}

/// Section heading above healthy replacement feeds on an empty failed show.
final class ChannelAlternativesHeaderCell: UICollectionViewCell {
    static let reuseIdentifier = "ChannelAlternativesHeaderCell"
    static let titleText = "Other sources for this show"
    private let titleLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        titleLabel.text = Self.titleText
        titleLabel.font = TypographyV2.emphasis.font()
        titleLabel.textColor = Theme.onSurface
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 0
        titleLabel.accessibilityIdentifier = "channel-alternatives-title"
        titleLabel.accessibilityTraits = .header
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(titleLabel)
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: Spacing.pageH),
            titleLabel.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -Spacing.pageH),
            titleLabel.topAnchor.constraint(equalTo: contentView.topAnchor, constant: Spacing.sm),
            titleLabel.bottomAnchor.constraint(equalTo: contentView.bottomAnchor, constant: -Spacing.xs),
        ])
        accessibilityIdentifier = "channel-alternatives-header"
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }
}

/// One replacement feed row: cover, title and author, tappable to open it.
final class ChannelAlternativeCell: UICollectionViewCell {
    static let reuseIdentifier = "ChannelAlternativeCell"
    private let coverView = UIImageView()
    private let titleLabel = UILabel()
    private let authorLabel = UILabel()

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = Theme.surface
        contentView.layer.cornerRadius = Radius.card
        contentView.layer.cornerCurve = .continuous
        accessibilityIdentifier = "channel-alternative"

        coverView.contentMode = .scaleAspectFill
        coverView.clipsToBounds = true
        coverView.layer.cornerRadius = Radius.artwork
        coverView.layer.cornerCurve = .continuous
        coverView.translatesAutoresizingMaskIntoConstraints = false

        titleLabel.font = TypographyV2.emphasis.font()
        titleLabel.textColor = Theme.onSurface
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.numberOfLines = 2
        authorLabel.font = TypographyV2.meta.font()
        authorLabel.textColor = Theme.onSurfaceVariant
        authorLabel.adjustsFontForContentSizeCategory = true
        authorLabel.numberOfLines = 1

        let texts = UIStackView(arrangedSubviews: [titleLabel, authorLabel])
        texts.axis = .vertical
        texts.spacing = Spacing.xs
        texts.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(coverView)
        contentView.addSubview(texts)
        NSLayoutConstraint.activate([
            coverView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            coverView.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            coverView.widthAnchor.constraint(equalToConstant: 56),
            coverView.heightAnchor.constraint(equalToConstant: 56),
            coverView.topAnchor.constraint(greaterThanOrEqualTo: contentView.topAnchor, constant: Spacing.sm),
            coverView.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor, constant: -Spacing.sm),
            texts.leadingAnchor.constraint(equalTo: coverView.trailingAnchor, constant: Spacing.md),
            texts.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -Spacing.sm),
            texts.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            texts.topAnchor.constraint(greaterThanOrEqualTo: contentView.topAnchor, constant: Spacing.sm),
            texts.bottomAnchor.constraint(lessThanOrEqualTo: contentView.bottomAnchor, constant: -Spacing.sm),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func configure(row: SubscriptionRow) {
        let title = row.title ?? ""
        titleLabel.text = title
        let author = row.author ?? ""
        authorLabel.text = author
        authorLabel.isHidden = author.isEmpty
        coverView.setArtwork(
            row.imageUrl.flatMap(URL.init(string:)), title: title, side: 56
        )
        isAccessibilityElement = true
        accessibilityLabel = author.isEmpty ? title : "\(title), \(author)"
        accessibilityTraits = .button
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        coverView.kf.cancelDownloadTask()
        coverView.image = nil
    }

    override func preferredLayoutAttributesFitting(
        _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
        let attributes = layoutAttributes.copy() as! UICollectionViewLayoutAttributes
        let size = contentView.systemLayoutSizeFitting(
            CGSize(width: attributes.size.width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        )
        attributes.size.height = max(72, ceil(size.height))
        return attributes
    }
}
