import Testing
import UIKit
@testable import Anycast

@MainActor
struct ProgressRingTests {
    @Test func downloadingAndReuse() throws {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        let host = UIViewController()
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        let cell = EpisodeCardCell(frame: CGRect(x: 0, y: 0, width: 360, height: 100))
        host.view.addSubview(cell)
        func find(_ view: UIView) -> ProgressRingView? {
            if let ring = view as? ProgressRingView { return ring }
            for child in view.subviews { if let ring = find(child) { return ring } }
            return nil
        }
        let ring = try #require(find(cell))
        cell.updateDownload(.downloading(0))
        let strokes = ring.layer.sublayers?.compactMap { $0 as? CAShapeLayer } ?? []
        #expect(strokes.contains { $0.strokeEnd == 1 && ($0.strokeColor?.alpha ?? 1) < 1 })
        let arc = try #require(strokes.first { $0.strokeEnd > $0.strokeStart && $0.strokeEnd < 1 })
        #expect(!ring.isHidden && !arc.isHidden && arc.opacity > 0)
        #expect(ring.accessibilityValue == "Downloading")
        #expect((arc.animationKeys() == nil) == Motion.reduceMotion)
        cell.updateDownload(.downloading(0.4))
        #expect(abs(arc.strokeEnd - 0.4) < 0.001 && arc.animationKeys() == nil)
        cell.updateDownload(.downloading(0))
        cell.updateDownload(.hidden)
        #expect(arc.animationKeys() == nil)
        cell.updateDownload(.downloading(0))
        cell.prepareForReuse()
        #expect(arc.animationKeys() == nil && ring.isHidden)
        ring.setProgress(0)
        #expect(arc.strokeEnd == 0 && ring.accessibilityValue == "0 percent")
    }
}
