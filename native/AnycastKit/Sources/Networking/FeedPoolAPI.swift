import Foundation

// MARK: - Shared feed pool preview / public episodes contract

/// One episode returned by the shared feed catalog endpoints.
public struct FeedPoolEpisode: Codable, Equatable, Sendable {
    public var guid: String?
    public var enclosureUrl: String
    public var title: String
    public var description: String
    public var durationMs: Int64?
    public var pubDateMs: Int64?
    public var imageUrl: String?

    enum CodingKeys: String, CodingKey {
        case guid
        case enclosureUrl = "enclosure_url"
        case title
        case description
        case durationMs = "duration_ms"
        case pubDateMs = "pub_date_ms"
        case imageUrl = "image_url"
    }

    public init(
        guid: String? = nil,
        enclosureUrl: String,
        title: String,
        description: String,
        durationMs: Int64? = nil,
        pubDateMs: Int64? = nil,
        imageUrl: String? = nil
    ) {
        self.guid = guid
        self.enclosureUrl = enclosureUrl
        self.title = title
        self.description = description
        self.durationMs = durationMs
        self.pubDateMs = pubDateMs
        self.imageUrl = imageUrl
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guard values.contains(.guid) else {
            throw DecodingError.keyNotFound(
                CodingKeys.guid,
                .init(codingPath: decoder.codingPath, debugDescription: "guid key is required")
            )
        }
        guid = try values.decodeNil(forKey: .guid) ? nil : values.decode(String.self, forKey: .guid)
        enclosureUrl = try values.decode(String.self, forKey: .enclosureUrl)
        guard !enclosureUrl.isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .enclosureUrl, in: values,
                debugDescription: "enclosure_url must not be empty"
            )
        }
        title = try values.decode(String.self, forKey: .title)
        description = try values.decode(String.self, forKey: .description)
        guard values.contains(.durationMs) else {
            throw DecodingError.keyNotFound(
                CodingKeys.durationMs,
                .init(codingPath: decoder.codingPath, debugDescription: "duration_ms key is required")
            )
        }
        durationMs = try values.decodeNil(forKey: .durationMs)
            ? nil
            : values.decode(Int64.self, forKey: .durationMs)
        guard values.contains(.pubDateMs) else {
            throw DecodingError.keyNotFound(
                CodingKeys.pubDateMs,
                .init(codingPath: decoder.codingPath, debugDescription: "pub_date_ms key is required")
            )
        }
        pubDateMs = try values.decodeNil(forKey: .pubDateMs)
            ? nil
            : values.decode(Int64.self, forKey: .pubDateMs)
        guard values.contains(.imageUrl) else {
            throw DecodingError.keyNotFound(
                CodingKeys.imageUrl,
                .init(codingPath: decoder.codingPath, debugDescription: "image_url key is required")
            )
        }
        imageUrl = try values.decodeNil(forKey: .imageUrl)
            ? nil
            : values.decode(String.self, forKey: .imageUrl)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        if let guid {
            try container.encode(guid, forKey: .guid)
        } else {
            try container.encodeNil(forKey: .guid)
        }
        try container.encode(enclosureUrl, forKey: .enclosureUrl)
        try container.encode(title, forKey: .title)
        try container.encode(description, forKey: .description)
        if let durationMs {
            try container.encode(durationMs, forKey: .durationMs)
        } else {
            try container.encodeNil(forKey: .durationMs)
        }
        if let pubDateMs {
            try container.encode(pubDateMs, forKey: .pubDateMs)
        } else {
            try container.encodeNil(forKey: .pubDateMs)
        }
        if let imageUrl {
            try container.encode(imageUrl, forKey: .imageUrl)
        } else {
            try container.encodeNil(forKey: .imageUrl)
        }
    }
}

public enum FeedPoolPreviewStatus: String, Equatable, Sendable {
    case ok
    case pending
    case unreachable
    case notAFeed = "not_a_feed"
    case blocked
    case limited
}

/// One per-URL answer in a preview response.
public struct FeedPoolPreviewAnswer: Codable, Equatable, Sendable {
    public var url: String
    public var status: FeedPoolPreviewStatus
    public var feedId: String?
    public var identityMode: FeedSyncIdentityMode?
    public var channel: FeedSyncChannel?
    public var newestEpisode: FeedPoolEpisode?
    public var historyComplete: Bool?
    public var syncCursor: String?

