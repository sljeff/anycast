import Foundation
import AnycastKit

/// Pure presentation model for the Listening statistics screen and the
/// compact Library summary row. UI-free so formatting, empty/paused states,
/// and truthful sync copy are testable independently of UIKit.
struct ListeningPageModel: Equatable {

    struct RhythmBar: Equatable {
        let hour: Int
        let seconds: Int64
        let fraction: Double
    }

    struct TopShow: Equatable {
        let key: String
        let title: String
        let artworkURL: String?
        let seconds: Int64
        let hoursText: String
        let progress: Double
    }

    enum DisplayState: Equatable {
        case paused
        case empty
        case content
    }

    let window: ListeningStatsWindow
    let periodTitle: String
    let totalAudibleSeconds: Int64
    let totalHoursText: String
    let episodeSummaryText: String
    let completedEpisodeCount: Int
    let completedCountText: String
    let completionRateText: String
    let completedValueText: String
    let completedDetailText: String
    let activeStreakDays: Int
    let activeStreakText: String
    let bestStreakDays: Int
    let bestStreakText: String
    let rhythmPeakText: String
    let rhythmBars: [RhythmBar]
    let topShows: [TopShow]
    let totalSessions: Int
    let episodeCount: Int
    let isStatisticsEnabled: Bool

    init(
        snapshot: ListeningStatsSnapshot,
        now: Date = Date(),
        calendar: Calendar = .current,
        timeZone: TimeZone? = nil,
        isStatisticsEnabled: Bool = true
    ) {
        let resolvedWindow = snapshot.window
        self.window = resolvedWindow
        self.periodTitle = Self.periodTitle(
            window: resolvedWindow, now: now, calendar: calendar, timeZone: timeZone
        )
        self.totalAudibleSeconds = snapshot.totalAudibleSeconds
        self.totalHoursText = Self.hoursText(seconds: snapshot.totalAudibleSeconds)
        self.episodeSummaryText = Self.episodeSummaryText(snapshot: snapshot)
        self.completedEpisodeCount = snapshot.completedEpisodeCount
        self.completedCountText = Self.episodeCountText(snapshot.completedEpisodeCount)
        self.completionRateText = Self.completionRateText(snapshot: snapshot)
        self.completedValueText = self.completionRateText
        self.completedDetailText = "\(self.completedCountText) completed"
        self.activeStreakDays = snapshot.currentStreakDays
        self.activeStreakText = Self.streakDaysText(snapshot.currentStreakDays)
        self.bestStreakDays = snapshot.bestStreakDays
        self.bestStreakText = Self.bestStreakText(snapshot.bestStreakDays)
        self.rhythmPeakText = snapshot.rhythmLabel
        self.totalSessions = snapshot.totalSessions
        self.episodeCount = snapshot.playedEpisodeCount
        self.isStatisticsEnabled = isStatisticsEnabled

        var hourly = snapshot.hourlyTotals
        if hourly.count < 24 {
            hourly.append(contentsOf: Array(repeating: Int64(0), count: 24 - hourly.count))
        } else if hourly.count > 24 {
            hourly = Array(hourly.prefix(24))
        }
        let maxHourly = hourly.max() ?? 0
        self.rhythmBars = hourly.enumerated().map { hour, seconds in
            RhythmBar(
                hour: hour,
                seconds: seconds,
                fraction: maxHourly > 0 ? Double(seconds) / Double(maxHourly) : 0
            )
        }

        let maxShowSeconds = snapshot.topShows.first?.audibleSeconds ?? 0
        self.topShows = snapshot.topShows.prefix(5).map { show in
            let title = show.title.trimmingCharacters(in: .whitespacesAndNewlines)
            let progress: Double
            if maxShowSeconds > 0 {
                progress = min(1, max(0, Double(show.audibleSeconds) / Double(maxShowSeconds)))
            } else {
                progress = 0
            }
            return TopShow(
                key: show.key,
                title: title.isEmpty ? "Unknown Show" : title,
                artworkURL: show.artworkURL,
                seconds: show.audibleSeconds,
                hoursText: Self.hoursText(seconds: show.audibleSeconds),
                progress: progress
            )
        }
    }

    var isPaused: Bool { !isStatisticsEnabled }
    var isEmpty: Bool { totalSessions == 0 }
    var hasContent: Bool { !isPaused && !isEmpty }

    var displayState: DisplayState {
        if isPaused { return .paused }
        if isEmpty { return .empty }
        return .content
    }

    // MARK: - Formatting

    /// Exact integer seconds summed first, rounded once to one decimal hour.
    static func hoursText(seconds: Int64) -> String {
        let value = Double(max(0, seconds)) / 3_600.0
        let number = String(
            format: "%.1f", locale: Locale(identifier: "en_US_POSIX"), value
        )
        return "\(number) hrs"
    }

    static func librarySummaryText(totalSeconds: Int64, isStatisticsEnabled: Bool = true) -> String {
        guard totalSeconds > 0 else { return "No listening activity yet" }
        return "\(hoursText(seconds: totalSeconds)) this month"
    }

    static func episodeCountText(_ count: Int) -> String {
        count == 1 ? "1 episode" : "\(count) episodes"
    }

    static func dailyAverageText(seconds: Double) -> String {
        let minutes = Int((max(0, seconds) / 60).rounded())
        return "\(minutes) min/day"
    }

