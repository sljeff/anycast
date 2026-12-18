import Foundation

/// The four listening statistics windows. Raw values match the UI window
/// labels (`7D`, `Month`, `Year`, `All`).
public enum ListeningStatsWindow: String, CaseIterable, Equatable, Sendable {
    case sevenDays = "7D"
    case month = "Month"
    case year = "Year"
    case all = "All"

    public static let last7Days = ListeningStatsWindow.sevenDays
}

/// One zero-filled chart bar. `key` is `YYYY-MM-DD` for daily windows and
/// `YYYY-MM` for monthly windows.
public struct ListeningStatsBar: Equatable, Sendable {
    public let key: String
    public let label: String
    public let audibleSeconds: Int64

    public init(key: String, label: String, audibleSeconds: Int64) {
        self.key = key
        self.label = label
        self.audibleSeconds = audibleSeconds
    }
}

/// The peak contiguous two-hour listening block within the 24-hour rhythm.
public struct ListeningRhythmBlock: Equatable, Sendable {
    public let startHour: Int
    public let endHour: Int
    public let audibleSeconds: Int64
    public let label: String

    public init(startHour: Int, endHour: Int, audibleSeconds: Int64, label: String) {
        self.startHour = startHour
        self.endHour = endHour
        self.audibleSeconds = audibleSeconds
        self.label = label
    }
}

/// One ranked show in `Top Shows`.
public struct ListeningTopShow: Equatable, Sendable {
    public let key: String
    public let title: String
    public let audibleSeconds: Int64
    public let artworkURL: String?

    public init(
        key: String,
        title: String,
        audibleSeconds: Int64,
        artworkURL: String? = nil
    ) {
        self.key = key
        self.title = title
        self.audibleSeconds = audibleSeconds
        self.artworkURL = artworkURL
    }
}

/// Complete deterministic statistics snapshot for one owner scope/window.
public struct ListeningStatsSnapshot: Equatable, Sendable {
    public let window: ListeningStatsWindow
    public let totalAudibleSeconds: Int64
    public let totalSessions: Int
    public let dailyAverageSeconds: Double
    public let dailyAverageDenominatorDays: Int
    public let completionRate: Double?
    public let completedEpisodeCount: Int
    public let playedEpisodeCount: Int
    public let currentStreakDays: Int
    public let bestStreakDays: Int
    public let buckets: [ListeningStatsBar]
    public let hourlyTotals: [Int64]
    public let rhythmPeak: ListeningRhythmBlock?
    public let topShows: [ListeningTopShow]

    public init(
        window: ListeningStatsWindow,
        totalAudibleSeconds: Int64,
        totalSessions: Int,
        dailyAverageSeconds: Double,
        dailyAverageDenominatorDays: Int,
        completionRate: Double?,
        completedEpisodeCount: Int,
        playedEpisodeCount: Int,
        currentStreakDays: Int,
        bestStreakDays: Int,
        buckets: [ListeningStatsBar],
        hourlyTotals: [Int64],
        rhythmPeak: ListeningRhythmBlock?,
        topShows: [ListeningTopShow]
    ) {
        self.window = window
        self.totalAudibleSeconds = totalAudibleSeconds
        self.totalSessions = totalSessions
        self.dailyAverageSeconds = dailyAverageSeconds
        self.dailyAverageDenominatorDays = dailyAverageDenominatorDays
        self.completionRate = completionRate
        self.completedEpisodeCount = completedEpisodeCount
        self.playedEpisodeCount = playedEpisodeCount
        self.currentStreakDays = currentStreakDays
        self.bestStreakDays = bestStreakDays
        self.buckets = buckets
        self.hourlyTotals = hourlyTotals
        self.rhythmPeak = rhythmPeak
        self.topShows = topShows
    }