    enum CodingKeys: String, CodingKey {
        case url, status, channel
        case feedId = "feed_id"
        case identityMode = "identity_mode"
        case newestEpisode = "newest_episode"
        case historyComplete = "history_complete"
        case syncCursor = "sync_cursor"
    }

    public init(
        url: String,
        status: FeedPoolPreviewStatus,
        feedId: String? = nil,
        identityMode: FeedSyncIdentityMode? = nil,
        channel: FeedSyncChannel? = nil,
        newestEpisode: FeedPoolEpisode? = nil,
        historyComplete: Bool? = nil,
        syncCursor: String? = nil
    ) {
        self.url = url
        self.status = status
        self.feedId = feedId
        self.identityMode = identityMode
        self.channel = channel
        self.newestEpisode = newestEpisode
        self.historyComplete = historyComplete
        self.syncCursor = syncCursor
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        url = try values.decode(String.self, forKey: .url)
        guard !url.isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .url, in: values,
                debugDescription: "url must not be empty"
            )
        }
        let rawStatus = try values.decode(String.self, forKey: .status)
        guard let decodedStatus = FeedPoolPreviewStatus(rawValue: rawStatus) else {
            throw DecodingError.dataCorruptedError(
                forKey: .status, in: values,
                debugDescription: "unknown preview status"
            )
        }
        status = decodedStatus
        guard decodedStatus == .ok else {
            feedId = nil
            identityMode = nil
            channel = nil
            newestEpisode = nil
            historyComplete = nil
            syncCursor = nil
            return
        }
        feedId = try values.decode(String.self, forKey: .feedId)
        guard let feedId, !feedId.isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .feedId, in: values,
                debugDescription: "feed_id must not be empty"
            )
        }
        identityMode = try values.decode(FeedSyncIdentityMode.self, forKey: .identityMode)
        channel = try values.decode(FeedSyncChannel.self, forKey: .channel)
        guard values.contains(.newestEpisode) else {
            throw DecodingError.keyNotFound(
                CodingKeys.newestEpisode,
                .init(codingPath: decoder.codingPath, debugDescription: "newest_episode key is required")
            )
        }
        newestEpisode = try values.decodeNil(forKey: .newestEpisode)
            ? nil
            : values.decode(FeedPoolEpisode.self, forKey: .newestEpisode)
        historyComplete = try values.decode(Bool.self, forKey: .historyComplete)
        syncCursor = try values.decode(String.self, forKey: .syncCursor)
        guard let syncCursor, !syncCursor.isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .syncCursor, in: values,
                debugDescription: "sync_cursor must not be empty"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(url, forKey: .url)
        try container.encode(status.rawValue, forKey: .status)
        guard status == .ok else { return }
        try container.encode(feedId, forKey: .feedId)
        try container.encode(identityMode, forKey: .identityMode)
        try container.encode(channel, forKey: .channel)
        if let newestEpisode {
            try container.encode(newestEpisode, forKey: .newestEpisode)
        } else {
            try container.encodeNil(forKey: .newestEpisode)
        }
        try container.encode(historyComplete, forKey: .historyComplete)
        try container.encode(syncCursor, forKey: .syncCursor)
    }
}

public enum FeedPoolResponseStatus: String, Equatable, Sendable {
    case ok
}

/// Response of `POST /api/v2/feeds/preview`.
public struct FeedPoolPreviewResponse: Codable, Equatable, Sendable {
    public var status: FeedPoolResponseStatus
    public var feeds: [FeedPoolPreviewAnswer]?

    enum CodingKeys: String, CodingKey {
        case status, feeds
    }