    static func episodeSummaryText(snapshot: ListeningStatsSnapshot) -> String {
        "\(episodeCountText(snapshot.playedEpisodeCount)) · avg \(dailyAverageText(seconds: snapshot.dailyAverageSeconds))"
    }

    static func completionRateText(snapshot: ListeningStatsSnapshot) -> String {
        guard snapshot.playedEpisodeCount > 0, let rate = snapshot.completionRate else {
            return "—"
        }
        return "\(Int((rate * 100).rounded()))%"
    }

    static func streakDaysText(_ days: Int) -> String {
        let clamped = max(0, days)
        return clamped == 1 ? "1 day" : "\(clamped) days"
    }

    static func bestStreakText(_ days: Int) -> String {
        "Best: \(streakDaysText(days))"
    }

    static func periodTitle(
        window: ListeningStatsWindow,
        now: Date,
        calendar: Calendar = .current,
        timeZone: TimeZone? = nil
    ) -> String {
        switch window {
        case .sevenDays:
            return "Last 7 Days"
        case .all:
            return "All Time"
        case .year, .month:
            var gregorian = Calendar(identifier: .gregorian)
            gregorian.locale = Locale(identifier: "en_US_POSIX")
            gregorian.timeZone = timeZone ?? calendar.timeZone
            let components = gregorian.dateComponents([.year, .month], from: now)
            let year = components.year ?? 1970
            if window == .year {
                return "\(year)"
            }
            let month = min(max(components.month ?? 1, 1), 12)
            return "\(monthNames[month - 1]) \(year)"
        }
    }

    private static let monthNames = [
        "January", "February", "March", "April", "May", "June",
        "July", "August", "September", "October", "November", "December",
    ]

    // MARK: - Chart accessibility

    static func trendChartAccessibilityValue(snapshot: ListeningStatsSnapshot) -> String {
        let nonzero = snapshot.buckets.filter { $0.audibleSeconds > 0 }
        guard !nonzero.isEmpty else {
            if snapshot.totalAudibleSeconds > 0 {
                return "Total \(hoursText(seconds: snapshot.totalAudibleSeconds))."
            }
            return "No listening time recorded in this period."
        }
        let values = nonzero.map {
            "\($0.label): \(hoursText(seconds: $0.audibleSeconds))"
        }.joined(separator: ", ")
        return "\(values). Total \(hoursText(seconds: snapshot.totalAudibleSeconds))."
    }

    static func rhythmChartAccessibilityValue(
        snapshot: ListeningStatsSnapshot
    ) -> String {
        let hourly = snapshot.hourlyTotals
        guard hourly.count == 24 else {
            return snapshot.rhythmLabel == "—"
                ? "No listening time recorded in this period."
                : "Peak window \(snapshot.rhythmLabel)."
        }
        let nonzero = hourly.enumerated().filter { $0.element > 0 }
        guard !nonzero.isEmpty else {
            return "No listening time recorded in this period."
        }
        let hours = nonzero.map { hour, seconds in
            String(format: "%02d:00", hour) + ": " + hoursText(seconds: seconds)
        }.joined(separator: ", ")
        return "Peak window \(snapshot.rhythmLabel). \(hours)"
    }

    // MARK: - Sync strip

    static func syncStripText(
        status: ListeningSyncController.SyncStatus,
        statisticsEnabled: Bool = true,
        rejectedCount: Int = 0
    ) -> String? {
        guard status != .signedOut else { return nil }
        if !statisticsEnabled || status == .paused { return "Sync paused" }
        switch status {
        case .signedOut:
            return nil
        case .synced:
            if rejectedCount > 0 { return "Some listening is saved on this iPhone only" }
            return "Synced to your account"
        case .syncing:
            return "Syncing…"
        case .pending:
            return "Pending sync"
        case .offline:
            return "Offline · Saved locally"
        case .paused:
            return "Sync paused"
        case .error:
            return "Couldn't sync · Tap to retry"
        }
    }

    static func syncStripNeedsRetry(
        status: ListeningSyncController.SyncStatus,
        statisticsEnabled: Bool = true,
        rejectedCount: Int = 0
    ) -> Bool {
        guard statisticsEnabled else { return false }
        // Only recoverable failures retry; permanently rejected rows are
        // skipped by ordinary sync and stay local-only.
        return status == .error
    }

    static func syncStatusText(
        status: ListeningSyncController.SyncStatus,
        statisticsEnabled: Bool = true,
        rejectedCount: Int = 0
    ) -> String? {
        syncStripText(
            status: status,
            statisticsEnabled: statisticsEnabled,
            rejectedCount: rejectedCount
        )
    }
}

extension ListeningStatsSnapshot {
    /// Deterministic zero snapshot for a window, used for 0-state share cards.
    static func empty(window: ListeningStatsWindow) -> ListeningStatsSnapshot {
        ListeningStatsSnapshot(
            window: window,
            totalAudibleSeconds: 0,
            totalSessions: 0,
            dailyAverageSeconds: 0,
            dailyAverageDenominatorDays: 1,
            completionRate: nil,
            completedEpisodeCount: 0,
            playedEpisodeCount: 0,
            currentStreakDays: 0,
            bestStreakDays: 0,
            buckets: [],
            hourlyTotals: Array(repeating: Int64(0), count: 24),
            rhythmPeak: nil,
            topShows: []
        )
    }
}
