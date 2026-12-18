import Foundation

/// One moment in `POST /api/v2/moments/sync`'s `upserts` array.
public struct V2MomentUpsert: Codable, Equatable, Sendable {
    public let id: String
    public let enclosureURL: String
    public let rssFeedURL: String?
    public let episodeTitle: String
    public let showTitle: String
    public let artworkURL: String?
    public let startMs: Int64
    public let endMs: Int64
    public let quoteText: String
    public let translationText: String?
    public let note: String?
    public let source: String
    public let createdAtMs: Int64
    public let updatedAtMs: Int64
    public let deletedAtMs: Int64?

    enum CodingKeys: String, CodingKey {
        case id
        case enclosureURL = "enclosure_url"
        case rssFeedURL = "rss_feed_url"
        case episodeTitle = "episode_title"
        case showTitle = "show_title"
        case artworkURL = "artwork_url"
        case startMs = "start_ms"
        case endMs = "end_ms"
        case quoteText = "quote_text"
        case translationText = "translation_text"
        case note
        case source
        case createdAtMs = "created_at_ms"
        case updatedAtMs = "updated_at_ms"
        case deletedAtMs = "deleted_at_ms"
    }

    public init(
        id: String,
        enclosureURL: String,
        rssFeedURL: String?,
        episodeTitle: String,
        showTitle: String,
        artworkURL: String?,
        startMs: Int64,
        endMs: Int64,
        quoteText: String,
        translationText: String?,
        note: String?,
        source: String,
        createdAtMs: Int64,
        updatedAtMs: Int64,
        deletedAtMs: Int64?
    ) {
        self.id = id
        self.enclosureURL = enclosureURL
        self.rssFeedURL = rssFeedURL
        self.episodeTitle = episodeTitle
        self.showTitle = showTitle
        self.artworkURL = artworkURL
        self.startMs = startMs
        self.endMs = endMs
        self.quoteText = quoteText
        self.translationText = translationText
        self.note = note
        self.source = source
        self.createdAtMs = createdAtMs
        self.updatedAtMs = updatedAtMs
        self.deletedAtMs = deletedAtMs
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        enclosureURL = try values.decode(String.self, forKey: .enclosureURL)
        rssFeedURL = try values.decodeIfPresent(String.self, forKey: .rssFeedURL)
        episodeTitle = try values.decode(String.self, forKey: .episodeTitle)
        showTitle = try values.decode(String.self, forKey: .showTitle)
        artworkURL = try values.decodeIfPresent(String.self, forKey: .artworkURL)
        startMs = try values.decode(Int64.self, forKey: .startMs)
        endMs = try values.decode(Int64.self, forKey: .endMs)
        quoteText = try values.decode(String.self, forKey: .quoteText)
        translationText = try values.decodeIfPresent(String.self, forKey: .translationText)
        note = try values.decodeIfPresent(String.self, forKey: .note)
        source = try values.decode(String.self, forKey: .source)
        createdAtMs = try values.decode(Int64.self, forKey: .createdAtMs)
        updatedAtMs = try values.decode(Int64.self, forKey: .updatedAtMs)
        deletedAtMs = try values.decodeIfPresent(Int64.self, forKey: .deletedAtMs)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(enclosureURL, forKey: .enclosureURL)
        if let rssFeedURL {
            try container.encode(rssFeedURL, forKey: .rssFeedURL)
        } else {
            try container.encodeNil(forKey: .rssFeedURL)
        }
        try container.encode(episodeTitle, forKey: .episodeTitle)
        try container.encode(showTitle, forKey: .showTitle)
        if let artworkURL {
            try container.encode(artworkURL, forKey: .artworkURL)
        } else {
            try container.encodeNil(forKey: .artworkURL)
        }
        try container.encode(startMs, forKey: .startMs)
        try container.encode(endMs, forKey: .endMs)
        try container.encode(quoteText, forKey: .quoteText)
        if let translationText {
            try container.encode(translationText, forKey: .translationText)
        } else {
            try container.encodeNil(forKey: .translationText)
        }
        if let note {
            try container.encode(note, forKey: .note)
        } else {
            try container.encodeNil(forKey: .note)
        }
        try container.encode(source, forKey: .source)
        try container.encode(createdAtMs, forKey: .createdAtMs)
        try container.encode(updatedAtMs, forKey: .updatedAtMs)
        if let deletedAtMs {
            try container.encode(deletedAtMs, forKey: .deletedAtMs)
        } else {
            try container.encodeNil(forKey: .deletedAtMs)
        }
    }
}

