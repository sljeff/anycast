import Foundation

// MARK: - POST /api/v2/feeds/sync

/// One feed entry in a feed sync request. `sync_cursor` and
/// `since_pub_date_ms` are encoded as explicit `null` when absent.
public struct FeedSyncRequestFeed: Codable, Equatable, Sendable {
    public var url: String
    public var syncCursor: String?
    public var sincePubDateMs: Int64?

    enum CodingKeys: String, CodingKey {
        case url
        case syncCursor = "sync_cursor"
        case sincePubDateMs = "since_pub_date_ms"
    }

    public init(url: String, syncCursor: String? = nil, sincePubDateMs: Int64? = nil) {
        self.url = url
        self.syncCursor = syncCursor
        self.sincePubDateMs = sincePubDateMs
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        url = try values.decode(String.self, forKey: .url)
        syncCursor = try values.decodeIfPresent(String.self, forKey: .syncCursor)
        sincePubDateMs = try values.decodeIfPresent(Int64.self, forKey: .sincePubDateMs)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(url, forKey: .url)
        if let syncCursor {
            try container.encode(syncCursor, forKey: .syncCursor)
        } else {
            try container.encodeNil(forKey: .syncCursor)
        }
        if let sincePubDateMs {
            try container.encode(sincePubDateMs, forKey: .sincePubDateMs)
        } else {
            try container.encodeNil(forKey: .sincePubDateMs)
        }
    }
}

public struct FeedSyncRequest: Codable, Equatable, Sendable {
    /// The server accepts at most this many feeds in one POST body. Larger
    /// local libraries are sliced into sequential requests.
    public static let maxFeedsPerRequest = 500

    public var appVersion: String
    public var feeds: [FeedSyncRequestFeed]

    enum CodingKeys: String, CodingKey {
        case appVersion = "app_version"
        case feeds
    }

    public init(appVersion: String, feeds: [FeedSyncRequestFeed]) {
        self.appVersion = appVersion
        self.feeds = feeds
    }

    /// `MARKETING_VERSION` from the running app bundle.
    public static var currentAppVersion: String {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "2.0.0"
    }

    /// Builds request entries for the supplied subscriptions, attaching each
    /// feed's stored cursor (if any) and newest known episode time.
    public static func feeds(
        subscriptions: [SubscriptionRow],
        syncStates: [FeedSyncStateRow]
    ) -> [FeedSyncRequestFeed] {
        var cursorByURL: [String: String] = [:]
        for state in syncStates {
            cursorByURL[state.rssFeedUrl] = state.syncCursor
        }
        return subscriptions.compactMap { subscription in
            guard let url = subscription.rssFeedUrl, !url.isEmpty else { return nil }
            return FeedSyncRequestFeed(
                url: url,
                syncCursor: cursorByURL[url],
                sincePubDateMs: subscription.lastUpdated
            )
        }
    }
}

/// Raw picked channel fields from the server feed pool.
public struct FeedSyncChannel: Codable, Equatable, Sendable {
    public var title: String?
    public var description: String?
    public var imageUrl: String?
    public var link: String?
    public var categories: [String]
    public var author: String?
    public var email: String?

    enum CodingKeys: String, CodingKey {
        case title, description, link, categories, author, email
        case imageUrl = "image_url"
    }

    public init(
        title: String? = nil,
        description: String? = nil,
        imageUrl: String? = nil,
        link: String? = nil,
        categories: [String] = [],
        author: String? = nil,
        email: String? = nil
    ) {
        self.title = title
        self.description = description
        self.imageUrl = imageUrl
        self.link = link
        self.categories = categories
        self.author = author
        self.email = email
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        // The wire contract requires all seven channel fields. The six string
        // fields are non-null strings (empty string is valid); explicit null
        // or a missing key fails decoding rather than clearing metadata.
        title = try values.decode(String.self, forKey: .title)
        description = try values.decode(String.self, forKey: .description)
        imageUrl = try values.decode(String.self, forKey: .imageUrl)
        link = try values.decode(String.self, forKey: .link)
        categories = try values.decode([String].self, forKey: .categories)
        author = try values.decode(String.self, forKey: .author)
        email = try values.decode(String.self, forKey: .email)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encodeIfPresent(title, forKey: .title)
        try container.encodeIfPresent(description, forKey: .description)
        try container.encodeIfPresent(imageUrl, forKey: .imageUrl)
        try container.encodeIfPresent(link, forKey: .link)
        try container.encode(categories, forKey: .categories)
        try container.encodeIfPresent(author, forKey: .author)
        try container.encodeIfPresent(email, forKey: .email)
    }
}

