import UIKit

@MainActor
final class ChannelToolsCell: UICollectionViewCell {

    static let reuseIdentifier = "ChannelToolsCell"
    /// 44 pt minimum hit area plus the 12 pt gap to the first card.
    static let fixedHeight: CGFloat = 56

    var onSearch: (() -> Void)?
    var onOrderToggle: (() -> Void)?

    private let orderButton = UIButton(type: .system)
    private let searchButton = UIButton(type: .system)

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentView.backgroundColor = .clear
        build()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    private func build() {
        orderButton.addAction(UIAction { [weak self] _ in self?.onOrderToggle?() }, for: .touchUpInside)
        orderButton.accessibilityIdentifier = "channel-order"
        orderButton.translatesAutoresizingMaskIntoConstraints = false
        orderButton.addPressFeedback()

        var search = UIButton.Configuration.plain()
        search.image = AppIcons.search
        search.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .title3)
        search.baseForegroundColor = Theme.onSurfaceVariant
        searchButton.configuration = search
        searchButton.accessibilityLabel = "Search episodes"
        searchButton.enableIconLargeContentViewer()
        searchButton.translatesAutoresizingMaskIntoConstraints = false
        searchButton.addAction(UIAction { [weak self] _ in self?.onSearch?() }, for: .touchUpInside)

        contentView.addSubview(orderButton)
        contentView.addSubview(searchButton)

        // Let the button padding hang into the margin to align its title
        // with the header text. Search always keeps its own hit target.
        NSLayoutConstraint.activate([
            orderButton.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: Spacing.pageH - Spacing.gap),
            orderButton.topAnchor.constraint(equalTo: contentView.topAnchor),
            orderButton.trailingAnchor.constraint(lessThanOrEqualTo: searchButton.leadingAnchor, constant: -Spacing.xs),
            orderButton.heightAnchor.constraint(greaterThanOrEqualToConstant: IconMetrics.minimumHit),

            searchButton.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -Spacing.pageH + 4),
            searchButton.centerYAnchor.constraint(equalTo: orderButton.centerYAnchor),
            searchButton.widthAnchor.constraint(equalToConstant: AnycastIconButton.standardDiameter),
            searchButton.heightAnchor.constraint(equalToConstant: AnycastIconButton.standardDiameter),
        ])
        setOrder(reversed: false)
    }

    /// The order label may wrap at accessibility sizes; the gap stays 12 pt.
    override func preferredLayoutAttributesFitting(
        _ layoutAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutAttributes {
        let attributes = layoutAttributes.copy() as! UICollectionViewLayoutAttributes
        let width = max(1, attributes.size.width - 2 * Spacing.pageH - AnycastIconButton.standardDiameter - Spacing.xs)
        let height = orderButton.systemLayoutSizeFitting(
            CGSize(width: width, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .required, verticalFittingPriority: .fittingSizeLevel
        ).height
        attributes.size.height = max(Self.fixedHeight, ceil(height) + EpisodeCardCell.spacing)
        return attributes
    }

    func setOrder(reversed: Bool) {
        var configuration = UIButton.Configuration.plain()
        configuration.titleLineBreakMode = .byWordWrapping
        configuration.title = reversed ? "Oldest first" : "Newest first"
        configuration.image = UIImage(systemName: "arrow.up.arrow.down")
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(textStyle: .caption1)
            .applying(UIImage.SymbolConfiguration(weight: .medium))
        configuration.imagePlacement = .trailing
        configuration.imagePadding = Spacing.sm
        configuration.baseForegroundColor = TypographyV2.emphasis.color
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: Spacing.gap, bottom: 0, trailing: Spacing.gap)
        let font = TypographyV2.emphasis.font(traits: traitCollection)
        configuration.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var outgoing = incoming
            outgoing.font = font
            return outgoing
        }
        UIView.performWithoutAnimation { orderButton.configuration = configuration }
        orderButton.titleLabel?.numberOfLines = 0
        orderButton.accessibilityLabel = configuration.title
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        onSearch = nil
        onOrderToggle = nil
    }
}