/// A server moment: the upsert shape plus its server sequence number.
public struct V2MomentDTO: Codable, Equatable, Sendable {
    public let id: String
    public let enclosureURL: String
    public let rssFeedURL: String?
    public let episodeTitle: String
    public let showTitle: String
    public let artworkURL: String?
    public let startMs: Int64
    public let endMs: Int64
    public let quoteText: String
    public let translationText: String?
    public let note: String?
    public let source: String
    public let createdAtMs: Int64
    public let updatedAtMs: Int64
    public let deletedAtMs: Int64?
    public let serverSeq: Int64

    enum CodingKeys: String, CodingKey {
        case id
        case enclosureURL = "enclosure_url"
        case rssFeedURL = "rss_feed_url"
        case episodeTitle = "episode_title"
        case showTitle = "show_title"
        case artworkURL = "artwork_url"
        case startMs = "start_ms"
        case endMs = "end_ms"
        case quoteText = "quote_text"
        case translationText = "translation_text"
        case note
        case source
        case createdAtMs = "created_at_ms"
        case updatedAtMs = "updated_at_ms"
        case deletedAtMs = "deleted_at_ms"
        case serverSeq = "server_seq"
    }

    public init(
        id: String,
        enclosureURL: String,
        rssFeedURL: String?,
        episodeTitle: String,
        showTitle: String,
        artworkURL: String?,
        startMs: Int64,
        endMs: Int64,
        quoteText: String,
        translationText: String?,
        note: String?,
        source: String,
        createdAtMs: Int64,
        updatedAtMs: Int64,
        deletedAtMs: Int64?,
        serverSeq: Int64 = 0
    ) {
        self.id = id
        self.enclosureURL = enclosureURL
        self.rssFeedURL = rssFeedURL
        self.episodeTitle = episodeTitle
        self.showTitle = showTitle
        self.artworkURL = artworkURL
        self.startMs = startMs
        self.endMs = endMs
        self.quoteText = quoteText
        self.translationText = translationText
        self.note = note
        self.source = source
        self.createdAtMs = createdAtMs
        self.updatedAtMs = updatedAtMs
        self.deletedAtMs = deletedAtMs
        self.serverSeq = serverSeq
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        enclosureURL = try values.decode(String.self, forKey: .enclosureURL)
        rssFeedURL = try values.decodeIfPresent(String.self, forKey: .rssFeedURL)
        episodeTitle = try values.decode(String.self, forKey: .episodeTitle)
        showTitle = try values.decode(String.self, forKey: .showTitle)
        artworkURL = try values.decodeIfPresent(String.self, forKey: .artworkURL)
        startMs = try values.decode(Int64.self, forKey: .startMs)
        endMs = try values.decode(Int64.self, forKey: .endMs)
        quoteText = try values.decode(String.self, forKey: .quoteText)
        translationText = try values.decodeIfPresent(String.self, forKey: .translationText)
        note = try values.decodeIfPresent(String.self, forKey: .note)
        source = try values.decode(String.self, forKey: .source)
        createdAtMs = try values.decode(Int64.self, forKey: .createdAtMs)
        updatedAtMs = try values.decode(Int64.self, forKey: .updatedAtMs)
        deletedAtMs = try values.decodeIfPresent(Int64.self, forKey: .deletedAtMs)
        serverSeq = try values.decodeIfPresent(Int64.self, forKey: .serverSeq) ?? 0
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(enclosureURL, forKey: .enclosureURL)
        if let rssFeedURL {
            try container.encode(rssFeedURL, forKey: .rssFeedURL)
        } else {
            try container.encodeNil(forKey: .rssFeedURL)
        }
        try container.encode(episodeTitle, forKey: .episodeTitle)
        try container.encode(showTitle, forKey: .showTitle)
        if let artworkURL {
            try container.encode(artworkURL, forKey: .artworkURL)
        } else {
            try container.encodeNil(forKey: .artworkURL)
        }
        try container.encode(startMs, forKey: .startMs)
        try container.encode(endMs, forKey: .endMs)
        try container.encode(quoteText, forKey: .quoteText)
        if let translationText {
            try container.encode(translationText, forKey: .translationText)
        } else {
            try container.encodeNil(forKey: .translationText)
        }
        if let note {
            try container.encode(note, forKey: .note)
        } else {
            try container.encodeNil(forKey: .note)
        }
        try container.encode(source, forKey: .source)
        try container.encode(createdAtMs, forKey: .createdAtMs)
        try container.encode(updatedAtMs, forKey: .updatedAtMs)
        if let deletedAtMs {
            try container.encode(deletedAtMs, forKey: .deletedAtMs)
        } else {
            try container.encodeNil(forKey: .deletedAtMs)
        }
        try container.encode(serverSeq, forKey: .serverSeq)
    }
}

