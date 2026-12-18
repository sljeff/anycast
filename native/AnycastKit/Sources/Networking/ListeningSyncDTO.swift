import Foundation

/// One session in `POST /api/v2/listening/sync`'s `sessions` array.
public struct ListeningSessionWirePayload: Codable, Equatable, Sendable {
    public let id: String
    public let deviceId: String
    public let enclosureUrl: String
    public let episodeKey: String
    public let rssFeedUrl: String?
    public let showTitle: String
    public let episodeTitle: String
    public let artworkUrl: String?
    public let startedAtMs: Int64
    public let endedAtMs: Int64
    public let timezoneOffsetMinutes: Int
    public let localDay: String
    public let localHour: Int
    public let audibleSeconds: Int
    public let playbackRate: Double
    public let startPositionSeconds: Int
    public let endPositionSeconds: Int
    public let episodeDurationSeconds: Int?
    public let completed: Int
    public let createdAtMs: Int64

    enum CodingKeys: String, CodingKey {
        case id
        case deviceId = "device_id"
        case enclosureUrl = "enclosure_url"
        case episodeKey = "episode_key"
        case rssFeedUrl = "rss_feed_url"
        case showTitle = "show_title"
        case episodeTitle = "episode_title"
        case artworkUrl = "artwork_url"
        case startedAtMs = "started_at_ms"
        case endedAtMs = "ended_at_ms"
        case timezoneOffsetMinutes = "timezone_offset_minutes"
        case localDay = "local_day"
        case localHour = "local_hour"
        case audibleSeconds = "audible_seconds"
        case playbackRate = "playback_rate"
        case startPositionSeconds = "start_position_s"
        case endPositionSeconds = "end_position_s"
        case episodeDurationSeconds = "episode_duration_s"
        case completed
        case createdAtMs = "created_at_ms"
    }

    public init(
        id: String,
        deviceId: String,
        enclosureUrl: String,
        episodeKey: String,
        rssFeedUrl: String?,
        showTitle: String,
        episodeTitle: String,
        artworkUrl: String?,
        startedAtMs: Int64,
        endedAtMs: Int64,
        timezoneOffsetMinutes: Int,
        localDay: String,
        localHour: Int,
        audibleSeconds: Int,
        playbackRate: Double,
        startPositionSeconds: Int,
        endPositionSeconds: Int,
        episodeDurationSeconds: Int?,
        completed: Int,
        createdAtMs: Int64
    ) {
        self.id = id
        self.deviceId = deviceId
        self.enclosureUrl = enclosureUrl
        self.episodeKey = episodeKey
        self.rssFeedUrl = rssFeedUrl
        self.showTitle = showTitle
        self.episodeTitle = episodeTitle
        self.artworkUrl = artworkUrl
        self.startedAtMs = startedAtMs
        self.endedAtMs = endedAtMs
        self.timezoneOffsetMinutes = timezoneOffsetMinutes
        self.localDay = localDay
        self.localHour = localHour
        self.audibleSeconds = audibleSeconds
        self.playbackRate = playbackRate
        self.startPositionSeconds = startPositionSeconds
        self.endPositionSeconds = endPositionSeconds
        self.episodeDurationSeconds = episodeDurationSeconds
        self.completed = completed
        self.createdAtMs = createdAtMs
    }

