import UIKit

/// Empty, failed, and initial loading states participate in the list's flow.
final class ChannelStateCell: UICollectionViewCell {
    static let reuseIdentifier = "ChannelStateCell"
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
        case .error:
            let button = AnycastButton.make(.secondary, title: "Retry", image: UIImage(systemName: "arrow.clockwise"))
            button.accessibilityIdentifier = "channel-retry"
            button.addAction(UIAction { _ in retry() }, for: .touchUpInside)
            state.configure(.init(title: "Couldn’t load this show.", actions: [button]))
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