/// Raw picked episode fields from the server feed pool.
public struct FeedSyncEpisode: Codable, Equatable, Sendable {
    public var id: Int64
    public var guid: String?
    public var enclosureUrl: String
    public var title: String
    public var description: String
    public var durationMs: Int64?
    public var pubDateMs: Int64?
    public var firstSeenMs: Int64
    public var imageUrl: String?

    enum CodingKeys: String, CodingKey {
        case id, guid, title, description
        case enclosureUrl = "enclosure_url"
        case durationMs = "duration_ms"
        case pubDateMs = "pub_date_ms"
        case firstSeenMs = "first_seen_ms"
        case imageUrl = "image_url"
    }

    public init(
        id: Int64,
        guid: String? = nil,
        enclosureUrl: String,
        title: String,
        description: String,
        durationMs: Int64? = nil,
        pubDateMs: Int64? = nil,
        firstSeenMs: Int64,
        imageUrl: String? = nil
    ) {
        self.id = id
        self.guid = guid
        self.enclosureUrl = enclosureUrl
        self.title = title
        self.description = description
        self.durationMs = durationMs
        self.pubDateMs = pubDateMs
        self.firstSeenMs = firstSeenMs
        self.imageUrl = imageUrl
    }
}

/// How episode identity is deduplicated for an updated feed.
public enum FeedSyncIdentityMode: String, Codable, Equatable, Sendable {
    case guid
    case enclosure
}

/// Why the server deferred a feed instead of returning an update.
public enum FeedSyncDeferredReason: String, Codable, Equatable, Sendable {
    case capacity
    case pageBudget = "page_budget"
}

public enum FeedSyncAnswer: Equatable, Sendable {
    case unchanged(url: String)
    case updated(
        url: String,
        feedId: String,
        identityMode: FeedSyncIdentityMode,
        channel: FeedSyncChannel,
        episodes: [FeedSyncEpisode],
        syncCursor: String?,
        hasMore: Bool
    )
    case deferred(url: String, reason: FeedSyncDeferredReason?)
    case pending(url: String)
    case directOnly(url: String, reason: String?)
    case invalid(url: String)

    public var url: String {
        switch self {
        case let .unchanged(url),
             let .updated(url, _, _, _, _, _, _),
             let .deferred(url, _),
             let .pending(url),
             let .directOnly(url, _),
             let .invalid(url):
            return url
        }
    }
}

extension FeedSyncAnswer: Codable {
    private enum CodingKeys: String, CodingKey {
        case url, status, reason, episodes
        case feedId = "feed_id"
        case identityMode = "identity_mode"
        case syncCursor = "sync_cursor"
        case hasMore = "has_more"
        case channel
    }