    public init(_ row: ListeningSessionRow) {
        self.init(
            id: row.id,
            deviceId: row.deviceId,
            enclosureUrl: row.enclosureUrl,
            episodeKey: row.episodeKey,
            rssFeedUrl: row.rssFeedUrl,
            showTitle: row.showTitle,
            episodeTitle: row.episodeTitle,
            artworkUrl: row.artworkUrl,
            startedAtMs: row.startedAtMs,
            endedAtMs: row.endedAtMs,
            timezoneOffsetMinutes: row.timezoneOffsetMinutes,
            localDay: row.localDay,
            localHour: row.localHour,
            audibleSeconds: row.audibleSeconds,
            playbackRate: row.playbackRate,
            startPositionSeconds: row.startPositionSeconds,
            endPositionSeconds: row.endPositionSeconds,
            episodeDurationSeconds: row.episodeDurationSeconds,
            completed: row.completed,
            createdAtMs: row.createdAtMs
        )
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        deviceId = try values.decode(String.self, forKey: .deviceId)
        enclosureUrl = try values.decode(String.self, forKey: .enclosureUrl)
        episodeKey = try values.decode(String.self, forKey: .episodeKey)
        rssFeedUrl = try values.decodeIfPresent(String.self, forKey: .rssFeedUrl)
        showTitle = try values.decode(String.self, forKey: .showTitle)
        episodeTitle = try values.decode(String.self, forKey: .episodeTitle)
        artworkUrl = try values.decodeIfPresent(String.self, forKey: .artworkUrl)
        startedAtMs = try values.decode(Int64.self, forKey: .startedAtMs)
        endedAtMs = try values.decode(Int64.self, forKey: .endedAtMs)
        timezoneOffsetMinutes = try values.decode(Int.self, forKey: .timezoneOffsetMinutes)
        localDay = try values.decode(String.self, forKey: .localDay)
        localHour = try values.decode(Int.self, forKey: .localHour)
        audibleSeconds = try values.decode(Int.self, forKey: .audibleSeconds)
        playbackRate = try values.decode(Double.self, forKey: .playbackRate)
        startPositionSeconds = try values.decode(Int.self, forKey: .startPositionSeconds)
        endPositionSeconds = try values.decode(Int.self, forKey: .endPositionSeconds)
        episodeDurationSeconds = try values.decodeIfPresent(Int.self, forKey: .episodeDurationSeconds)
        completed = try values.decode(Int.self, forKey: .completed)
        createdAtMs = try values.decode(Int64.self, forKey: .createdAtMs)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(deviceId, forKey: .deviceId)
        try container.encode(enclosureUrl, forKey: .enclosureUrl)
        try container.encode(episodeKey, forKey: .episodeKey)
        if let rssFeedUrl {
            try container.encode(rssFeedUrl, forKey: .rssFeedUrl)
        } else {
            try container.encodeNil(forKey: .rssFeedUrl)
        }
        try container.encode(showTitle, forKey: .showTitle)
        try container.encode(episodeTitle, forKey: .episodeTitle)
        if let artworkUrl {
            try container.encode(artworkUrl, forKey: .artworkUrl)
        } else {
            try container.encodeNil(forKey: .artworkUrl)
        }
        try container.encode(startedAtMs, forKey: .startedAtMs)
        try container.encode(endedAtMs, forKey: .endedAtMs)
        try container.encode(timezoneOffsetMinutes, forKey: .timezoneOffsetMinutes)
        try container.encode(localDay, forKey: .localDay)
        try container.encode(localHour, forKey: .localHour)
        try container.encode(audibleSeconds, forKey: .audibleSeconds)
        try container.encode(playbackRate, forKey: .playbackRate)
        try container.encode(startPositionSeconds, forKey: .startPositionSeconds)
        try container.encode(endPositionSeconds, forKey: .endPositionSeconds)
        if let episodeDurationSeconds {
            try container.encode(episodeDurationSeconds, forKey: .episodeDurationSeconds)
        } else {
            try container.encodeNil(forKey: .episodeDurationSeconds)
        }
        try container.encode(completed, forKey: .completed)
        try container.encode(createdAtMs, forKey: .createdAtMs)
    }
}

/// A server session pulled from `POST /api/v2/listening/sync`: the upload
/// shape plus its `server_seq`.
public struct ListeningSessionWireRow: Codable, Equatable, Sendable {
    public let id: String
    public let deviceId: String
    public let enclosureUrl: String
    public let episodeKey: String
    public let rssFeedUrl: String?
    public let showTitle: String
    public let episodeTitle: String
    public let artworkUrl: String?
    public let startedAtMs: Int64
    public let endedAtMs: Int64
    public let timezoneOffsetMinutes: Int
    public let localDay: String
    public let localHour: Int
    public let audibleSeconds: Int
    public let playbackRate: Double
    public let startPositionSeconds: Int
    public let endPositionSeconds: Int
    public let episodeDurationSeconds: Int?
    public let completed: Int
    public let createdAtMs: Int64
    public let serverSeq: Int64

    enum CodingKeys: String, CodingKey {
        case id
        case deviceId = "device_id"
        case enclosureUrl = "enclosure_url"
        case episodeKey = "episode_key"
        case rssFeedUrl = "rss_feed_url"
        case showTitle = "show_title"
        case episodeTitle = "episode_title"
        case artworkUrl = "artwork_url"
        case startedAtMs = "started_at_ms"
        case endedAtMs = "ended_at_ms"
        case timezoneOffsetMinutes = "timezone_offset_minutes"
        case localDay = "local_day"
        case localHour = "local_hour"
        case audibleSeconds = "audible_seconds"
        case playbackRate = "playback_rate"
        case startPositionSeconds = "start_position_s"
        case endPositionSeconds = "end_position_s"
        case episodeDurationSeconds = "episode_duration_s"
        case completed
        case createdAtMs = "created_at_ms"
        case serverSeq = "server_seq"
    }

