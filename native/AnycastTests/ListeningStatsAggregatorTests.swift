import Foundation
import Testing
@testable import AnycastKit

@Suite
struct ListeningStatsAggregatorTests {

    private let utc = TimeZone(secondsFromGMT: 0)!

    private var calendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc
        cal.locale = Locale(identifier: "en_US_POSIX")
        return cal
    }

    private func utcDate(_ year: Int, _ month: Int, _ day: Int, hour: Int = 12) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = utc
        return cal.date(from: DateComponents(year: year, month: month, day: day, hour: hour))!
    }

    private func row(
        day: String,
        hour: Int = 12,
        seconds: Int,
        episode: String = "ep-1",
        completed: Bool = false,
        feed: String? = "https://shows.example.test/feed.xml",
        show: String = "Example Show",
        ownerScope: String = "uid-1",
        state: ListeningSessionState = .finalized,
        startedAtMs: Int64? = nil
    ) -> ListeningSessionRow {
        let started: Int64 = startedAtMs ?? 1_770_000_000_000
        return ListeningSessionRow(
            ownerScope: ownerScope,
            id: UUID().uuidString.lowercased(),
            state: state,
            clearGeneration: 1,
            deviceId: "11111111-1111-4111-8111-111111111111",
            enclosureUrl: "https://episodes.example.test/\(episode).mp3",
            episodeKey: ListeningSessionRow.episodeKey(
                forEnclosureURL: "https://episodes.example.test/\(episode).mp3"
            ),
            rssFeedUrl: feed,
            showTitle: show,
            episodeTitle: "Episode \(episode)",
            artworkUrl: nil,
            startedAtMs: started,
            endedAtMs: started + Int64(seconds) * 1_000,
            timezoneOffsetMinutes: 0,
            localDay: day,
            localHour: hour,
            audibleSeconds: seconds,
            playbackRate: 1.0,
            startPositionSeconds: 0,
            endPositionSeconds: seconds,
            completed: completed ? 1 : 0,
            createdAtMs: started
        )
    }

    // MARK: - Completion rate / denominator

    @Test("Completion rate counts distinct episodes, so replays count once; empty denominator is nil/—")
    func completionRateDistinctEpisodes() {
        let now = utcDate(2026, 3, 15)
        let rows = [
            row(day: "2026-03-15", seconds: 120, episode: "a", completed: true),
            row(day: "2026-03-15", seconds: 90, episode: "a", completed: true),
            row(day: "2026-03-14", seconds: 60, episode: "b", completed: false),
        ]
        let snapshot = ListeningStatsAggregator.aggregate(
            rows: rows, window: .sevenDays, calendar: calendar, timeZone: utc, now: now
        )
        #expect(snapshot.completedEpisodeCount == 1)
        #expect(snapshot.playedEpisodeCount == 2)
        #expect(snapshot.completionRate == 0.5)
        #expect(snapshot.completionRateDisplay == "50%")

        let empty = ListeningStatsAggregator.aggregate(
            rows: [],
            window: .sevenDays, calendar: calendar, timeZone: utc, now: now
        )
        #expect(empty.completionRate == nil)
        #expect(empty.completionRateDisplay == "—")
        #expect(empty.totalAudibleSeconds == 0)
        #expect(empty.dailyAverageSeconds == 0)

        let draftsOnly = ListeningStatsAggregator.aggregate(
            rows: [row(day: "2026-03-15", seconds: 600, episode: "draft", state: .draft)],
            window: .sevenDays, calendar: calendar, timeZone: utc, now: now
        )
        #expect(draftsOnly.playedEpisodeCount == 0)
        #expect(draftsOnly.completionRate == nil)
        #expect(draftsOnly.totalAudibleSeconds == 0)
    }

    // MARK: - Streaks

    @Test("Active streak honors today/yesterday grace; Best is all-time longest run")
    func activeStreakAndBest() {
        let now = utcDate(2026, 3, 15)
        // Qualifying: Mar 8,9 (2 days) and Mar 13,14,15 (3 days).
        // Mar 10 sums 59 → not qualifying.
        let rows = [
            row(day: "2026-03-15", seconds: 60, episode: "a"),
            row(day: "2026-03-14", seconds: 30, episode: "b"),
            row(day: "2026-03-14", seconds: 31, episode: "c"),
            row(day: "2026-03-13", seconds: 120, episode: "d"),
            row(day: "2026-03-10", seconds: 59, episode: "e"),
            row(day: "2026-03-09", seconds: 100, episode: "f"),
            row(day: "2026-03-08", seconds: 70, episode: "g"),
        ]
        let snapshot = ListeningStatsAggregator.aggregate(
            rows: rows, window: .sevenDays, calendar: calendar, timeZone: utc, now: now
        )
        #expect(snapshot.currentStreakDays == 3)
        #expect(snapshot.bestStreakDays == 3)
        #expect(snapshot.activeStreakDays == 3)

        // Latest qualifying day is yesterday (today only 30 s): the grace
        // window keeps the 3-day run ending yesterday alive.
        let graceRows = [
            row(day: "2026-03-15", seconds: 30, episode: "a"),
            row(day: "2026-03-14", seconds: 60, episode: "b"),
            row(day: "2026-03-13", seconds: 60, episode: "c"),
            row(day: "2026-03-12", seconds: 60, episode: "d"),
        ]
        let grace = ListeningStatsAggregator.aggregate(
            rows: graceRows, window: .month, calendar: calendar, timeZone: utc, now: now
        )
        #expect(grace.currentStreakDays == 3)
        #expect(grace.bestStreakDays == 3)

        // Latest qualifying day older than yesterday → current streak is 0,
        // while Best retains the all-time run.
        let staleRows = [
            row(day: "2026-03-15", seconds: 10, episode: "a"),
            row(day: "2026-03-14", seconds: 10, episode: "b"),
            row(day: "2026-03-13", seconds: 60, episode: "c"),
            row(day: "2026-03-12", seconds: 60, episode: "d"),
        ]
        let stale = ListeningStatsAggregator.aggregate(
            rows: staleRows, window: .month, calendar: calendar, timeZone: utc, now: now
        )
        #expect(stale.currentStreakDays == 0)
        #expect(stale.bestStreakDays == 2)

        // Streak is all-time (not limited to the selected 7D window).
        let oldRows = [
            row(day: "2026-01-01", seconds: 60, episode: "old1"),
            row(day: "2026-01-02", seconds: 60, episode: "old2"),
            row(day: "2026-01-03", seconds: 60, episode: "old3"),
            row(day: "2026-01-04", seconds: 60, episode: "old4"),
        ]
        let old = ListeningStatsAggregator.aggregate(
            rows: oldRows, window: .sevenDays, calendar: calendar, timeZone: utc, now: now
        )
        #expect(old.totalAudibleSeconds == 0)
        #expect(old.currentStreakDays == 0)
        #expect(old.bestStreakDays == 4)
    }

    // MARK: - Windows and zero-filling

    @Test("7D, Month, Year and All totals, denominators and zero-filled bars")
    func windowsAndZeroFill() {
        let now = utcDate(2026, 3, 15)
        let rows = [
            row(day: "2026-03-15", seconds: 600, episode: "today"),
            row(day: "2026-03-14", seconds: 300, episode: "yesterday"),
            row(day: "2026-03-09", seconds: 100, episode: "six-days-ago"),
            row(day: "2026-03-08", seconds: 999, episode: "seven-days-ago"),
            row(day: "2026-03-01", seconds: 1_000, episode: "month-start"),
            row(day: "2026-02-20", seconds: 5_000, episode: "previous-month"),
            row(day: "2025-12-31", seconds: 7_000, episode: "previous-year"),
        ]

        let week = ListeningStatsAggregator.aggregate(
            rows: rows, window: .sevenDays, calendar: calendar, timeZone: utc, now: now
        )
        #expect(week.totalAudibleSeconds == 1_000)
        #expect(week.dailyAverageDenominatorDays == 7)
        #expect(week.dailyAverageSeconds == Double(1_000) / 7.0)
        #expect(week.buckets.count == 7)
        #expect(week.buckets.map(\.key) == [
            "2026-03-09", "2026-03-10", "2026-03-11", "2026-03-12",
            "2026-03-13", "2026-03-14", "2026-03-15",
        ])
        #expect(week.buckets.map(\.audibleSeconds) == [100, 0, 0, 0, 0, 300, 600])
        #expect(week.dailyBars == week.buckets)
        #expect(week.monthlyBars.isEmpty)

        let month = ListeningStatsAggregator.aggregate(
            rows: rows, window: .month, calendar: calendar, timeZone: utc, now: now
        )
        #expect(month.totalAudibleSeconds == 2_999)
        #expect(month.dailyAverageDenominatorDays == 15)
        #expect(month.dailyAverageSeconds == Double(2_999) / 15.0)
        #expect(month.buckets.count == 15)
        #expect(month.buckets.first?.key == "2026-03-01")
        #expect(month.buckets.last?.key == "2026-03-15")
        #expect(month.buckets[0].audibleSeconds == 1_000)
        #expect(month.buckets[7].audibleSeconds == 999) // Mar 8
        #expect(month.buckets[8].audibleSeconds == 100) // Mar 9
        #expect(month.buckets[13].audibleSeconds == 300) // Mar 14
        #expect(month.buckets[14].audibleSeconds == 600) // Mar 15
        #expect(month.buckets.filter { $0.audibleSeconds == 0 }.count == 10)

        let year = ListeningStatsAggregator.aggregate(
            rows: rows, window: .year, calendar: calendar, timeZone: utc, now: now
        )
        #expect(year.totalAudibleSeconds == 7_999)
        #expect(year.dailyAverageDenominatorDays == 74)
        #expect(year.dailyAverageSeconds == Double(7_999) / 74.0)
        #expect(year.buckets.count == 12)
        #expect(year.buckets.map(\.label) == [
            "Jan", "Feb", "Mar", "Apr", "May", "Jun",
            "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
        ])
        #expect(year.buckets[0].audibleSeconds == 0)
        #expect(year.buckets[1].audibleSeconds == 5_000)
        #expect(year.buckets[2].audibleSeconds == 2_999)
        #expect(year.buckets[3].audibleSeconds == 0)
        #expect(year.monthlyBars == year.buckets)
        #expect(year.dailyBars.isEmpty)

        let all = ListeningStatsAggregator.aggregate(
            rows: rows, window: .all, calendar: calendar, timeZone: utc, now: now
        )
        #expect(all.totalAudibleSeconds == 14_999)
        #expect(all.dailyAverageDenominatorDays == 75)
        #expect(all.dailyAverageSeconds == Double(14_999) / 75.0)
        #expect(all.buckets.map(\.key) == [
            "2025-12", "2026-01", "2026-02", "2026-03",
        ])
        #expect(all.buckets.map(\.audibleSeconds) == [7_000, 0, 5_000, 2_999])

        let emptyAll = ListeningStatsAggregator.aggregate(
            rows: [], window: .all, calendar: calendar, timeZone: utc, now: now
        )
        #expect(emptyAll.totalAudibleSeconds == 0)
        #expect(emptyAll.dailyAverageDenominatorDays == 1)
        #expect(emptyAll.buckets.isEmpty)
    }

    // MARK: - 24-hour rhythm

    @Test("24-hour rhythm totals each hour and derives the peak 2-hour block label")
    func rhythmPeakBlock() {
        let now = utcDate(2026, 3, 15)
        let rows = [
            row(day: "2026-03-15", hour: 20, seconds: 300, episode: "a"),
            row(day: "2026-03-15", hour: 21, seconds: 400, episode: "b"),
            row(day: "2026-03-14", hour: 22, seconds: 50, episode: "c"),
            row(day: "2026-03-14", hour: 8, seconds: 20, episode: "d"),
            row(day: "2026-03-13", hour: 23, seconds: 100, episode: "e"),
        ]
        let snapshot = ListeningStatsAggregator.aggregate(
            rows: rows, window: .sevenDays, calendar: calendar, timeZone: utc, now: now
        )
        #expect(snapshot.hourlyTotals.count == 24)
        #expect(snapshot.hourlyTotals[20] == 300)
        #expect(snapshot.hourlyTotals[21] == 400)
        #expect(snapshot.hourlyTotals[22] == 50)
        #expect(snapshot.hourlyTotals[8] == 20)
        #expect(snapshot.hourlyTotals[23] == 100)
        #expect(snapshot.hourlyTotals.reduce(0, +) == 870)
        #expect(snapshot.rhythmPeak?.startHour == 20)
        #expect(snapshot.rhythmPeak?.endHour == 22)
        #expect(snapshot.rhythmPeak?.audibleSeconds == 700)
        #expect(snapshot.rhythmPeak?.label == "Evening · 20:00–22:00")
        #expect(snapshot.rhythmLabel == "Evening · 20:00–22:00")

        let zero = ListeningStatsAggregator.aggregate(
            rows: [], window: .month, calendar: calendar, timeZone: utc, now: now
        )
        #expect(zero.rhythmPeak == nil)
        #expect(zero.rhythmLabel == "—")
    }

    // MARK: - Top shows

    @Test("Top Shows groups by trimmed rssFeedUrl, falls back to normalized show title, caps at 5")
    func topShowsGroupingAndCap() {
        let now = utcDate(2026, 3, 15)
        let rows = [
            row(day: "2026-03-15", seconds: 200, episode: "a1",
                feed: " https://shows.example.test/a.xml ", show: "Show A"),
            row(day: "2026-03-14", seconds: 150, episode: "a2",
                feed: "https://shows.example.test/a.xml", show: "Show A Renamed"),
            row(day: "2026-03-15", seconds: 300, episode: "b1",
                feed: nil, show: "  Show   B  "),
            row(day: "2026-03-14", seconds: 50, episode: "b2",
                feed: "", show: "Show B"),
            row(day: "2026-03-15", seconds: 250, episode: "c1",
                feed: nil, show: "Show C"),
            row(day: "2026-03-15", seconds: 240, episode: "d1",
                feed: "https://shows.example.test/d.xml", show: "Show D"),
            row(day: "2026-03-15", seconds: 230, episode: "e1",
                feed: "https://shows.example.test/e.xml", show: "Show E"),
            row(day: "2026-03-15", seconds: 220, episode: "f1",
                feed: nil, show: ""),
            row(day: "2026-03-15", seconds: 210, episode: "g1",
                feed: "https://shows.example.test/g.xml", show: "Show G"),
            row(day: "2026-03-15", seconds: 100, episode: "h1",
                feed: "https://shows.example.test/h.xml", show: "Show H"),
        ]
        let snapshot = ListeningStatsAggregator.aggregate(
            rows: rows, window: .sevenDays, calendar: calendar, timeZone: utc, now: now
        )
        #expect(snapshot.topShows.count == 5)
        #expect(snapshot.topShows.map(\.audibleSeconds) == [350, 350, 250, 240, 230])
        // B's 300 + 50 = 350 and A's 200 + 150 = 350 tie, sorted by title A before B.
        #expect(snapshot.topShows.map(\.title).prefix(2) == ["Show A", "Show B"])
        #expect(!snapshot.topShows.contains { $0.title == "Unknown Show" })
        #expect(!snapshot.topShows.contains { $0.title == "Show H" }, "lowest-ranked show is outside top 5")

        // Unknown Show fallback still appears when it ranks in the top 5.
        let unknownRows = [
            row(day: "2026-03-15", seconds: 900, episode: "u1", feed: nil, show: "   "),
            row(day: "2026-03-15", seconds: 100, episode: "k1", feed: nil, show: "Known"),
        ]
        let unknown = ListeningStatsAggregator.aggregate(
            rows: unknownRows, window: .sevenDays, calendar: calendar, timeZone: utc, now: now
        )
        #expect(unknown.topShows.first?.title == "Unknown Show")
        #expect(unknown.topShows.first?.audibleSeconds == 900)
    }

    @Test("Non-Gregorian device calendars evaluate windows and streaks against Gregorian localDay strings")
    func buddhistCalendarMatchesGregorian() {
        let now = utcDate(2026, 3, 15)
        let rows = [
            row(day: "2026-03-15", seconds: 600, episode: "a", completed: true),
            row(day: "2026-03-14", seconds: 300, episode: "b"),
            row(day: "2026-03-13", seconds: 60, episode: "c"),
        ]
        var buddhist = Calendar(identifier: .buddhist)
        buddhist.timeZone = utc
        buddhist.locale = Locale(identifier: "th_TH")
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.timeZone = utc

        let fromGregorian = ListeningStatsAggregator.aggregate(
            rows: rows, window: .sevenDays,
            calendar: gregorian, timeZone: utc, now: now
        )
        let fromBuddhist = ListeningStatsAggregator.aggregate(
            rows: rows, window: .sevenDays,
            calendar: buddhist, timeZone: utc, now: now
        )
        #expect(fromBuddhist == fromGregorian)
        #expect(fromBuddhist.totalAudibleSeconds == 960)
        #expect(fromBuddhist.buckets.last?.key == "2026-03-15")
        #expect(fromBuddhist.buckets.map(\.audibleSeconds) == [0, 0, 0, 0, 60, 300, 600])
        #expect(fromBuddhist.currentStreakDays == 3)
        #expect(fromBuddhist.bestStreakDays == 3)
    }

    @Test("Westward-travel localDay dates ahead of today stay consistent across All totals/bars and Best streak")
    func futureLocalDayAfterWestwardTravel() {
        // Device is now local Mar 31; previously recorded sessions carry
        // localDay Apr 1 (ahead of local today after traveling west).
        let now = utcDate(2026, 3, 31)
        let rows = [
            row(day: "2026-03-30", seconds: 60, episode: "a"),
            row(day: "2026-03-31", seconds: 120, episode: "b"),
            row(day: "2026-04-01", seconds: 300, episode: "c"),
            row(day: "2026-04-02", seconds: 60, episode: "d"),
        ]
        let all = ListeningStatsAggregator.aggregate(
            rows: rows, window: .all, calendar: calendar, timeZone: utc, now: now
        )
        #expect(all.totalAudibleSeconds == 540)
        #expect(all.buckets.map(\.key) == ["2026-03", "2026-04"])
        #expect(all.buckets.map(\.audibleSeconds) == [180, 360])
        #expect(all.buckets.reduce(0) { $0 + $1.audibleSeconds } == all.totalAudibleSeconds)
        // Four consecutive recorded days including the ahead-of-today dates.
        #expect(all.bestStreakDays == 4)
        // Current streak counts backwards from today/yesterday only.
        #expect(all.currentStreakDays == 2)
        #expect(all.dailyAverageDenominatorDays == 2)

        // Future-only local dates still produce their month bar and Best run.
        let futureOnly = [
            row(day: "2026-04-01", seconds: 60, episode: "x"),
            row(day: "2026-04-02", seconds: 60, episode: "y"),
        ]
        let futureAll = ListeningStatsAggregator.aggregate(
            rows: futureOnly, window: .all, calendar: calendar, timeZone: utc, now: now
        )
        #expect(futureAll.totalAudibleSeconds == 120)
        #expect(futureAll.buckets.map(\.key) == ["2026-04"])
        #expect(futureAll.buckets.map(\.audibleSeconds) == [120])
        #expect(futureAll.bestStreakDays == 2)
        #expect(futureAll.currentStreakDays == 0)
    }

    // MARK: - Off-main DB execution

    @Test("Aggregator queries the indexed finalized projection off the main actor and filters owner/state")
    func offMainDatabaseQuery() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("listening-stats-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try await AppDatabase.openAt(
            directory.appendingPathComponent("anycast.db"), localeIdentifier: "en_US"
        )
        defer {
            try? database.queue.close()
            try? FileManager.default.removeItem(at: directory)
        }
        let repository = database.listeningSessionRepository()
        let now = utcDate(2026, 3, 15)
        let todayMs = Int64(now.timeIntervalSince1970 * 1_000)
        let yesterdayMs = Int64(utcDate(2026, 3, 14).timeIntervalSince1970 * 1_000)
        try await repository.insertOrReplace(
            row(day: "2026-03-15", seconds: 600, episode: "a", completed: true,
                ownerScope: "uid-1", startedAtMs: todayMs)
        )
        try await repository.insertOrReplace(
            row(day: "2026-03-14", seconds: 300, episode: "b",
                ownerScope: "uid-1", startedAtMs: yesterdayMs)
        )
        try await repository.insertOrReplace(
            row(day: "2026-03-15", seconds: 999, episode: "draft", ownerScope: "uid-1",
                state: .draft, startedAtMs: todayMs)
        )
        try await repository.insertOrReplace(
            row(day: "2026-03-15", seconds: 7_000, episode: "other", ownerScope: "uid-2",
                startedAtMs: todayMs)
        )

        let aggregator = ListeningStatsAggregator(
            database: database, calendar: calendar, timeZone: utc, now: { now }
        )
        let snapshot = try await Task.detached {
            try await aggregator.aggregate(ownerScope: "uid-1", window: .sevenDays)
        }.value
        #expect(snapshot.totalAudibleSeconds == 900)
        #expect(snapshot.totalSessions == 2)
        #expect(snapshot.completionRate == 0.5)
        #expect(snapshot.playedEpisodeCount == 2)
    }
}