    private enum Status: String, Codable {
        case unchanged, updated, deferred, pending
        case directOnly = "direct_only"
        case invalid
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let status = try values.decode(Status.self, forKey: .status)
        let url = try values.decode(String.self, forKey: .url)
        switch status {
        case .unchanged:
            self = .unchanged(url: url)

        case .updated:
            let feedId = try values.decode(String.self, forKey: .feedId)
            let identityMode = try values.decode(FeedSyncIdentityMode.self, forKey: .identityMode)
            let channel = try values.decode(FeedSyncChannel.self, forKey: .channel)
            // `episodes` must be explicitly present and non-null on an
            // updated answer: defaulting it to [] would persist a cursor and
            // permanently skip the omitted episodes.
            let episodes = try values.decode([FeedSyncEpisode].self, forKey: .episodes)
            guard values.contains(.syncCursor) else {
                throw DecodingError.keyNotFound(
                    CodingKeys.syncCursor,
                    .init(codingPath: values.codingPath, debugDescription: "sync_cursor is required")
                )
            }
            let syncCursor = try values.decodeIfPresent(String.self, forKey: .syncCursor)
            let hasMore = try values.decode(Bool.self, forKey: .hasMore)
            self = .updated(
                url: url,
                feedId: feedId,
                identityMode: identityMode,
                channel: channel,
                episodes: episodes,
                syncCursor: syncCursor,
                hasMore: hasMore
            )

        case .deferred:
            let reason = try values.decodeIfPresent(FeedSyncDeferredReason.self, forKey: .reason)
            self = .deferred(url: url, reason: reason)

        case .pending:
            self = .pending(url: url)

        case .directOnly:
            let reason = try values.decodeIfPresent(String.self, forKey: .reason)
            self = .directOnly(url: url, reason: reason)

        case .invalid:
            self = .invalid(url: url)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .unchanged(url):
            try container.encode(url, forKey: .url)
            try container.encode(Status.unchanged, forKey: .status)

        case let .updated(url, feedId, identityMode, channel, episodes, syncCursor, hasMore):
            try container.encode(url, forKey: .url)
            try container.encode(Status.updated, forKey: .status)
            try container.encode(feedId, forKey: .feedId)
            try container.encode(identityMode, forKey: .identityMode)
            try container.encode(channel, forKey: .channel)
            try container.encode(episodes, forKey: .episodes)
            if let syncCursor {
                try container.encode(syncCursor, forKey: .syncCursor)
            } else {
                try container.encodeNil(forKey: .syncCursor)
            }
            try container.encode(hasMore, forKey: .hasMore)

        case let .deferred(url, reason):
            try container.encode(url, forKey: .url)
            try container.encode(Status.deferred, forKey: .status)
            try container.encodeIfPresent(reason, forKey: .reason)

        case let .pending(url):
            try container.encode(url, forKey: .url)
            try container.encode(Status.pending, forKey: .status)

        case let .directOnly(url, reason):
            try container.encode(url, forKey: .url)
            try container.encode(Status.directOnly, forKey: .status)
            try container.encodeIfPresent(reason, forKey: .reason)

        case let .invalid(url):
            try container.encode(url, forKey: .url)
            try container.encode(Status.invalid, forKey: .status)
        }
    }
}

public struct FeedSyncResponse: Codable, Equatable, Sendable {
    public enum Status: String, Codable, Equatable, Sendable {
        case ok
    }

    public var status: Status
    public var hasMore: Bool
    public var feeds: [FeedSyncAnswer]

    enum CodingKeys: String, CodingKey {
        case status, feeds
        case hasMore = "has_more"
    }

    public init(
        status: Status = .ok,
        hasMore: Bool = false,
        feeds: [FeedSyncAnswer] = []
    ) {
        self.status = status
        self.hasMore = hasMore
        self.feeds = feeds
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        status = try values.decode(Status.self, forKey: .status)
        hasMore = try values.decode(Bool.self, forKey: .hasMore)
        feeds = try values.decode([FeedSyncAnswer].self, forKey: .feeds)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(status, forKey: .status)
        try container.encode(hasMore, forKey: .hasMore)
        try container.encode(feeds, forKey: .feeds)
    }
}

// MARK: - APIClient feed sync

extension APIClient {

    /// Encodes the exact wire body for `POST /api/v2/feeds/sync`.
    public static func encodeFeedSyncRequest(
        appVersion: String = FeedSyncRequest.currentAppVersion,
        feeds: [FeedSyncRequestFeed]
    ) throws -> Data {
        try JSONEncoder().encode(FeedSyncRequest(appVersion: appVersion, feeds: feeds))
    }

    /// POST /api/v2/feeds/sync — one request with one transport attempt so a
    /// 10 s timeout surfaces promptly. A first 401 is silently retried once
    /// with a forced-refresh token pinned to `(expectedUID, expectedGeneration)`.
    public func syncFeedsV2(
        expectedUID: String,
        expectedGeneration: UInt64,
        appVersion: String = FeedSyncRequest.currentAppVersion,
        feeds: [FeedSyncRequestFeed]
    ) async throws -> FeedSyncResponse {
        let body = try Self.encodeFeedSyncRequest(appVersion: appVersion, feeds: feeds)
        let url = v2Host.appendingPathComponent("api/v2/feeds/sync")
        let response: HTTPClient.Response
        if pinnedTokenProvider != nil {
            response = try await authorizedV2Send(
                expectedUID: expectedUID,
                expectedGeneration: expectedGeneration,
                url: url,
                method: .POST,
                body: body,
                timeout: 10,
                maxAttempts: 1
            )
        } else {
            response = try await authorizedV2Send(
                url: url,
                method: .POST,
                body: body,
                timeout: 10,
                maxAttempts: 1
            )
        }
        guard response.status == 200 else {
            throw Self.decodeV2Error(from: response)
        }
        do {
            return try JSONDecoder().decode(FeedSyncResponse.self, from: response.body)
        } catch {
            throw APIError.invalidJSON
        }
    }

