import Foundation
import Testing
import AnycastKit
@testable import Anycast

/// Pure view-model checks: integer-second hour formatting, episode/average
/// copy, zero-denominator completion, empty vs paused states, Library summary
/// copy, and truthful sync status transitions.
@MainActor
struct ListeningPageModelTests {

    private let now = ListeningTestSupport.utcDate(2026, 12, 15)

    @Test("Hours sum integer seconds first and round once to one decimal place")
    func hourFormattingAndLibraryCopy() {
        #expect(ListeningPageModel.hoursText(seconds: 0) == "0.0 hrs")
        #expect(ListeningPageModel.hoursText(seconds: 88_560) == "24.6 hrs")
        #expect(ListeningPageModel.hoursText(seconds: 3_600) == "1.0 hrs")
        #expect(ListeningPageModel.hoursText(seconds: 1_800) == "0.5 hrs")

        #expect(ListeningPageModel.librarySummaryText(totalSeconds: 88_560)
            == "24.6 hrs this month")
        #expect(ListeningPageModel.librarySummaryText(totalSeconds: 0)
            == "No listening activity yet")
        #expect(ListeningPageModel.librarySummaryText(totalSeconds: -10)
            == "No listening activity yet")
    }

    @Test("Hero period, total hours, episode summary, completion and streak copy")
    func heroAndMetricFormatting() {
        let snapshot = ListeningTestSupport.snapshot(
            totalSeconds: 88_560,
            sessions: 31,
            dailyAverageSeconds: 48 * 60,
            completed: 3,
            played: 4,
            completionRate: 0.75,
            currentStreak: 1,
            bestStreak: 4,
            hourly: [Int64](repeating: 0, count: 20) + [300, 400, 50, 100],
            topShows: [
                ListeningTopShow(key: "a", title: "Show A", audibleSeconds: 7_200),
                ListeningTopShow(key: "b", title: "Show B", audibleSeconds: 3_600),
            ]
        )
        let model = ListeningPageModel(
            snapshot: snapshot,
            now: now,
            calendar: ListeningTestSupport.utcCalendar,
            timeZone: ListeningTestSupport.utc
        )
        #expect(model.periodTitle == "December 2026")
        #expect(model.totalHoursText == "24.6 hrs")
        #expect(model.episodeSummaryText == "4 episodes · avg 48 min/day")
        #expect(model.episodeCount == 4)
        #expect(model.completionRateText == "75%")
        #expect(model.completedValueText == "75%")
        #expect(model.completedDetailText == "3 episodes completed")
        #expect(model.activeStreakText == "1 day")
        #expect(model.bestStreakText == "Best: 4 days")
        #expect(model.rhythmPeakText == "Evening · 20:00–22:00")
        #expect(model.displayState == .content)
        #expect(model.hasContent)
        #expect(model.topShows.map(\.title) == ["Show A", "Show B"])
        #expect(model.topShows[0].progress == 1)
        #expect(model.topShows[1].progress == 0.5)
        #expect(model.topShows[0].hoursText == "2.0 hrs")
        #expect(model.topShows[1].hoursText == "1.0 hrs")
        #expect(model.rhythmBars.count == 24)
        #expect(model.rhythmBars[20].seconds == 300)
        #expect(model.rhythmBars[21].fraction == 1)
    }

    @Test("Zero denominator shows an em dash and empty state is explicit")
    func zeroDenominatorAndEmptyState() {
        let snapshot = ListeningTestSupport.snapshot(
            totalSeconds: 0,
            sessions: 0,
            dailyAverageSeconds: 0,
            completed: 0,
            played: 0,
            completionRate: nil,
            currentStreak: 0,
            bestStreak: 0,
            hourly: [],
            rhythmPeak: nil,
            topShows: []
        )
        let model = ListeningPageModel(
            snapshot: snapshot,
            now: now,
            calendar: ListeningTestSupport.utcCalendar,
            timeZone: ListeningTestSupport.utc
        )
        #expect(model.completionRateText == "—")
        #expect(model.completedDetailText == "0 episodes completed")
        #expect(model.rhythmPeakText == "—")
        #expect(model.activeStreakText == "0 days")
        #expect(model.bestStreakText == "Best: 0 days")
        #expect(model.isEmpty)
        #expect(model.displayState == .empty)
        #expect(model.episodeSummaryText == "0 episodes · avg 0 min/day")
        #expect(model.topShows.isEmpty)
    }

    @Test("Paused state overrides content while retaining the window label")
    func pausedState() {
        let snapshot = ListeningTestSupport.snapshot()
        let model = ListeningPageModel(
            snapshot: snapshot,
            now: now,
            calendar: ListeningTestSupport.utcCalendar,
            timeZone: ListeningTestSupport.utc,
            isStatisticsEnabled: false
        )
        #expect(model.isPaused)
        #expect(model.displayState == .paused)
        #expect(!model.hasContent)
        #expect(model.periodTitle == "December 2026")
    }

    @Test("All four period titles match their window labels")
    func periodTitles() {
        let cal = ListeningTestSupport.utcCalendar
        #expect(ListeningPageModel.periodTitle(window: .sevenDays, now: now, calendar: cal) == "Last 7 Days")
        #expect(ListeningPageModel.periodTitle(window: .month, now: now, calendar: cal) == "December 2026")
        #expect(ListeningPageModel.periodTitle(window: .year, now: now, calendar: cal) == "2026")
        #expect(ListeningPageModel.periodTitle(window: .all, now: now, calendar: cal) == "All Time")
    }

    @Test("Sync strip is truthful across every sync state and toggle state")
    func truthfulSyncTransitions() {
        #expect(ListeningPageModel.syncStripText(status: .signedOut) == nil)
        #expect(ListeningPageModel.syncStripText(status: .synced) == "Synced to your account")
        #expect(ListeningPageModel.syncStripText(status: .syncing) == "Syncing…")
        #expect(ListeningPageModel.syncStripText(status: .pending) == "Pending sync")
        #expect(ListeningPageModel.syncStripText(status: .offline) == "Offline · Saved locally")
        #expect(ListeningPageModel.syncStripText(status: .paused) == "Sync paused")
        #expect(ListeningPageModel.syncStripText(status: .error) == "Couldn't sync · Tap to retry")

        #expect(ListeningPageModel.syncStripText(status: .synced, statisticsEnabled: false) == "Sync paused")
        #expect(ListeningPageModel.syncStripText(status: .syncing, statisticsEnabled: false) == "Sync paused")

        #expect(ListeningPageModel.syncStripNeedsRetry(status: .error))
        #expect(!ListeningPageModel.syncStripNeedsRetry(status: .error, statisticsEnabled: false))
        #expect(!ListeningPageModel.syncStripNeedsRetry(status: .synced))
        #expect(!ListeningPageModel.syncStripNeedsRetry(status: .offline))
        #expect(!ListeningPageModel.syncStripNeedsRetry(status: .pending))
        #expect(ListeningPageModel.syncStatusText(status: .synced) == "Synced to your account")
    }

    @Test("Episode counts use distinct playedEpisodeCount, never split or replayed session rows")
    func distinctPlayedEpisodeCount() {
        let calendar = ListeningTestSupport.utcCalendar
        let started = Int64(ListeningTestSupport.utcDate(2026, 12, 15).timeIntervalSince1970 * 1_000)
        func row(episode: String) -> ListeningSessionRow {
            ListeningSessionRow(
                ownerScope: "uid-A",
                id: UUID().uuidString.lowercased(),
                state: .finalized,
                clearGeneration: 1,
                deviceId: "11111111-1111-4111-8111-111111111111",
                enclosureUrl: "https://example.test/\(episode).mp3",
                rssFeedUrl: "https://example.test/feed.xml",
                showTitle: "Show",
                episodeTitle: episode,
                startedAtMs: started,
                endedAtMs: started + 120_000,
                timezoneOffsetMinutes: 0,
                audibleSeconds: 120,
                playbackRate: 1,
                startPositionSeconds: 0,
                endPositionSeconds: 120,
                completed: 0,
                createdAtMs: started
            )
        }
        let rows = [row(episode: "a"), row(episode: "a"), row(episode: "a"), row(episode: "b")]
        let snapshot = ListeningStatsAggregator.aggregate(
            rows: rows,
            window: .month,
            calendar: calendar,
            timeZone: ListeningTestSupport.utc,
            now: now
        )
        #expect(snapshot.totalSessions == 4)
        #expect(snapshot.playedEpisodeCount == 2)

        let model = ListeningPageModel(
            snapshot: snapshot,
            now: now,
            calendar: calendar,
            timeZone: ListeningTestSupport.utc
        )
        #expect(model.episodeCount == 2)
        #expect(model.episodeSummaryText.hasPrefix("2 episodes"))

        let shareModel = ListeningSummaryShareModel(
            snapshot: snapshot,
            periodTitle: "December 2026"
        )
        #expect(shareModel.episodeSummaryText.hasPrefix("2 episodes"))
    }

    @Test("Rejected rows stay local-only without retry; transient errors keep tap-to-retry")
    func rejectedNoticeVsRecoverableError() {
        #expect(ListeningPageModel.syncStripText(status: .synced, rejectedCount: 2)
            == "Some listening is saved on this iPhone only")
        #expect(!ListeningPageModel.syncStripNeedsRetry(status: .synced, rejectedCount: 2))
        #expect(ListeningPageModel.syncStripText(status: .synced, rejectedCount: 0)
            == "Synced to your account")
        #expect(ListeningPageModel.syncStripText(status: .error, rejectedCount: 0)
            == "Couldn't sync · Tap to retry")
        #expect(ListeningPageModel.syncStripNeedsRetry(status: .error, rejectedCount: 0))
    }

    @Test("Chart accessibility descriptions summarize period and hour values, not raw bar counts")
    func chartAccessibilityDescriptions() {
        let snapshot = ListeningTestSupport.snapshot(
            totalSeconds: 10_800,
            hourly: Array(repeating: Int64(0), count: 20) + [300, 400, 0, 0],
            buckets: [
                ListeningStatsBar(key: "2026-12-14", label: "12-14", audibleSeconds: 7_200),
                ListeningStatsBar(key: "2026-12-15", label: "12-15", audibleSeconds: 3_600),
            ]
        )
        let trend = ListeningPageModel.trendChartAccessibilityValue(snapshot: snapshot)
        #expect(trend.contains("12-14: 2.0 hrs"))
        #expect(trend.contains("12-15: 1.0 hrs"))
        #expect(trend.contains("Total 3.0 hrs"))

        let rhythm = ListeningPageModel.rhythmChartAccessibilityValue(snapshot: snapshot)
        #expect(rhythm.contains("Peak window Evening · 20:00–22:00"))
        #expect(rhythm.contains("20:00: 0.1 hrs"))
        #expect(rhythm.contains("21:00: 0.1 hrs"))

        let zero = ListeningStatsSnapshot.empty(window: .month)
        #expect(ListeningPageModel.trendChartAccessibilityValue(snapshot: zero)
            == "No listening time recorded in this period.")
        #expect(ListeningPageModel.rhythmChartAccessibilityValue(snapshot: zero)
            == "No listening time recorded in this period.")
    }
}
