import UIKit

/// Circular download/import progress ring (self-drawn widget #8, 07 §3) —
/// a CAShapeLayer driven by `strokeEnd`. Matches the Dart
/// CircularPercentIndicator(radius 8, lineWidth 3) on cards and is reused by
/// the OPML import indicator (07 §2.7).
final class ProgressRingView: UIView {

    var tintColorOverride: UIColor? {
        didSet { applyStroke() }
    }

    private let trackLayer = CAShapeLayer()
    private var indeterminate = false
    private let ringLayer = CAShapeLayer()

    init(lineWidth: CGFloat = 3) {
        super.init(frame: .zero)
        isAccessibilityElement = true
        accessibilityTraits = [.updatesFrequently]

        trackLayer.fillColor = UIColor.clear.cgColor
        trackLayer.lineWidth = lineWidth
        layer.addSublayer(trackLayer)
        NotificationCenter.default.addObserver(self, selector: #selector(updateRotation),
                                               name: UIAccessibility.reduceMotionStatusDidChangeNotification, object: nil)
        ringLayer.fillColor = UIColor.clear.cgColor
        ringLayer.lineWidth = lineWidth
        ringLayer.lineCap = .round
        ringLayer.strokeEnd = 0
        layer.addSublayer(ringLayer)
        applyStroke()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: Self, _) in
            self.applyStroke()
        }
    }

    /// The stroke is a CGColor (frozen at assignment, 09 §9a).
    private func applyStroke() {
        let tint = (tintColorOverride ?? Theme.primary).resolvedColor(with: traitCollection)
        ringLayer.strokeColor = tint.cgColor
        trackLayer.strokeColor = tint.withAlphaComponent(0.22).cgColor
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    /// Progress 0…1; clamped, and a non-finite value counts as 0 (min/max
    /// do not filter NaN). Drives strokeEnd — no animation (the Dart ring
    /// tracked download callbacks frame by frame), so the implicit layer
    /// action is disabled and every update lands immediately.
    func setProgress(_ progress: Double, downloading: Bool = false) {
        indeterminate = downloading && progress <= 0
        let clamped = min(max(progress.isFinite ? progress : 0, 0), 1)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ringLayer.strokeEnd = indeterminate ? 0.28 : CGFloat(clamped)
        CATransaction.commit()
        updateRotation()
        accessibilityValue = indeterminate ? "Downloading" : "\(Int(clamped * 100)) percent"
    }

    override var isHidden: Bool {
        didSet { updateRotation() }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateRotation()
    }

    @objc private func updateRotation() {
        guard indeterminate, !isHidden, window != nil, !Motion.reduceMotion else {
            ringLayer.removeAnimation(forKey: "download")
            return
        }
        guard ringLayer.animation(forKey: "download") == nil else { return }
        let rotation = CABasicAnimation(keyPath: "transform.rotation.z")
        rotation.byValue = Double.pi * 2
        rotation.duration = 1
        rotation.repeatCount = .infinity
        ringLayer.add(rotation, forKey: "download")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let radius = (min(bounds.width, bounds.height) - ringLayer.lineWidth) / 2
        let path = UIBezierPath(
            arcCenter: center,
            radius: max(radius, 0),
            startAngle: -.pi / 2,
            endAngle: .pi * 1.5,
            clockwise: true
        )
        trackLayer.frame = bounds
        trackLayer.path = path.cgPath
        ringLayer.bounds = bounds
        ringLayer.position = center
        ringLayer.path = path.cgPath
    }
}