    public init(
        id: String,
        deviceId: String,
        enclosureUrl: String,
        episodeKey: String,
        rssFeedUrl: String?,
        showTitle: String,
        episodeTitle: String,
        artworkUrl: String?,
        startedAtMs: Int64,
        endedAtMs: Int64,
        timezoneOffsetMinutes: Int,
        localDay: String,
        localHour: Int,
        audibleSeconds: Int,
        playbackRate: Double,
        startPositionSeconds: Int,
        endPositionSeconds: Int,
        episodeDurationSeconds: Int?,
        completed: Int,
        createdAtMs: Int64,
        serverSeq: Int64 = 0
    ) {
        self.id = id
        self.deviceId = deviceId
        self.enclosureUrl = enclosureUrl
        self.episodeKey = episodeKey
        self.rssFeedUrl = rssFeedUrl
        self.showTitle = showTitle
        self.episodeTitle = episodeTitle
        self.artworkUrl = artworkUrl
        self.startedAtMs = startedAtMs
        self.endedAtMs = endedAtMs
        self.timezoneOffsetMinutes = timezoneOffsetMinutes
        self.localDay = localDay
        self.localHour = localHour
        self.audibleSeconds = audibleSeconds
        self.playbackRate = playbackRate
        self.startPositionSeconds = startPositionSeconds
        self.endPositionSeconds = endPositionSeconds
        self.episodeDurationSeconds = episodeDurationSeconds
        self.completed = completed
        self.createdAtMs = createdAtMs
        self.serverSeq = serverSeq
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        deviceId = try values.decode(String.self, forKey: .deviceId)
        enclosureUrl = try values.decode(String.self, forKey: .enclosureUrl)
        episodeKey = try values.decode(String.self, forKey: .episodeKey)
        rssFeedUrl = try values.decodeIfPresent(String.self, forKey: .rssFeedUrl)
        showTitle = try values.decode(String.self, forKey: .showTitle)
        episodeTitle = try values.decode(String.self, forKey: .episodeTitle)
        artworkUrl = try values.decodeIfPresent(String.self, forKey: .artworkUrl)
        startedAtMs = try values.decode(Int64.self, forKey: .startedAtMs)
        endedAtMs = try values.decode(Int64.self, forKey: .endedAtMs)
        timezoneOffsetMinutes = try values.decode(Int.self, forKey: .timezoneOffsetMinutes)
        localDay = try values.decode(String.self, forKey: .localDay)
        localHour = try values.decode(Int.self, forKey: .localHour)
        audibleSeconds = try values.decode(Int.self, forKey: .audibleSeconds)
        playbackRate = try values.decode(Double.self, forKey: .playbackRate)
        startPositionSeconds = try values.decode(Int.self, forKey: .startPositionSeconds)
        endPositionSeconds = try values.decode(Int.self, forKey: .endPositionSeconds)
        episodeDurationSeconds = try values.decodeIfPresent(Int.self, forKey: .episodeDurationSeconds)
        completed = try values.decode(Int.self, forKey: .completed)
        createdAtMs = try values.decode(Int64.self, forKey: .createdAtMs)
        serverSeq = try values.decodeIfPresent(Int64.self, forKey: .serverSeq) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(deviceId, forKey: .deviceId)
        try container.encode(enclosureUrl, forKey: .enclosureUrl)
        try container.encode(episodeKey, forKey: .episodeKey)
        if let rssFeedUrl {
            try container.encode(rssFeedUrl, forKey: .rssFeedUrl)
        } else {
            try container.encodeNil(forKey: .rssFeedUrl)
        }
        try container.encode(showTitle, forKey: .showTitle)
        try container.encode(episodeTitle, forKey: .episodeTitle)
        if let artworkUrl {
            try container.encode(artworkUrl, forKey: .artworkUrl)
        } else {
            try container.encodeNil(forKey: .artworkUrl)
        }
        try container.encode(startedAtMs, forKey: .startedAtMs)
        try container.encode(endedAtMs, forKey: .endedAtMs)
        try container.encode(timezoneOffsetMinutes, forKey: .timezoneOffsetMinutes)
        try container.encode(localDay, forKey: .localDay)
        try container.encode(localHour, forKey: .localHour)
        try container.encode(audibleSeconds, forKey: .audibleSeconds)
        try container.encode(playbackRate, forKey: .playbackRate)
        try container.encode(startPositionSeconds, forKey: .startPositionSeconds)
        try container.encode(endPositionSeconds, forKey: .endPositionSeconds)
        if let episodeDurationSeconds {
            try container.encode(episodeDurationSeconds, forKey: .episodeDurationSeconds)
        } else {
            try container.encodeNil(forKey: .episodeDurationSeconds)
        }
        try container.encode(completed, forKey: .completed)
        try container.encode(createdAtMs, forKey: .createdAtMs)
        try container.encode(serverSeq, forKey: .serverSeq)
    }
}