    public init(
        status: FeedPoolResponseStatus,
        feeds: [FeedPoolPreviewAnswer]? = nil
    ) {
        self.status = status
        self.feeds = feeds
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let rawStatus = try values.decode(String.self, forKey: .status)
        guard let decodedStatus = FeedPoolResponseStatus(rawValue: rawStatus) else {
            throw DecodingError.dataCorruptedError(
                forKey: .status, in: values,
                debugDescription: "unknown preview response status"
            )
        }
        status = decodedStatus
        switch decodedStatus {
        case .ok:
            feeds = try values.decode([FeedPoolPreviewAnswer].self, forKey: .feeds)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(status.rawValue, forKey: .status)
        switch status {
        case .ok:
            try container.encode(feeds ?? [], forKey: .feeds)
        }
    }
}

/// Response of `GET /api/v2/feeds/{feed_id}/episodes`.
public struct FeedPoolEpisodesResponse: Codable, Equatable, Sendable {
    public var status: FeedPoolResponseStatus
    public var episodes: [FeedPoolEpisode]?
    public var nextCursor: String?
    public var historyComplete: Bool?

    enum CodingKeys: String, CodingKey {
        case status, episodes
        case nextCursor = "next_cursor"
        case historyComplete = "history_complete"
    }

    public init(
        status: FeedPoolResponseStatus,
        episodes: [FeedPoolEpisode]? = nil,
        nextCursor: String? = nil,
        historyComplete: Bool? = nil
    ) {
        self.status = status
        self.episodes = episodes
        self.nextCursor = nextCursor
        self.historyComplete = historyComplete
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let rawStatus = try values.decode(String.self, forKey: .status)
        guard let decodedStatus = FeedPoolResponseStatus(rawValue: rawStatus) else {
            throw DecodingError.dataCorruptedError(
                forKey: .status, in: values,
                debugDescription: "unknown episodes response status"
            )
        }
        status = decodedStatus
        switch decodedStatus {
        case .ok:
            episodes = try values.decode([FeedPoolEpisode].self, forKey: .episodes)
            guard values.contains(.nextCursor) else {
                throw DecodingError.keyNotFound(
                    CodingKeys.nextCursor,
                    .init(codingPath: decoder.codingPath, debugDescription: "next_cursor key is required")
                )
            }
            if try values.decodeNil(forKey: .nextCursor) {
                nextCursor = nil
            } else {
                let cursor = try values.decode(String.self, forKey: .nextCursor)
                guard !cursor.isEmpty else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .nextCursor, in: values,
                        debugDescription: "next_cursor must not be empty"
                    )
                }
                nextCursor = cursor
            }
            historyComplete = try values.decode(Bool.self, forKey: .historyComplete)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(status.rawValue, forKey: .status)
        switch status {
        case .ok:
            try container.encode(episodes ?? [], forKey: .episodes)
            if let nextCursor {
                try container.encode(nextCursor, forKey: .nextCursor)
            } else {
                try container.encodeNil(forKey: .nextCursor)
            }
            try container.encode(historyComplete ?? true, forKey: .historyComplete)
        }
    }
}

public extension FeedPoolPreviewResponse {
    typealias Status = FeedPoolResponseStatus
}

public extension FeedPoolEpisodesResponse {
    typealias Status = FeedPoolResponseStatus
}

public typealias FeedPoolEpisodePageResponse = FeedPoolEpisodesResponse
public typealias FeedPoolPreviewFeedStatus = FeedPoolPreviewStatus

public enum FeedPoolEpisodesOrder: String, Equatable, Sendable {
    case newest
    case oldest
}

// MARK: - APIClient feed pool endpoints

extension APIClient {

    /// Encodes the exact wire body for `POST /api/v2/feeds/preview`.
    public static func encodeFeedPoolPreviewRequest(urls: [String]) throws -> Data {
        struct Body: Encodable { let urls: [String] }
        return try JSONEncoder().encode(Body(urls: urls))
    }