    public func syncFeedsV2(
        expectedUID: String,
        appVersion: String = FeedSyncRequest.currentAppVersion,
        feeds: [FeedSyncRequestFeed]
    ) async throws -> FeedSyncResponse {
        try await syncFeedsV2(
            expectedUID: expectedUID,
            expectedGeneration: pinnedGenerationProvider?() ?? 0,
            appVersion: appVersion,
            feeds: feeds
        )
    }

    public func syncFeedsV2(
        expectedUID: String,
        expectedGeneration: UInt64,
        subscriptions: [SubscriptionRow],
        syncStates: [FeedSyncStateRow] = [],
        appVersion: String = FeedSyncRequest.currentAppVersion
    ) async throws -> FeedSyncResponse {
        try await syncFeedsV2(
            expectedUID: expectedUID,
            expectedGeneration: expectedGeneration,
            appVersion: appVersion,
            feeds: FeedSyncRequest.feeds(subscriptions: subscriptions, syncStates: syncStates)
        )
    }

    /// POST /api/v2/feeds/sync without any Authorization header. Public feed
    /// sync does not require an account, token, or synthetic UID.
    public func syncFeedsPublicV2(
        appVersion: String = FeedSyncRequest.currentAppVersion,
        feeds: [FeedSyncRequestFeed]
    ) async throws -> FeedSyncResponse {
        let body = try Self.encodeFeedSyncRequest(appVersion: appVersion, feeds: feeds)
        let url = v2Host.appendingPathComponent("api/v2/feeds/sync")
        let request = HTTPClient.Request(
            url: url,
            method: .POST,
            headers: ["Content-Type": "application/json"],
            body: body,
            timeout: 10
        )
        let response = try await client.send(request, maxAttempts: 1)
        return try Self.decodeSyncResponse(response)
    }

    /// Public sync that uses pinned credentials when they are available and
    /// falls back to the anonymous route (no Authorization) when the caller is
    /// signed out or no token can be obtained. A UID mismatch still propagates
    /// so account switches cancel the in-flight work.
    public func syncFeedsOptionalAuthV2(
        expectedUID: String?,
        expectedGeneration: UInt64,
        appVersion: String = FeedSyncRequest.currentAppVersion,
        feeds: [FeedSyncRequestFeed]
    ) async throws -> FeedSyncResponse {
        let body = try Self.encodeFeedSyncRequest(appVersion: appVersion, feeds: feeds)
        let url = v2Host.appendingPathComponent("api/v2/feeds/sync")
        let token = try await v2TokenForPublicRequest(
            expectedUID: expectedUID,
            expectedGeneration: expectedGeneration
        )
        guard let token, !token.isEmpty else {
            let request = HTTPClient.Request(
                url: url,
                method: .POST,
                headers: ["Content-Type": "application/json"],
                body: body,
                timeout: 10
            )
            let response = try await client.send(request, maxAttempts: 1)
            return try Self.decodeSyncResponse(response)
        }
        func makeRequest(token: String) -> HTTPClient.Request {
            HTTPClient.Request(
                url: url,
                method: .POST,
                headers: [
                    "Authorization": "Bearer \(token)",
                    "Content-Type": "application/json",
                ],
                body: body,
                timeout: 10
            )
        }
        var response = try await client.send(makeRequest(token: token), maxAttempts: 1)
        if response.status == 401,
           let uid = expectedUID, !uid.isEmpty {
            let refreshed: String?
            if let pinnedTokenProvider {
                do {
                    refreshed = try await pinnedTokenProvider(uid, expectedGeneration, true)
                } catch let error as APIError where error == .uidMismatch {
                    throw error
                } catch {
                    refreshed = nil
                }
            } else if let forceRefreshTokenProvider {
                refreshed = try? await forceRefreshTokenProvider()
            } else {
                refreshed = nil
            }
            if let refreshed, !refreshed.isEmpty {
                response = try await client.sendOnce(makeRequest(token: refreshed))
            }
        }
        return try Self.decodeSyncResponse(response)
    }

    private static func decodeSyncResponse(_ response: HTTPClient.Response) throws -> FeedSyncResponse {
        guard response.status == 200 else {
            throw Self.decodeV2Error(from: response)
        }
        do {
            return try JSONDecoder().decode(FeedSyncResponse.self, from: response.body)
        } catch {
            throw APIError.invalidJSON
        }
    }
}