    public var bars: [ListeningStatsBar] { buckets }
    public var dailyBars: [ListeningStatsBar] {
        window == .sevenDays || window == .month ? buckets : []
    }
    public var monthlyBars: [ListeningStatsBar] {
        window == .year || window == .all ? buckets : []
    }
    public var activeStreakDays: Int { currentStreakDays }
    public var activeStreak: Int { currentStreakDays }
    public var bestStreak: Int { bestStreakDays }
    public var dailyAverage: Double { dailyAverageSeconds }
    public var averageDailySeconds: Double { dailyAverageSeconds }
    public var totalSeconds: Int64 { totalAudibleSeconds }
    public var dailyAverageRoundedSeconds: Int64 {
        Int64(dailyAverageSeconds.rounded())
    }
    public var completionRateDisplay: String {
        guard let completionRate else { return "—" }
        return "\(Int((completionRate * 100).rounded()))%"
    }
    public var rhythmLabel: String {
        rhythmPeak?.label ?? "—"
    }
}

/// Pure, deterministic off-main aggregator over finalized listening rows.
/// Queries are unbuffered so clears, account switches and sync commits are
/// reflected immediately. Integer `audibleSeconds` are summed exactly and
/// only presentation formatting rounds.
public struct ListeningStatsAggregator: Sendable {
    public let database: AppDatabase
    public let calendar: Calendar
    public let timeZone: TimeZone
    private let now: @Sendable () -> Date

    public init(
        database: AppDatabase,
        calendar: Calendar = .current,
        timeZone: TimeZone? = nil,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.database = database
        let resolvedTimeZone = timeZone ?? calendar.timeZone
        var gregorian = Calendar(identifier: .gregorian)
        gregorian.locale = Locale(identifier: "en_US_POSIX")
        gregorian.timeZone = resolvedTimeZone
        self.calendar = gregorian
        self.timeZone = resolvedTimeZone
        self.now = now
    }

    @concurrent
    public func aggregate(
        ownerScope: String,
        window: ListeningStatsWindow
    ) async throws -> ListeningStatsSnapshot {
        let rows = try await database.queue.read { db in
            try ListeningSessionRow.fetchAll(
                db,
                sql: """
                SELECT * FROM listeningSession
                WHERE ownerScope = ? AND state = 'finalized'
                ORDER BY localDay ASC, startedAtMs ASC, id ASC
                """,
                arguments: [ownerScope]
            )
        }
        return Self.aggregate(
            rows: rows,
            window: window,
            calendar: calendar,
            timeZone: timeZone,
            now: now()
        )
    }

    public func stats(
        ownerScope: String,
        window: ListeningStatsWindow
    ) async throws -> ListeningStatsSnapshot {
        try await aggregate(ownerScope: ownerScope, window: window)
    }

    public func snapshot(
        ownerScope: String,
        window: ListeningStatsWindow
    ) async throws -> ListeningStatsSnapshot {
        try await aggregate(ownerScope: ownerScope, window: window)
    }

    public static func compute(
        rows: [ListeningSessionRow],
        window: ListeningStatsWindow,
        calendar: Calendar = .current,
        timeZone: TimeZone? = nil,
        now: Date = Date()
    ) -> ListeningStatsSnapshot {
        aggregate(rows: rows, window: window, calendar: calendar, timeZone: timeZone, now: now)
    }

