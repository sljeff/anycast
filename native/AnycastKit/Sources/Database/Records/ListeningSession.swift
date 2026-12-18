import CryptoKit
import Foundation
import GRDB

/// Lifecycle of one listening session row. A `draft` row is an in-place
/// crash-safe checkpoint of the active continuous listening interval; a
/// `finalized` row is immutable eligibility-for-upload history.
public enum ListeningSessionState: String, Codable, Equatable, Sendable {
    case draft
    case finalized
}

/// Local civil-clock projection of a session start instant under an explicit
/// UTC offset. `localDay` is `YYYY-MM-DD` and `localHour` is `0...23`.
public struct ListeningLocalProjection: Equatable, Sendable {
    public let localDay: String
    public let localHour: Int

    public init(localDay: String, localHour: Int) {
        self.localDay = localDay
        self.localHour = localHour
    }
}

/// Field limits and validation shared by local collection and the V2 wire
/// contract. They describe client behavior only; no server internals.
public enum ListeningSessionLimits {
    public static let minAudibleSeconds = 1
    public static let maxAudibleSeconds = 7_200
    public static let minPlaybackRate = 0.5
    public static let maxPlaybackRate = 4.0
    public static let minTimezoneOffsetMinutes = -840
    public static let maxTimezoneOffsetMinutes = 840
    public static let maxURLBytes = 2_048
    public static let maxShowTitleBytes = 500
    public static let maxEpisodeTitleBytes = 1_000
    public static let maxBatchSessions = 100
    public static let maxBatchBodyBytes = 262_144
    public static let maxIdempotencyKeyBytes = 128
    public static let minimumLogicalIntervalMilliseconds: Int64 = 5_000
    public static let draftCheckpointIntervalSeconds: Int64 = 30
}