public enum ListeningSessionAckStatus: String, Codable, Equatable, Sendable {
    case inserted
    case duplicate
    case rejected
}

public struct ListeningSessionSyncAck: Codable, Equatable, Sendable {
    public let id: String
    public let status: ListeningSessionAckStatus
    public let serverSeq: Int64?
    public let code: String?
    public let message: String?

    enum CodingKeys: String, CodingKey {
        case id, status, code, message
        case serverSeq = "server_seq"
    }

    public init(
        id: String,
        status: ListeningSessionAckStatus,
        serverSeq: Int64? = nil,
        code: String? = nil,
        message: String? = nil
    ) {
        self.id = id
        self.status = status
        self.serverSeq = serverSeq
        self.code = code
        self.message = message
    }
}

public struct ListeningSessionSyncRequest: Encodable, Equatable, Sendable {
    public let cursor: Int64?
    public let expectedClearGeneration: Int?
    public let sessions: [ListeningSessionWirePayload]?

    public init(
        cursor: Int64?,
        expectedClearGeneration: Int?,
        sessions: [ListeningSessionWirePayload]?
    ) {
        self.cursor = cursor
        self.expectedClearGeneration = expectedClearGeneration
        self.sessions = sessions
    }

    enum CodingKeys: String, CodingKey {
        case cursor
        case expectedClearGeneration = "expected_clear_generation"
        case sessions
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let cursor { try container.encode(cursor, forKey: .cursor) }
        if let expectedClearGeneration {
            try container.encode(expectedClearGeneration, forKey: .expectedClearGeneration)
        }
        if let sessions { try container.encode(sessions, forKey: .sessions) }
    }
}

public struct ListeningSessionSyncResponse: Codable, Equatable, Sendable {
    public let resetRequired: Bool
    public let clearGeneration: Int
    public let serverTimeMs: Int64
    public let acks: [ListeningSessionSyncAck]
    public let nextCursor: Int64
    public let hasMore: Bool
    public let sessions: [ListeningSessionWireRow]

    enum CodingKeys: String, CodingKey {
        case acks, sessions
        case resetRequired = "reset_required"
        case clearGeneration = "clear_generation"
        case serverTimeMs = "server_time_ms"
        case nextCursor = "next_cursor"
        case hasMore = "has_more"
    }

    public init(
        resetRequired: Bool = false,
        clearGeneration: Int,
        serverTimeMs: Int64,
        acks: [ListeningSessionSyncAck] = [],
        nextCursor: Int64,
        hasMore: Bool = false,
        sessions: [ListeningSessionWireRow] = []
    ) {
        self.resetRequired = resetRequired
        self.clearGeneration = clearGeneration
        self.serverTimeMs = serverTimeMs
        self.acks = acks
        self.nextCursor = nextCursor
        self.hasMore = hasMore
        self.sessions = sessions
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        resetRequired = try values.decodeIfPresent(Bool.self, forKey: .resetRequired) ?? false
        clearGeneration = try values.decodeIfPresent(Int.self, forKey: .clearGeneration) ?? 0
        serverTimeMs = try values.decodeIfPresent(Int64.self, forKey: .serverTimeMs) ?? 0
        acks = try values.decodeIfPresent([ListeningSessionSyncAck].self, forKey: .acks) ?? []
        nextCursor = try values.decodeIfPresent(Int64.self, forKey: .nextCursor) ?? 0
        hasMore = try values.decodeIfPresent(Bool.self, forKey: .hasMore) ?? false
        sessions = try values.decodeIfPresent([ListeningSessionWireRow].self, forKey: .sessions) ?? []
    }
}

public struct ListeningSessionClearResponse: Codable, Equatable, Sendable {
    public let deleted: Bool
    public let clearGeneration: Int
    public let deletedCount: Int

    enum CodingKeys: String, CodingKey {
        case deleted
        case clearGeneration = "clear_generation"
        case deletedCount = "deleted_count"
    }