    /// Pure computation over finalized rows. Rows may belong to any owner;
    /// callers should pass one scope's rows.
    public static func aggregate(
        rows: [ListeningSessionRow],
        window: ListeningStatsWindow,
        calendar: Calendar = .current,
        timeZone: TimeZone? = nil,
        now: Date = Date()
    ) -> ListeningStatsSnapshot {
        // Stored localDay strings are proleptic Gregorian YYYY-MM-DD; always
        // evaluate with Gregorian civil math even on non-Gregorian devices
        // (e.g. Buddhist calendar), preserving the caller's timezone.
        var cal = Calendar(identifier: .gregorian)
        cal.locale = Locale(identifier: "en_US_POSIX")
        cal.timeZone = timeZone ?? calendar.timeZone
        let normalizedRows = rows.filter { $0.isFinalized }
        let todayComps = cal.dateComponents([.year, .month, .day], from: now)
        let todayYear = todayComps.year ?? 1970
        let todayMonth = todayComps.month ?? 1
        let todayDay = todayComps.day ?? 1
        let todayOrdinal = dayOrdinal(year: todayYear, month: todayMonth, day: todayDay)

        let windowStartOrdinal: Int
        switch window {
        case .sevenDays:
            windowStartOrdinal = todayOrdinal - 6
        case .month:
            windowStartOrdinal = dayOrdinal(year: todayYear, month: todayMonth, day: 1)
        case .year:
            windowStartOrdinal = dayOrdinal(year: todayYear, month: 1, day: 1)
        case .all:
            windowStartOrdinal = normalizedRows
                .compactMap { dayOrdinal(fromLocalDay: $0.localDay) }
                .min() ?? todayOrdinal
        }

        func inWindow(_ row: ListeningSessionRow) -> Bool {
            guard let ordinal = dayOrdinal(fromLocalDay: row.localDay) else { return window == .all }
            switch window {
            case .all:
                return true
            case .sevenDays, .month, .year:
                return ordinal >= windowStartOrdinal && ordinal <= todayOrdinal
            }
        }

        let windowRows = normalizedRows.filter(inWindow)

        // Exact integer totals first.
        let totalAudibleSeconds = windowRows.reduce(Int64(0)) { $0 + Int64($1.audibleSeconds) }
        let totalSessions = windowRows.count

        let denominatorDays: Int
        switch window {
        case .sevenDays:
            denominatorDays = 7
        case .month:
            denominatorDays = max(1, todayDay)
        case .year:
            denominatorDays = max(1, todayOrdinal - dayOrdinal(year: todayYear, month: 1, day: 1) + 1)
        case .all:
            let earliest = normalizedRows.compactMap { dayOrdinal(fromLocalDay: $0.localDay) }.min()
            if let earliest {
                denominatorDays = max(1, todayOrdinal - earliest + 1)
            } else {
                denominatorDays = 1
            }
        }
        let dailyAverage = Double(totalAudibleSeconds) / Double(max(1, denominatorDays))

        // Completion rate: distinct episode keys.
        var playedEpisodes = Set<String>()
        var completedEpisodes = Set<String>()
        for row in windowRows {
            playedEpisodes.insert(row.episodeKey)
            if row.completed == 1 { completedEpisodes.insert(row.episodeKey) }
        }
        let completionRate: Double? = playedEpisodes.isEmpty
            ? nil
            : Double(completedEpisodes.count) / Double(playedEpisodes.count)

        // Buckets.
        let buckets: [ListeningStatsBar]
        switch window {
        case .sevenDays:
            var byDay: [Int: Int64] = [:]
            for row in windowRows {
                if let ordinal = dayOrdinal(fromLocalDay: row.localDay) {
                    byDay[ordinal, default: 0] += Int64(row.audibleSeconds)
                }
            }
            buckets = (0..<7).map { offset in
                let ordinal = todayOrdinal - 6 + offset
                let (y, m, d) = civilDate(fromDayOrdinal: ordinal)
                return ListeningStatsBar(
                    key: String(format: "%04d-%02d-%02d", y, m, d),
                    label: String(format: "%02d-%02d", m, d),
                    audibleSeconds: byDay[ordinal] ?? 0
                )
            }
        case .month:
            var byDay: [Int: Int64] = [:]
            for row in windowRows {
                if let ordinal = dayOrdinal(fromLocalDay: row.localDay) {
                    byDay[ordinal, default: 0] += Int64(row.audibleSeconds)
                }
            }
            let monthStart = dayOrdinal(year: todayYear, month: todayMonth, day: 1)
            buckets = (monthStart...todayOrdinal).map { ordinal in
                let (y, m, d) = civilDate(fromDayOrdinal: ordinal)
                return ListeningStatsBar(
                    key: String(format: "%04d-%02d-%02d", y, m, d),
                    label: String(format: "%02d-%02d", m, d),
                    audibleSeconds: byDay[ordinal] ?? 0
                )
            }
        case .year:
            var byMonth: [Int: Int64] = [:]
            for row in windowRows {
                let parts = row.localDay.split(separator: "-")
                guard parts.count == 3, let month = Int(parts[1]) else { continue }
                byMonth[month, default: 0] += Int64(row.audibleSeconds)
            }
            buckets = (1...12).map { month in
                ListeningStatsBar(
                    key: String(format: "%04d-%02d", todayYear, month),
                    label: monthAbbreviation(month),
                    audibleSeconds: byMonth[month] ?? 0
                )
            }
        case .all:
            var byMonth: [Int: Int64] = [:]
            var minMonthOrdinal = Int.max
            var maxMonthOrdinal = todayYear * 12 + (todayMonth - 1)
            for row in normalizedRows {
                let parts = row.localDay.split(separator: "-")
                guard parts.count == 3,
                      let y = Int(parts[0]), let m = Int(parts[1]) else { continue }
                let monthOrdinal = y * 12 + (m - 1)
                minMonthOrdinal = min(minMonthOrdinal, monthOrdinal)
                maxMonthOrdinal = max(maxMonthOrdinal, monthOrdinal)
                byMonth[monthOrdinal, default: 0] += Int64(row.audibleSeconds)
            }
            if normalizedRows.isEmpty || minMonthOrdinal == Int.max || minMonthOrdinal > maxMonthOrdinal {
                buckets = []
            } else {
                buckets = (minMonthOrdinal...maxMonthOrdinal).map { monthOrdinal in
                    let y = monthOrdinal / 12
                    let m = monthOrdinal % 12 + 1
                    return ListeningStatsBar(
                        key: String(format: "%04d-%02d", y, m),
                        label: monthAbbreviation(m),
                        audibleSeconds: byMonth[monthOrdinal] ?? 0
                    )
                }
            }
        }

        // Active streak: consecutive local days with >= 60 summed seconds.
        // Best includes every recorded day (including localDay values ahead
        // of today after westward travel); current counts backwards from
        // today/yesterday so future-labelled days never inflate it.
        var dayTotals: [Int: Int64] = [:]
        for row in normalizedRows {
            guard let ordinal = dayOrdinal(fromLocalDay: row.localDay) else { continue }
            dayTotals[ordinal, default: 0] += Int64(row.audibleSeconds)
        }
        let qualifyingDays = Set(dayTotals.filter { $0.value >= 60 }.keys)
        var currentStreak = 0
        var cursor: Int?
        if qualifyingDays.contains(todayOrdinal) {
            cursor = todayOrdinal
        } else if qualifyingDays.contains(todayOrdinal - 1) {
            cursor = todayOrdinal - 1
        }
        while let day = cursor, qualifyingDays.contains(day) {
            currentStreak += 1
            cursor = day - 1
        }
        var bestStreak = 0
        var running = 0
        var previousDay: Int?
        for day in qualifyingDays.sorted() {
            if let previousDay, day == previousDay + 1 {
                running += 1
            } else {
                running = 1
            }
            bestStreak = max(bestStreak, running)
            previousDay = day
        }

        // 24-hour rhythm.
        var hourly = Array(repeating: Int64(0), count: 24)
        for row in windowRows {
            let hour = min(max(row.localHour, 0), 23)
            hourly[hour] += Int64(row.audibleSeconds)
        }
        let hourlyTotal = hourly.reduce(0, +)
        var peak: ListeningRhythmBlock?
        if hourlyTotal > 0 {
            var bestStart = 0
            var bestSum: Int64 = -1
            for start in 0..<24 {
                let sum = hourly[start] + hourly[(start + 1) % 24]
                if sum > bestSum {
                    bestSum = sum
                    bestStart = start
                }
            }
            let endHour = (bestStart + 2) % 24
            let label = "\(periodName(bestStart)) · \(hourLabel(bestStart))–\(hourLabel(endHour))"
            peak = ListeningRhythmBlock(
                startHour: bestStart,
                endHour: endHour,
                audibleSeconds: bestSum,
                label: label
            )
        }

        // Top shows: group by trimmed rssFeedUrl, fallback normalized title.
        struct ShowAccumulator {
            var seconds: Int64
            var title: String
            var artworkURL: String?
        }
        var shows: [String: ShowAccumulator] = [:]
        for row in windowRows {
            let normalizedTitle = ListeningSessionRow.normalizedTitle(
                row.showTitle, fallback: "Unknown Show"
            )
            let trimmedURL = row.rssFeedUrl?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let key: String
            if !trimmedURL.isEmpty {
                key = "url:\(trimmedURL)"
            } else {
                key = "title:\(normalizedTitle.lowercased())"
            }
            let seconds = Int64(row.audibleSeconds)
            let trimmedArtwork = row.artworkUrl?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let artworkURL = trimmedArtwork.isEmpty ? nil : trimmedArtwork
            if var existing = shows[key] {
                existing.seconds += seconds
                if existing.title.isEmpty || (existing.title == "Unknown Show" && normalizedTitle != "Unknown Show") {
                    existing.title = normalizedTitle
                }
                if existing.artworkURL == nil { existing.artworkURL = artworkURL }
                shows[key] = existing
            } else {
                shows[key] = ShowAccumulator(
                    seconds: seconds,
                    title: normalizedTitle,
                    artworkURL: artworkURL
                )
            }
        }
        let topShows = shows
            .map { key, value in
                ListeningTopShow(
                    key: key,
                    title: value.title,
                    audibleSeconds: value.seconds,
                    artworkURL: value.artworkURL
                )
            }
            .sorted { lhs, rhs in
                if lhs.audibleSeconds != rhs.audibleSeconds {
                    return lhs.audibleSeconds > rhs.audibleSeconds
                }
                let comparison = lhs.title.localizedCaseInsensitiveCompare(rhs.title)
                if comparison != .orderedSame { return comparison == .orderedAscending }
                return lhs.key < rhs.key
            }
            .prefix(5)
            .map { $0 }

        return ListeningStatsSnapshot(
            window: window,
            totalAudibleSeconds: totalAudibleSeconds,
            totalSessions: totalSessions,
            dailyAverageSeconds: dailyAverage,
            dailyAverageDenominatorDays: denominatorDays,
            completionRate: completionRate,
            completedEpisodeCount: completedEpisodes.count,
            playedEpisodeCount: playedEpisodes.count,
            currentStreakDays: currentStreak,
            bestStreakDays: bestStreak,
            buckets: buckets,
            hourlyTotals: hourly,
            rhythmPeak: peak,
            topShows: topShows
        )
    }