/// One owner-scoped listening session. `ownerScope` is the Firebase UID for
/// account-owned rows and the empty string for signed-out local rows; `id`
/// is the canonical lowercase UUID string.
public struct ListeningSessionRow: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "listeningSession"
    public static var primaryKey: [String] { ["ownerScope", "id"] }

    public var ownerScope: String
    public var id: String
    public var state: String
    public var clearGeneration: Int
    public var deviceId: String
    public var enclosureUrl: String
    public var episodeKey: String
    public var rssFeedUrl: String?
    public var showTitle: String
    public var episodeTitle: String
    public var artworkUrl: String?
    public var startedAtMs: Int64
    public var endedAtMs: Int64
    public var timezoneOffsetMinutes: Int
    public var localDay: String
    public var localHour: Int
    public var audibleSeconds: Int
    public var playbackRate: Double
    public var startPositionSeconds: Int
    public var endPositionSeconds: Int
    public var episodeDurationSeconds: Int?
    public var completed: Int
    public var createdAtMs: Int64
    public var syncRejected: Int
    public var syncedAtMs: Int64?

    public init(
        ownerScope: String,
        id: String,
        state: String = ListeningSessionState.draft.rawValue,
        clearGeneration: Int = 0,
        deviceId: String,
        enclosureUrl: String,
        episodeKey: String? = nil,
        rssFeedUrl: String? = nil,
        showTitle: String,
        episodeTitle: String,
        artworkUrl: String? = nil,
        startedAtMs: Int64,
        endedAtMs: Int64,
        timezoneOffsetMinutes: Int,
        localDay: String? = nil,
        localHour: Int? = nil,
        audibleSeconds: Int,
        playbackRate: Double,
        startPositionSeconds: Int,
        endPositionSeconds: Int,
        episodeDurationSeconds: Int? = nil,
        completed: Int = 0,
        createdAtMs: Int64,
        syncRejected: Int = 0,
        syncedAtMs: Int64? = nil
    ) {
        let offset = Self.clampedOffsetMinutes(timezoneOffsetMinutes)
        let projection = Self.localProjection(
            startedAtMs: startedAtMs,
            timezoneOffsetMinutes: offset
        )
        self.ownerScope = ownerScope
        self.id = id
        self.state = state
        self.clearGeneration = max(0, clearGeneration)
        self.deviceId = deviceId
        self.enclosureUrl = enclosureUrl
        self.episodeKey = episodeKey ?? Self.episodeKey(forEnclosureURL: enclosureUrl)
        self.rssFeedUrl = rssFeedUrl
        self.showTitle = showTitle
        self.episodeTitle = episodeTitle
        self.artworkUrl = artworkUrl
        self.startedAtMs = startedAtMs
        self.endedAtMs = max(startedAtMs, endedAtMs)
        self.timezoneOffsetMinutes = offset
        self.localDay = localDay ?? projection.localDay
        self.localHour = localHour ?? projection.localHour
        self.audibleSeconds = max(0, audibleSeconds)
        self.playbackRate = playbackRate
        self.startPositionSeconds = max(0, startPositionSeconds)
        self.endPositionSeconds = max(0, endPositionSeconds)
        self.episodeDurationSeconds = episodeDurationSeconds
        self.completed = completed == 0 ? 0 : 1
        self.createdAtMs = createdAtMs
        self.syncRejected = syncRejected == 0 ? 0 : 1
        self.syncedAtMs = syncedAtMs
    }

    public init(
        ownerScope: String,
        id: String,
        state: ListeningSessionState,
        clearGeneration: Int = 0,
        deviceId: String,
        enclosureUrl: String,
        episodeKey: String? = nil,
        rssFeedUrl: String? = nil,
        showTitle: String,
        episodeTitle: String,
        artworkUrl: String? = nil,
        startedAtMs: Int64,
        endedAtMs: Int64,
        timezoneOffsetMinutes: Int,
        localDay: String? = nil,
        localHour: Int? = nil,
        audibleSeconds: Int,
        playbackRate: Double,
        startPositionSeconds: Int,
        endPositionSeconds: Int,
        episodeDurationSeconds: Int? = nil,
        completed: Int = 0,
        createdAtMs: Int64,
        syncRejected: Int = 0,
        syncedAtMs: Int64? = nil
    ) {
        self.init(
            ownerScope: ownerScope,
            id: id,
            state: state.rawValue,
            clearGeneration: clearGeneration,
            deviceId: deviceId,
            enclosureUrl: enclosureUrl,
            episodeKey: episodeKey,
            rssFeedUrl: rssFeedUrl,
            showTitle: showTitle,
            episodeTitle: episodeTitle,
            artworkUrl: artworkUrl,
            startedAtMs: startedAtMs,
            endedAtMs: endedAtMs,
            timezoneOffsetMinutes: timezoneOffsetMinutes,
            localDay: localDay,
            localHour: localHour,
            audibleSeconds: audibleSeconds,
            playbackRate: playbackRate,
            startPositionSeconds: startPositionSeconds,
            endPositionSeconds: endPositionSeconds,
            episodeDurationSeconds: episodeDurationSeconds,
            completed: completed,
            createdAtMs: createdAtMs,
            syncRejected: syncRejected,
            syncedAtMs: syncedAtMs
        )
    }

    public var stateKind: ListeningSessionState {
        ListeningSessionState(rawValue: state) ?? .draft
    }

    public var isFinalized: Bool { state == ListeningSessionState.finalized.rawValue }
    public var isDraft: Bool { state == ListeningSessionState.draft.rawValue }
    public var isCompleted: Bool { completed == 1 }
    public var isRejected: Bool { syncRejected == 1 }

    /// Canonical lowercase UUID string, or nil when `raw` is not a UUID.
    public static func canonicalUUID(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let uuid = UUID(uuidString: trimmed) else { return nil }
        return uuid.uuidString.lowercased()
    }

    /// Deterministic 64-char lowercase SHA-256 hex of trimmed UTF-8
    /// `enclosureUrl`.
    public static func episodeKey(forEnclosureURL url: String) -> String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = SHA256.hash(data: Data(trimmed.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public static func clampedOffsetMinutes(_ value: Int) -> Int {
        min(max(value, ListeningSessionLimits.minTimezoneOffsetMinutes),
            ListeningSessionLimits.maxTimezoneOffsetMinutes)
    }

    /// UTC projection of `startedAtMs + offset * 60_000` into local civil
    /// date and hour. Uses pure integer civil-calendar math so results do not
    /// depend on device locale or floating-point date formatting.
    public static func localProjection(
        startedAtMs: Int64,
        timezoneOffsetMinutes: Int
    ) -> ListeningLocalProjection {
        let offset = Int64(clampedOffsetMinutes(timezoneOffsetMinutes))
        let shifted = startedAtMs &+ offset * 60_000
        let dayMs: Int64 = 86_400_000
        let days = floorDiv(shifted, dayMs)
        let msInDay = shifted - days * dayMs
        let hour = Int(msInDay / 3_600_000)
        let (year, month, dayOfMonth) = civilFromDays(days)
        let localDay = String(format: "%04d-%02d-%02d", year, month, dayOfMonth)
        return ListeningLocalProjection(localDay: localDay, localHour: min(max(hour, 0), 23))
    }

    /// Valid absolute `http`/`https` URL string within 2048 UTF-8 bytes.
    public static func validURLString(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= ListeningSessionLimits.maxURLBytes,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil
        else { return nil }
        return trimmed
    }

    /// Truncates `value` to at most `maxBytes` UTF-8 bytes on a Character
    /// boundary.
    public static func truncateUTF8(_ value: String, maxBytes: Int) -> String {
        guard value.utf8.count > maxBytes else { return value }
        var result = ""
        var used = 0
        for character in value {
            let bytes = String(character).utf8.count
            if used + bytes > maxBytes { break }
            result.append(character)
            used += bytes
        }
        return result
    }

    public static func normalizedTitle(_ raw: String?, fallback: String) -> String {
        let collapsed = (raw ?? "")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
        return collapsed.isEmpty ? fallback : collapsed
    }

    private static func floorDiv(_ a: Int64, _ b: Int64) -> Int64 {
        let q = a / b
        let r = a % b
        return (r != 0 && (r < 0) != (b < 0)) ? q - 1 : q
    }

    /// Howard Hinnant's `civil_from_days` for proleptic Gregorian dates.
    private static func civilFromDays(_ daysSinceEpoch: Int64) -> (Int, Int, Int) {
        let z = daysSinceEpoch + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1_460 + doe / 36_524 - doe / 146_096) / 365
        var year = yoe + era * 400
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let day = doy - (153 * mp + 2) / 5 + 1
        let month = mp + (mp < 10 ? 3 : -9)
        year += (month <= 2 ? 1 : 0)
        return (Int(year), Int(month), Int(day))
    }
}
