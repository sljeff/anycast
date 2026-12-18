import CoreImage
import Foundation
import Testing
import UIKit
import AnycastKit
@testable import Anycast

/// Shared helpers for the Listening UI/model/renderer tests.
enum ListeningTestSupport {

    static let utc = TimeZone(secondsFromGMT: 0)!

    static var utcCalendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.locale = Locale(identifier: "en_US_POSIX")
        cal.timeZone = utc
        return cal
    }

    static func utcDate(
        _ year: Int, _ month: Int, _ day: Int, hour: Int = 12
    ) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc
        return cal.date(from: DateComponents(
            year: year, month: month, day: day, hour: hour
        ))!
    }

    static func snapshot(
        window: ListeningStatsWindow = .month,
        totalSeconds: Int64 = 88_560,
        sessions: Int = 31,
        dailyAverageSeconds: Double = 2_880,
        completed: Int = 3,
        played: Int = 4,
        completionRate: Double? = 0.75,
        currentStreak: Int = 2,
        bestStreak: Int = 5,
        hourly: [Int64]? = nil,
        rhythmPeak: ListeningRhythmBlock? = nil,
        topShows: [ListeningTopShow]? = nil,
        buckets: [ListeningStatsBar] = []
    ) -> ListeningStatsSnapshot {
        var hours = hourly ?? Array(repeating: Int64(0), count: 24)
        if hours.count < 24 {
            hours.append(contentsOf: Array(repeating: Int64(0), count: 24 - hours.count))
        } else if hours.count > 24 {
            hours = Array(hours.prefix(24))
        }
        let peak = rhythmPeak ?? (
            hours.max() ?? 0 > 0
                ? ListeningRhythmBlock(
                    startHour: 20, endHour: 22, audibleSeconds: 700,
                    label: "Evening · 20:00–22:00"
                )
                : nil
        )
        return ListeningStatsSnapshot(
            window: window,
            totalAudibleSeconds: totalSeconds,
            totalSessions: sessions,
            dailyAverageSeconds: dailyAverageSeconds,
            dailyAverageDenominatorDays: 31,
            completionRate: completionRate,
            completedEpisodeCount: completed,
            playedEpisodeCount: played,
            currentStreakDays: currentStreak,
            bestStreakDays: bestStreak,
            buckets: buckets,
            hourlyTotals: hours,
            rhythmPeak: peak,
            topShows: topShows ?? []
        )
    }

    @MainActor
    static func allViews(in view: UIView) -> [UIView] {
        view.subviews.flatMap { [$0] + allViews(in: $0) }
    }

    @MainActor
    static func visibleTexts(in view: UIView) -> [String] {
        allViews(in: view).compactMap { candidate -> String? in
            guard let label = candidate as? UILabel else { return nil }
            var node: UIView? = label
            while let current = node {
                if current.isHidden || current.alpha == 0 { return nil }
                node = current.superview
            }
            return label.text
        }
    }

    @MainActor
    static func button(in view: UIView, labeled label: String) -> UIButton? {
        allViews(in: view).compactMap { $0 as? UIButton }.first {
            $0.accessibilityLabel == label || $0.configuration?.title == label
        }
    }

    @MainActor
    static func button(in view: UIView, identifier: String) -> UIButton? {
        allViews(in: view).compactMap { $0 as? UIButton }
            .first { $0.accessibilityIdentifier == identifier }
    }

    @MainActor
    static func waitUntil(
        timeout: TimeInterval = 4,
        _ condition: @escaping () async throws -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(try await condition())
    }

    @MainActor
    static func makeSceneWindow() throws -> UIWindow {
        let scene = try #require(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }
        )
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.isHidden = false
        return window
    }

    @MainActor
    static func mountRoot(_ controller: UIViewController) throws -> UIWindow {
        let window = try makeSceneWindow()
        window.rootViewController = controller
        controller.view.layoutIfNeeded()
        return window
    }

    static func qrMessages(in image: UIImage) -> [String] {
        guard let cgImage = image.cgImage else { return [] }
        let detector = CIDetector(
            ofType: CIDetectorTypeQRCode,
            context: nil,
            options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]
        )
        let features = detector?.features(in: CIImage(cgImage: cgImage)) ?? []
        return features.compactMap { ($0 as? CIQRCodeFeature)?.messageString }
    }

    static func solidImage(size: CGSize = CGSize(width: 80, height: 80), color: UIColor) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            color.setFill()
            UIRectFill(CGRect(origin: .zero, size: size))
        }
    }
}