    /// POST /api/v2/feeds/preview with one transport attempt and a 10 s
    /// timeout. Credentials are pinned to the captured UID/generation when a
    /// pinned provider is installed; signed-out callers never hit the wire.
    public func previewFeedsV2(
        expectedUID: String,
        expectedGeneration: UInt64,
        urls: [String]
    ) async throws -> FeedPoolPreviewResponse {
        let body = try Self.encodeFeedPoolPreviewRequest(urls: urls)
        let url = v2Host.appendingPathComponent("api/v2/feeds/preview")
        let token: String
        if let pinnedTokenProvider {
            do {
                guard let value = try await pinnedTokenProvider(
                    expectedUID, expectedGeneration, false
                ) else {
                    return try Self.feedPreviewResponse(
                        from: Self.syntheticUnauthorizedResponse()
                    )
                }
                token = value
            } catch let error as APIError where error == .uidMismatch {
                throw error
            } catch {
                throw APIError.credentialUnavailable
            }
        } else {
            do {
                guard let value = try await tokenProvider() else {
                    return try Self.feedPreviewResponse(
                        from: Self.syntheticUnauthorizedResponse()
                    )
                }
                token = value
            } catch {
                throw APIError.credentialUnavailable
            }
        }
        let request = HTTPClient.Request(
            url: url,
            method: .POST,
            headers: [
                "Authorization": "Bearer \(token)",
                "Content-Type": "application/json",
            ],
            body: body,
            timeout: 10
        )
        // Strictly one POST: a 401 is surfaced as an error and never triggers
        // a token refresh + second preview request.
        let response = try await client.send(request, maxAttempts: 1)
        return try Self.feedPreviewResponse(from: response)
    }

    /// POST /api/v2/feeds/preview without any Authorization header. Public
    /// previews do not require an account, token, or synthetic UID.
    public func previewFeedsPublicV2(urls: [String]) async throws -> FeedPoolPreviewResponse {
        let body = try Self.encodeFeedPoolPreviewRequest(urls: urls)
        let url = v2Host.appendingPathComponent("api/v2/feeds/preview")
        let request = HTTPClient.Request(
            url: url,
            method: .POST,
            headers: ["Content-Type": "application/json"],
            body: body,
            timeout: 10
        )
        let response = try await client.send(request, maxAttempts: 1)
        return try Self.feedPreviewResponse(from: response)
    }

    /// Public preview that uses pinned credentials when available and falls
    /// back to the anonymous route (no Authorization) when signed out or no
    /// token can be obtained. UID mismatches propagate to cancel stale work.
    public func previewFeedsOptionalAuthV2(
        expectedUID: String?,
        expectedGeneration: UInt64,
        urls: [String]
    ) async throws -> FeedPoolPreviewResponse {
        let body = try Self.encodeFeedPoolPreviewRequest(urls: urls)
        let url = v2Host.appendingPathComponent("api/v2/feeds/preview")
        let token = try await v2TokenForPublicRequest(
            expectedUID: expectedUID,
            expectedGeneration: expectedGeneration
        )
        var headers = ["Content-Type": "application/json"]
        if let token, !token.isEmpty {
            headers["Authorization"] = "Bearer \(token)"
        }
        let request = HTTPClient.Request(
            url: url,
            method: .POST,
            headers: headers,
            body: body,
            timeout: 10
        )
        let response = try await client.send(request, maxAttempts: 1)
        return try Self.feedPreviewResponse(from: response)
    }