public enum V2MomentAckStatus: String, Codable, Equatable, Sendable {
    case applied
    case conflictServerWon = "conflict_server_won"
    case rejected
}

public struct V2MomentAck: Codable, Equatable, Sendable {
    public let id: String
    public let status: V2MomentAckStatus
    public let serverSeq: Int64?
    public let authoritative: V2MomentDTO?
    public let code: String?
    public let message: String?

    enum CodingKeys: String, CodingKey {
        case id, status, authoritative, code, message
        case serverSeq = "server_seq"
    }

    public init(
        id: String,
        status: V2MomentAckStatus,
        serverSeq: Int64? = nil,
        authoritative: V2MomentDTO? = nil,
        code: String? = nil,
        message: String? = nil
    ) {
        self.id = id
        self.status = status
        self.serverSeq = serverSeq
        self.authoritative = authoritative
        self.code = code
        self.message = message
    }
}

public struct V2MomentSyncResponse: Codable, Equatable, Sendable {
    public let serverTimeMs: Int64
    public let acks: [V2MomentAck]
    public let nextCursor: Int
    public let hasMore: Bool
    public let changes: [V2MomentDTO]

    enum CodingKeys: String, CodingKey {
        case acks, changes
        case serverTimeMs = "server_time_ms"
        case nextCursor = "next_cursor"
        case hasMore = "has_more"
    }

    public init(
        serverTimeMs: Int64,
        acks: [V2MomentAck],
        nextCursor: Int,
        hasMore: Bool,
        changes: [V2MomentDTO]
    ) {
        self.serverTimeMs = serverTimeMs
        self.acks = acks
        self.nextCursor = nextCursor
        self.hasMore = hasMore
        self.changes = changes
    }
}

public struct V2MomentSyncRequest: Encodable, Equatable, Sendable {
    public let cursor: Int
    public let upserts: [V2MomentUpsert]

    public init(cursor: Int, upserts: [V2MomentUpsert]) {
        self.cursor = cursor
        self.upserts = upserts
    }
}

public extension MomentRow {
    /// Wire shape for an upload batch.
    var syncUpsert: V2MomentUpsert {
        V2MomentUpsert(
            id: id,
            enclosureURL: enclosureUrl,
            rssFeedURL: rssFeedUrl,
            episodeTitle: episodeTitle,
            showTitle: showTitle,
            artworkURL: artworkUrl,
            startMs: startMilliseconds,
            endMs: endMilliseconds,
            quoteText: quoteText,
            translationText: translationText,
            note: note,
            source: source,
            createdAtMs: createdAt,
            updatedAtMs: updatedAt,
            deletedAtMs: deletedAt
        )
    }
}