    // MARK: - Civil calendar helpers

    /// Days since 1970-01-01 for a proleptic Gregorian civil date.
    static func dayOrdinal(year: Int, month: Int, day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let m = month
        let doy = (153 * (m + (m > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    static func dayOrdinal(fromLocalDay localDay: String) -> Int? {
        let parts = localDay.split(separator: "-")
        guard parts.count == 3,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]),
              (1...12).contains(month), (1...31).contains(day)
        else { return nil }
        return dayOrdinal(year: year, month: month, day: day)
    }

    static func civilDate(fromDayOrdinal ordinal: Int) -> (Int, Int, Int) {
        let z = ordinal + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365
        var year = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp + (mp < 10 ? 3 : -9)
        year += (month <= 2 ? 1 : 0)
        return (year, month, day)
    }

    private static func monthAbbreviation(_ month: Int) -> String {
        let names = ["Jan", "Feb", "Mar", "Apr", "May", "Jun",
                     "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]
        guard (1...12).contains(month) else { return "" }
        return names[month - 1]
    }

    private static func periodName(_ hour: Int) -> String {
        switch hour {
        case 5..<12: return "Morning"
        case 12..<17: return "Afternoon"
        case 17..<22: return "Evening"
        default: return "Night"
        }
    }

    private static func hourLabel(_ hour: Int) -> String {
        String(format: "%02d:00", hour)
    }
}