    public init(deleted: Bool, clearGeneration: Int, deletedCount: Int) {
        self.deleted = deleted
        self.clearGeneration = clearGeneration
        self.deletedCount = deletedCount
    }
}

public enum ListeningWireValidationError: Error, Equatable, Sendable {
    case invalidField(String)
}

public extension ListeningSessionWirePayload {
    /// Validates the exact V2 upload contract for one session.
    func validate() throws {
        guard ListeningSessionRow.canonicalUUID(id) == id else {
            throw ListeningWireValidationError.invalidField("id")
        }
        guard ListeningSessionRow.canonicalUUID(deviceId) == deviceId else {
            throw ListeningWireValidationError.invalidField("device_id")
        }
        guard let normalizedEnclosure = ListeningSessionRow.validURLString(enclosureUrl),
              normalizedEnclosure == enclosureUrl
        else {
            throw ListeningWireValidationError.invalidField("enclosure_url")
        }
        let expectedKey = ListeningSessionRow.episodeKey(forEnclosureURL: enclosureUrl)
        guard episodeKey.count == 64,
              episodeKey == episodeKey.lowercased(),
              episodeKey.allSatisfy({ $0.isHexDigit }),
              episodeKey == expectedKey
        else {
            throw ListeningWireValidationError.invalidField("episode_key")
        }
        if let rssFeedUrl {
            guard ListeningSessionRow.validURLString(rssFeedUrl) == rssFeedUrl else {
                throw ListeningWireValidationError.invalidField("rss_feed_url")
            }
        }
        guard !showTitle.isEmpty,
              showTitle.utf8.count <= ListeningSessionLimits.maxShowTitleBytes
        else {
            throw ListeningWireValidationError.invalidField("show_title")
        }
        guard !episodeTitle.isEmpty,
              episodeTitle.utf8.count <= ListeningSessionLimits.maxEpisodeTitleBytes
        else {
            throw ListeningWireValidationError.invalidField("episode_title")
        }
        if let artworkUrl {
            guard ListeningSessionRow.validURLString(artworkUrl) == artworkUrl else {
                throw ListeningWireValidationError.invalidField("artwork_url")
            }
        }
        guard startedAtMs > 0 else {
            throw ListeningWireValidationError.invalidField("started_at_ms")
        }
        guard endedAtMs >= startedAtMs else {
            throw ListeningWireValidationError.invalidField("ended_at_ms")
        }
        guard (ListeningSessionLimits.minTimezoneOffsetMinutes...ListeningSessionLimits.maxTimezoneOffsetMinutes)
            .contains(timezoneOffsetMinutes)
        else {
            throw ListeningWireValidationError.invalidField("timezone_offset_minutes")
        }
        let projection = ListeningSessionRow.localProjection(
            startedAtMs: startedAtMs,
            timezoneOffsetMinutes: timezoneOffsetMinutes
        )
        guard localDay == projection.localDay else {
            throw ListeningWireValidationError.invalidField("local_day")
        }
        guard localHour == projection.localHour,
              (0...23).contains(localHour)
        else {
            throw ListeningWireValidationError.invalidField("local_hour")
        }
        guard (ListeningSessionLimits.minAudibleSeconds...ListeningSessionLimits.maxAudibleSeconds)
            .contains(audibleSeconds)
        else {
            throw ListeningWireValidationError.invalidField("audible_seconds")
        }
        guard audibleSeconds <= Int((Double(endedAtMs - startedAtMs) / 1000.0).rounded(.up)) + 5 else {
            throw ListeningWireValidationError.invalidField("audible_seconds")
        }
        guard playbackRate >= ListeningSessionLimits.minPlaybackRate,
              playbackRate <= ListeningSessionLimits.maxPlaybackRate
        else {
            throw ListeningWireValidationError.invalidField("playback_rate")
        }
        guard startPositionSeconds >= 0 else {
            throw ListeningWireValidationError.invalidField("start_position_s")
        }
        guard endPositionSeconds >= 0 else {
            throw ListeningWireValidationError.invalidField("end_position_s")
        }
        if let episodeDurationSeconds, episodeDurationSeconds < 0 {
            throw ListeningWireValidationError.invalidField("episode_duration_s")
        }
        guard completed == 0 || completed == 1 else {
            throw ListeningWireValidationError.invalidField("completed")
        }
        guard createdAtMs > 0 else {
            throw ListeningWireValidationError.invalidField("created_at_ms")
        }
    }
}