    private static func syntheticUnauthorizedResponse() -> HTTPClient.Response {
        HTTPClient.Response(
            status: 401,
            body: Data(#"{"error":{"code":"UNAUTHORIZED","message":"Authentication required","retryable":false}}"#.utf8)
        )
    }

    private static func feedPreviewResponse(
        from response: HTTPClient.Response
    ) throws -> FeedPoolPreviewResponse {
        guard response.status == 200 else {
            throw decodeV2Error(from: response)
        }
        do {
            return try JSONDecoder().decode(FeedPoolPreviewResponse.self, from: response.body)
        } catch {
            throw APIError.invalidJSON
        }
    }

    public func previewFeedsV2(
        expectedUID: String,
        urls: [String]
    ) async throws -> FeedPoolPreviewResponse {
        try await previewFeedsV2(
            expectedUID: expectedUID,
            expectedGeneration: pinnedGenerationProvider?() ?? 0,
            urls: urls
        )
    }

    public func previewFeedsV2(urls: [String]) async throws -> FeedPoolPreviewResponse {
        try await previewFeeds(
            expectedUID: "",
            expectedGeneration: pinnedGenerationProvider?() ?? 0,
            urls: urls
        )
    }

    public func previewFeeds(
        expectedUID: String,
        expectedGeneration: UInt64 = 0,
        urls: [String]
    ) async throws -> FeedPoolPreviewResponse {
        try await previewFeedsV2(
            expectedUID: expectedUID,
            expectedGeneration: expectedGeneration,
            urls: urls
        )
    }

    public func previewFeeds(urls: [String]) async throws -> FeedPoolPreviewResponse {
        try await previewFeedsV2(urls: urls)
    }

    /// GET /api/v2/feeds/{feed_id}/episodes without any Authorization
    /// header or `limit` query. Only `order=oldest` and `cursor` are ever
    /// added; a single transport attempt with a 10 s timeout.
    public func feedEpisodesV2(
        feedId: String,
        order: FeedPoolEpisodesOrder = .newest,
        cursor: String? = nil
    ) async throws -> FeedPoolEpisodesResponse {
        guard !feedId.isEmpty,
              let encodedId = feedId.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              var components = URLComponents(
                  url: v2Host.appendingPathComponent("api/v2/feeds/\(encodedId)/episodes"),
                  resolvingAgainstBaseURL: false
              )
        else { throw APIError.invalidRequestURL }
        var query: [URLQueryItem] = []
        if order == .oldest {
            query.append(URLQueryItem(name: "order", value: "oldest"))
        }
        if let cursor {
            query.append(URLQueryItem(name: "cursor", value: cursor))
        }
        if !query.isEmpty {
            components.queryItems = query
        }
        guard let url = components.url else { throw APIError.invalidRequestURL }
        let request = HTTPClient.Request(
            url: url,
            method: .GET,
            headers: [:],
            body: nil,
            timeout: 10
        )
        let response: HTTPClient.Response
        do {
            response = try await client.send(request, maxAttempts: 1)
        } catch let error as HTTPClient.ClientError {
            throw error
        }
        guard response.status == 200 else {
            throw Self.decodeV2Error(from: response)
        }
        do {
            return try JSONDecoder().decode(FeedPoolEpisodesResponse.self, from: response.body)
        } catch {
            throw APIError.invalidJSON
        }
    }

    public func feedEpisodesV2(
        feedId: String,
        order: String,
        cursor: String? = nil
    ) async throws -> FeedPoolEpisodesResponse {
        guard let parsed = FeedPoolEpisodesOrder(rawValue: order) else {
            throw APIError.invalidRequestURL
        }
        return try await feedEpisodesV2(feedId: feedId, order: parsed, cursor: cursor)
    }

    public func fetchFeedEpisodesV2(
        feedId: String,
        order: FeedPoolEpisodesOrder = .newest,
        cursor: String? = nil
    ) async throws -> FeedPoolEpisodesResponse {
        try await feedEpisodesV2(feedId: feedId, order: order, cursor: cursor)
    }

    public func getFeedEpisodesV2(
        feedId: String,
        order: FeedPoolEpisodesOrder = .newest,
        cursor: String? = nil
    ) async throws -> FeedPoolEpisodesResponse {
        try await feedEpisodesV2(feedId: feedId, order: order, cursor: cursor)
    }

    public func feedEpisodes(
        feedId: String,
        order: FeedPoolEpisodesOrder = .newest,
        cursor: String? = nil
    ) async throws -> FeedPoolEpisodesResponse {
        try await feedEpisodesV2(feedId: feedId, order: order, cursor: cursor)
    }

    public func episodesV2(
        feedId: String,
        order: FeedPoolEpisodesOrder = .newest,
        cursor: String? = nil
    ) async throws -> FeedPoolEpisodesResponse {
        try await feedEpisodesV2(feedId: feedId, order: order, cursor: cursor)
    }

    public func episodesV2(
        feedId: String,
        order: String,
        cursor: String? = nil
    ) async throws -> FeedPoolEpisodesResponse {
        try await feedEpisodesV2(feedId: feedId, order: order, cursor: cursor)
    }
}

public typealias FeedPoolPreviewFeed = FeedPoolPreviewAnswer
public typealias FeedPoolPreviewEpisode = FeedPoolEpisode
public typealias FeedPoolEpisodePage = FeedPoolEpisodesResponse
public typealias FeedPoolPreview = FeedPoolPreviewResponse
public typealias FeedPoolEpisodes = FeedPoolEpisodesResponse
