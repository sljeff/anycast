import Foundation

// MARK: - Public discovery categories / charts contract

/// Top-level outcome carried by the public discovery responses.
public enum DiscoveryStatus: String, Decodable, Equatable, Sendable {
    case ok
    case degraded
    case failed

    /// `ok` and `degraded` both carry usable rows; `degraded` is shown as-is.
    public var isData: Bool {
        self == .ok || self == .degraded
    }
}

public struct DiscoveryCategory: Decodable, Equatable, Sendable {
    public let id: Int
    public let name: String
    public let v1CategoryID: String

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case v1CategoryID = "v1_category_id"
    }

    public init(id: Int, name: String, v1CategoryID: String) {
        self.id = id
        self.name = name
        self.v1CategoryID = v1CategoryID
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(Int.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        v1CategoryID = try values.decode(String.self, forKey: .v1CategoryID)
        guard id > 0, !name.isEmpty, !v1CategoryID.isEmpty else {
            throw DecodingError.dataCorrupted(
                .init(
                    codingPath: decoder.codingPath,
                    debugDescription: "discovery category fields must be valid"
                )
            )
        }
    }
}

/// One row of a V2 discovery chart. Descriptions are preserved verbatim; no
/// trimming, HTML conversion or truncation happens here or in mapping.
public struct DiscoveryChannel: Decodable, Equatable, Sendable {
    public let feedUrl: String
    public let title: String
    public let description: String
    public let imageUrl: String
    public let link: String
    public let author: String
    public let appleId: Int64?
    public let podcastGuid: String?
    public let episodeCount: Int?

    enum CodingKeys: String, CodingKey {
        case feedUrl = "feed_url"
        case title
        case description
        case imageUrl = "image_url"
        case link
        case author
        case appleId = "apple_id"
        case podcastGuid = "podcast_guid"
        case episodeCount = "episode_count"
    }

    public init(
        feedUrl: String,
        title: String,
        description: String,
        imageUrl: String,
        link: String,
        author: String,
        appleId: Int64? = nil,
        podcastGuid: String? = nil,
        episodeCount: Int? = nil
    ) {
        self.feedUrl = feedUrl
        self.title = title
        self.description = description
        self.imageUrl = imageUrl
        self.link = link
        self.author = author
        self.appleId = appleId
        self.podcastGuid = podcastGuid
        self.episodeCount = episodeCount
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        feedUrl = try values.decode(String.self, forKey: .feedUrl)
        title = try values.decode(String.self, forKey: .title)
        description = try values.decode(String.self, forKey: .description)
        imageUrl = try values.decode(String.self, forKey: .imageUrl)
        link = try values.decode(String.self, forKey: .link)
        author = try values.decode(String.self, forKey: .author)
        guard !feedUrl.isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .feedUrl,
                in: values,
                debugDescription: "feed_url must not be empty"
            )
        }
        appleId = try values.decodeIfPresent(Int64.self, forKey: .appleId)
        podcastGuid = try values.decodeIfPresent(String.self, forKey: .podcastGuid)
        episodeCount = try values.decodeIfPresent(Int.self, forKey: .episodeCount)
    }

    /// Maps to the row the Discover cards consume. All six metadata strings
    /// are taken exactly as sent; a non-empty description is never rewritten.
    public var subscriptionRow: SubscriptionRow {
        SubscriptionRow(
            rssFeedUrl: feedUrl,
            title: title,
            description: description,
            imageUrl: imageUrl,
            link: link,
            categories: nil,
            author: author,
            email: nil,
            lastUpdated: nil
        )
    }
}

public struct DiscoveryCategoriesResponse: Decodable, Equatable, Sendable {
    public static let requiredCategoryCount = 19

    public let status: DiscoveryStatus
    public let categories: [DiscoveryCategory]?
    public let retryAfterMs: Int64?

    enum CodingKeys: String, CodingKey {
        case status
        case categories
        case retryAfterMs = "retry_after_ms"
    }

    /// A V2 catalog is accepted only when it has exactly 19 unique V2 ids and
    /// 19 unique non-empty legacy ids. Any other shape is malformed and falls
    /// back to V1 as a whole.
    public static func isValidCategoryCatalog(_ categories: [DiscoveryCategory]) -> Bool {
        guard categories.count == requiredCategoryCount else { return false }
        guard categories.allSatisfy({
            $0.id > 0 && !$0.name.isEmpty && !$0.v1CategoryID.isEmpty
        }) else { return false }
        return Set(categories.map(\.id)).count == categories.count
            && Set(categories.map(\.v1CategoryID)).count == categories.count
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        status = try values.decode(DiscoveryStatus.self, forKey: .status)
        switch status {
        case .ok, .degraded:
            let decoded = try values.decode([DiscoveryCategory].self, forKey: .categories)
            guard Self.isValidCategoryCatalog(decoded) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .categories,
                    in: values,
                    debugDescription: "categories must contain 19 unique V2 and legacy ids"
                )
            }
            categories = decoded
            retryAfterMs = nil
        case .failed:
            let retry = try values.decode(Int64.self, forKey: .retryAfterMs)
            guard retry >= 0 else {
                throw DecodingError.dataCorruptedError(
                    forKey: .retryAfterMs,
                    in: values,
                    debugDescription: "retry_after_ms must not be negative"
                )
            }
            categories = nil
            retryAfterMs = retry
        }
    }
}

public struct DiscoveryChartsResponse: Decodable, Equatable, Sendable {
    public static let maxChannelsPerPage = 20

    public let status: DiscoveryStatus
    public let channels: [DiscoveryChannel]?
    public let nextCursor: String?
    public let retryAfterMs: Int64?

    enum CodingKeys: String, CodingKey {
        case status
        case channels
        case nextCursor = "next_cursor"
        case retryAfterMs = "retry_after_ms"
    }

    /// A usable chart page has at most 20 rows; `degraded` must carry rows;
    /// an empty page must be final (`next_cursor == null`). `ok + [] + null`
    /// remains valid and clears that source's cached rows.
    public static func isValidPage(
        status: DiscoveryStatus,
        channels: [DiscoveryChannel],
        nextCursor: String?
    ) -> Bool {
        guard status.isData else { return false }
        guard !channels.isEmpty || nextCursor == nil else { return false }
        guard !(status == .degraded && channels.isEmpty) else { return false }
        guard channels.count <= maxChannelsPerPage else { return false }
        guard channels.allSatisfy({ !$0.feedUrl.isEmpty }) else { return false }
        if let nextCursor, nextCursor.isEmpty { return false }
        return true
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        status = try values.decode(DiscoveryStatus.self, forKey: .status)
        switch status {
        case .ok, .degraded:
            let decodedChannels = try values.decode([DiscoveryChannel].self, forKey: .channels)
            guard values.contains(.nextCursor) else {
                throw DecodingError.keyNotFound(
                    CodingKeys.nextCursor,
                    .init(
                        codingPath: decoder.codingPath,
                        debugDescription: "next_cursor key is required"
                    )
                )
            }
            let decodedCursor: String?
            if try values.decodeNil(forKey: .nextCursor) {
                decodedCursor = nil
            } else {
                let cursor = try values.decode(String.self, forKey: .nextCursor)
                guard !cursor.isEmpty else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .nextCursor,
                        in: values,
                        debugDescription: "next_cursor must not be empty"
                    )
                }
                decodedCursor = cursor
            }
            guard Self.isValidPage(
                status: status, channels: decodedChannels, nextCursor: decodedCursor
            ) else {
                throw DecodingError.dataCorrupted(
                    .init(
                        codingPath: decoder.codingPath,
                        debugDescription: "chart page violates the V2 discovery contract"
                    )
                )
            }
            channels = decodedChannels
            nextCursor = decodedCursor
            retryAfterMs = nil
        case .failed:
            let retry = try values.decode(Int64.self, forKey: .retryAfterMs)
            guard retry >= 0 else {
                throw DecodingError.dataCorruptedError(
                    forKey: .retryAfterMs,
                    in: values,
                    debugDescription: "retry_after_ms must not be negative"
                )
            }
            channels = nil
            nextCursor = nil
            retryAfterMs = retry
        }
    }
}

private struct DiscoveryErrorEnvelopeDTO: Decodable {
    let error: String
    let message: String?
}

/// Failure modes of the validated V1 chart fallback used by Discover.
/// The legacy public `APIClient.listChannels` mapping stays unchanged.
public enum DiscoveryFallbackError: Error, Equatable, Sendable {
    case httpStatus(Int)
    case invalidResponse
}

extension APIClient {

    /// Discover-only V1 fallback entry point: requires HTTP 200 and a valid
    /// V1 envelope (`data: null` or an array `data.list`). Non-2xx or
    /// malformed payloads throw so a failed fallback never clears cache.
    public func discoveryV1Channels(
        categoryID: String,
        country: String
    ) async throws -> [SubscriptionRow] {
        let canonicalCountry = SettingsCodec.discoveryCountryCode(for: country)
        let url = try queryURL(path: "api/top-channels", query: [
            ("category_id", categoryID), ("country", canonicalCountry),
        ])
        let response = try await client.sendOnce(HTTPClient.Request(url: url))
        guard response.status == 200 else {
            throw DiscoveryFallbackError.httpStatus(response.status)
        }
        let object: [String: Any]
        do {
            object = try Self.decodeJSON(response.body)
        } catch {
            throw DiscoveryFallbackError.invalidResponse
        }
        guard let rawData = object["data"] else {
            throw DiscoveryFallbackError.invalidResponse
        }
        if rawData is NSNull { return [] }
        guard let data = rawData as? [String: Any],
              let rawList = data["list"] as? [Any]
        else { throw DiscoveryFallbackError.invalidResponse }
        return try rawList.map { element in
            guard let item = element as? [String: Any] else {
                throw DiscoveryFallbackError.invalidResponse
            }
            return Self.channel(from: item)
        }
    }

    /// GET /api/v2/discovery/categories — public, no token and no
    /// Authorization header; one transport attempt with a 10 s timeout.
    public func discoveryCategoriesV2() async throws -> DiscoveryCategoriesResponse {
        let request = HTTPClient.Request(
            url: v2Host.appendingPathComponent("api/v2/discovery/categories"),
            method: .GET,
            headers: [:],
            body: nil,
            timeout: 10
        )
        let response = try await client.send(request, maxAttempts: 1)
        guard response.status == 200 else {
            throw Self.decodeDiscoveryError(from: response)
        }
        do {
            return try JSONDecoder().decode(DiscoveryCategoriesResponse.self, from: response.body)
        } catch {
            throw APIError.invalidJSON
        }
    }

    /// GET /api/v2/discovery/charts?category_id=&country=&cursor= — public,
    /// no token and no Authorization header; one transport attempt with a
    /// 10 s timeout. `cursor` is omitted when nil.
    public func discoveryChartsV2(
        categoryID: Int,
        country: String,
        cursor: String? = nil
    ) async throws -> DiscoveryChartsResponse {
        guard var components = URLComponents(
            url: v2Host.appendingPathComponent("api/v2/discovery/charts"),
            resolvingAgainstBaseURL: false
        ) else { throw APIError.invalidRequestURL }
        let canonicalCountry = SettingsCodec.discoveryCountryCode(for: country)
        var query = [
            URLQueryItem(name: "category_id", value: String(categoryID)),
            URLQueryItem(name: "country", value: canonicalCountry),
        ]
        if let cursor {
            query.append(URLQueryItem(name: "cursor", value: cursor))
        }
        components.queryItems = query
        guard let url = components.url else { throw APIError.invalidRequestURL }
        let request = HTTPClient.Request(
            url: url,
            method: .GET,
            headers: [:],
            body: nil,
            timeout: 10
        )
        let response = try await client.send(request, maxAttempts: 1)
        guard response.status == 200 else {
            throw Self.decodeDiscoveryError(from: response)
        }
        do {
            return try JSONDecoder().decode(DiscoveryChartsResponse.self, from: response.body)
        } catch {
            throw APIError.invalidJSON
        }
    }

    public func discoveryChartsV2(
        categoryID: String,
        country: String,
        cursor: String? = nil
    ) async throws -> DiscoveryChartsResponse {
        guard let id = Int(categoryID) else { throw APIError.invalidRequestURL }
        return try await discoveryChartsV2(categoryID: id, country: country, cursor: cursor)
    }

    private static func decodeDiscoveryError(from response: HTTPClient.Response) -> V2Error {
        let retryAfter = response.header("Retry-After").flatMap { raw -> Int? in
            guard let seconds = Int(raw.trimmingCharacters(in: .whitespaces)) else { return nil }
            return min(max(seconds, 0), 86_400)
        }
        if let dto = try? JSONDecoder().decode(DiscoveryErrorEnvelopeDTO.self, from: response.body),
           !dto.error.isEmpty {
            return V2Error(
                status: response.status,
                code: dto.error,
                message: dto.message ?? dto.error,
                retryable: response.status == 429 || response.status >= 500,
                retryAfterSeconds: retryAfter
            )
        }
        return Self.decodeV2Error(from: response)
    }
}

// MARK: - Public discovery search / alternatives / resolve contracts

private func decodeRequiredNullableString<K: CodingKey>(
    _ values: KeyedDecodingContainer<K>,
    _ key: K
) throws -> String? {
    guard values.contains(key) else {
        throw DecodingError.keyNotFound(
            key, .init(codingPath: values.codingPath, debugDescription: "\(key.stringValue) is required")
        )
    }
    if try values.decodeNil(forKey: key) { return nil }
    return try values.decode(String.self, forKey: key)
}

private func decodeRequiredNullableInt64<K: CodingKey>(
    _ values: KeyedDecodingContainer<K>,
    _ key: K
) throws -> Int64? {
    guard values.contains(key) else {
        throw DecodingError.keyNotFound(
            key, .init(codingPath: values.codingPath, debugDescription: "\(key.stringValue) is required")
        )
    }
    if try values.decodeNil(forKey: key) { return nil }
    return try values.decode(Int64.self, forKey: key)
}

private func decodeOptionalString<K: CodingKey>(
    _ values: KeyedDecodingContainer<K>,
    _ key: K
) throws -> String? {
    guard values.contains(key) else { return nil }
    guard !(try values.decodeNil(forKey: key)) else {
        throw DecodingError.dataCorruptedError(
            forKey: key, in: values, debugDescription: "\(key.stringValue) must not be null"
        )
    }
    return try values.decode(String.self, forKey: key)
}

private func decodeOptionalPositiveInt64<K: CodingKey>(
    _ values: KeyedDecodingContainer<K>,
    _ key: K
) throws -> Int64? {
    guard values.contains(key) else { return nil }
    guard !(try values.decodeNil(forKey: key)) else {
        throw DecodingError.dataCorruptedError(
            forKey: key, in: values, debugDescription: "\(key.stringValue) must not be null"
        )
    }
    let value = try values.decode(Int64.self, forKey: key)
    guard value > 0 else {
        throw DecodingError.dataCorruptedError(
            forKey: key, in: values, debugDescription: "\(key.stringValue) must be positive"
        )
    }
    return value
}

public enum DiscoverySearchHealth: String, Decodable, Equatable, Sendable {
    case healthy
    case unknown
    case unhealthy
}

public struct DiscoverySearchChannel: Decodable, Equatable, Sendable {
    public let feedUrl: String
    public let title: String
    public let description: String
    public let imageUrl: String
    public let link: String
    public let categories: [String]
    public let author: String
    public let email: String?
    public let appleId: Int64?
    public let podcastGuid: String?
    public let episodeCount: Int?
    public let latestEpisodeAt: Int64?
    public let health: DiscoverySearchHealth

    enum CodingKeys: String, CodingKey {
        case feedUrl = "feed_url"
        case title
        case description
        case imageUrl = "image_url"
        case link
        case categories
        case author
        case email
        case appleId = "apple_id"
        case podcastGuid = "podcast_guid"
        case episodeCount = "episode_count"
        case latestEpisodeAt = "latest_episode_at"
        case health
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(from: values, allowEmptyFeedURL: false)
    }

    /// Podcast search and alternatives rows always need a feed URL. Only an
    /// episode-search row's embedded channel may carry the empty string when
    /// the source has no RSS address.
    init(
        from values: KeyedDecodingContainer<CodingKeys>,
        allowEmptyFeedURL: Bool
    ) throws {
        feedUrl = try values.decode(String.self, forKey: .feedUrl)
        guard allowEmptyFeedURL || !feedUrl.isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .feedUrl, in: values, debugDescription: "feed_url must not be empty"
            )
        }
        title = try values.decode(String.self, forKey: .title)
        description = try values.decode(String.self, forKey: .description)
        imageUrl = try values.decode(String.self, forKey: .imageUrl)
        link = try values.decode(String.self, forKey: .link)
        categories = try values.decode([String].self, forKey: .categories)
        author = try values.decode(String.self, forKey: .author)
        email = try decodeOptionalString(values, .email)
        guard let rawAppleId = try decodeRequiredNullableInt64(values, .appleId) else {
            appleId = nil
            podcastGuid = try decodeRequiredNullableString(values, .podcastGuid)
            episodeCount = try Self.decodeSearchEpisodeCount(values)
            latestEpisodeAt = try decodeRequiredNullableInt64(values, .latestEpisodeAt)
            health = try values.decode(DiscoverySearchHealth.self, forKey: .health)
            return
        }
        guard rawAppleId > 0 else {
            throw DecodingError.dataCorruptedError(
                forKey: .appleId, in: values, debugDescription: "apple_id must be positive"
            )
        }
        appleId = rawAppleId
        podcastGuid = try decodeRequiredNullableString(values, .podcastGuid)
        episodeCount = try Self.decodeSearchEpisodeCount(values)
        latestEpisodeAt = try decodeRequiredNullableInt64(values, .latestEpisodeAt)
        health = try values.decode(DiscoverySearchHealth.self, forKey: .health)
    }

    private static func decodeSearchEpisodeCount(
        _ values: KeyedDecodingContainer<CodingKeys>
    ) throws -> Int? {
        guard let count = try decodeRequiredNullableInt64(values, .episodeCount) else {
            return nil
        }
        guard count >= 0, count <= Int64(Int.max) else {
            throw DecodingError.dataCorruptedError(
                forKey: .episodeCount, in: values, debugDescription: "episode_count is invalid"
            )
        }
        return Int(count)
    }

    /// Maps the search row without trimming, HTML conversion or truncation.
    public var subscriptionRow: SubscriptionRow {
        SubscriptionRow(
            rssFeedUrl: feedUrl.isEmpty ? nil : feedUrl,
            title: title,
            description: description,
            imageUrl: imageUrl,
            link: link,
            categories: categories.joined(separator: ","),
            author: author,
            email: email,
            lastUpdated: latestEpisodeAt
        )
    }
}

public struct DiscoverySearchEpisode: Decodable, Equatable, Sendable {
    public let guid: String?
    public let enclosureUrl: String
    public let title: String
    public let description: String
    public let durationMs: Int64?
    public let pubDateMs: Int64?
    public let imageUrl: String?
    public let appleTrackId: Int64?
    public let channel: DiscoverySearchChannel

    enum CodingKeys: String, CodingKey {
        case guid
        case enclosureUrl = "enclosure_url"
        case title
        case description
        case durationMs = "duration_ms"
        case pubDateMs = "pub_date_ms"
        case imageUrl = "image_url"
        case appleTrackId = "apple_track_id"
        case channel
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guid = try decodeRequiredNullableString(values, .guid)
        enclosureUrl = try values.decode(String.self, forKey: .enclosureUrl)
        guard !enclosureUrl.isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .enclosureUrl, in: values, debugDescription: "enclosure_url must not be empty"
            )
        }
        title = try values.decode(String.self, forKey: .title)
        description = try values.decode(String.self, forKey: .description)
        durationMs = try decodeRequiredNullableInt64(values, .durationMs)
        pubDateMs = try decodeRequiredNullableInt64(values, .pubDateMs)
        imageUrl = try decodeRequiredNullableString(values, .imageUrl)
        appleTrackId = try decodeOptionalPositiveInt64(values, .appleTrackId)
        let channelValues = try values.nestedContainer(
            keyedBy: DiscoverySearchChannel.CodingKeys.self, forKey: .channel
        )
        channel = try DiscoverySearchChannel(from: channelValues, allowEmptyFeedURL: true)
    }

    public var episodeWithChannel: APIClient.EpisodeWithChannel {
        var episode = FeedEpisodeRow()
        episode.guid = guid
        episode.enclosureUrl = enclosureUrl
        episode.title = title
        episode.description = description
        episode.duration = durationMs
        episode.pubDate = pubDateMs
        episode.imageUrl = imageUrl
        episode.channelTitle = channel.title
        episode.rssFeedUrl = channel.feedUrl.isEmpty ? nil : channel.feedUrl
        return APIClient.EpisodeWithChannel(episode: episode, channel: channel.subscriptionRow)
    }
}

public struct DiscoverySearchPodcastsResponse: Decodable, Equatable, Sendable {
    public static let maxPageSize = 20

    public let status: DiscoveryStatus
    public let channels: [DiscoverySearchChannel]?
    public let nextCursor: String?
    public let retryAfterMs: Int64?

    enum CodingKeys: String, CodingKey {
        case status
        case channels
        case nextCursor = "next_cursor"
        case retryAfterMs = "retry_after_ms"
    }

    public static func isValidPage(
        status: DiscoveryStatus,
        channels: [DiscoverySearchChannel],
        nextCursor: String?
    ) -> Bool {
        guard status.isData else { return false }
        guard channels.count <= maxPageSize else { return false }
        guard !(status == .degraded && channels.isEmpty) else { return false }
        guard !channels.isEmpty || nextCursor == nil else { return false }
        guard channels.allSatisfy({ !$0.feedUrl.isEmpty }) else { return false }
        if let nextCursor, nextCursor.isEmpty { return false }
        return true
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        status = try values.decode(DiscoveryStatus.self, forKey: .status)
        switch status {
        case .ok, .degraded:
            let decodedChannels = try values.decode([DiscoverySearchChannel].self, forKey: .channels)
            guard values.contains(.nextCursor) else {
                throw DecodingError.keyNotFound(
                    CodingKeys.nextCursor,
                    .init(codingPath: decoder.codingPath, debugDescription: "next_cursor is required")
                )
            }
            let decodedCursor: String?
            if try values.decodeNil(forKey: .nextCursor) {
                decodedCursor = nil
            } else {
                let cursor = try values.decode(String.self, forKey: .nextCursor)
                guard !cursor.isEmpty else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .nextCursor, in: values, debugDescription: "next_cursor must not be empty"
                    )
                }
                decodedCursor = cursor
            }
            guard Self.isValidPage(
                status: status, channels: decodedChannels, nextCursor: decodedCursor
            ) else {
                throw DecodingError.dataCorrupted(
                    .init(codingPath: decoder.codingPath, debugDescription: "invalid search page")
                )
            }
            channels = decodedChannels
            nextCursor = decodedCursor
            retryAfterMs = nil
        case .failed:
            let retry = try values.decode(Int64.self, forKey: .retryAfterMs)
            guard retry >= 0 else {
                throw DecodingError.dataCorruptedError(
                    forKey: .retryAfterMs, in: values, debugDescription: "retry_after_ms is invalid"
                )
            }
            channels = nil
            nextCursor = nil
            retryAfterMs = retry
        }
    }
}

public typealias DiscoveryAlternativesResponse = DiscoverySearchPodcastsResponse

public struct DiscoverySearchEpisodesResponse: Decodable, Equatable, Sendable {
    public static let maxPageSize = 20

    public let status: DiscoveryStatus
    public let episodes: [DiscoverySearchEpisode]?
    public let nextCursor: String?
    public let retryAfterMs: Int64?

    enum CodingKeys: String, CodingKey {
        case status
        case episodes
        case nextCursor = "next_cursor"
        case retryAfterMs = "retry_after_ms"
    }

    public static func isValidPage(
        status: DiscoveryStatus,
        episodes: [DiscoverySearchEpisode],
        nextCursor: String?
    ) -> Bool {
        guard status.isData else { return false }
        guard episodes.count <= maxPageSize else { return false }
        guard !(status == .degraded && episodes.isEmpty) else { return false }
        guard !episodes.isEmpty || nextCursor == nil else { return false }
        guard episodes.allSatisfy({ !$0.enclosureUrl.isEmpty }) else {
            return false
        }
        if let nextCursor, nextCursor.isEmpty { return false }
        return true
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        status = try values.decode(DiscoveryStatus.self, forKey: .status)
        switch status {
        case .ok, .degraded:
            let decodedEpisodes = try values.decode([DiscoverySearchEpisode].self, forKey: .episodes)
            guard values.contains(.nextCursor) else {
                throw DecodingError.keyNotFound(
                    CodingKeys.nextCursor,
                    .init(codingPath: decoder.codingPath, debugDescription: "next_cursor is required")
                )
            }
            let decodedCursor: String?
            if try values.decodeNil(forKey: .nextCursor) {
                decodedCursor = nil
            } else {
                let cursor = try values.decode(String.self, forKey: .nextCursor)
                guard !cursor.isEmpty else {
                    throw DecodingError.dataCorruptedError(
                        forKey: .nextCursor, in: values, debugDescription: "next_cursor must not be empty"
                    )
                }
                decodedCursor = cursor
            }
            guard Self.isValidPage(
                status: status, episodes: decodedEpisodes, nextCursor: decodedCursor
            ) else {
                throw DecodingError.dataCorrupted(
                    .init(codingPath: decoder.codingPath, debugDescription: "invalid episode search page")
                )
            }
            episodes = decodedEpisodes
            nextCursor = decodedCursor
            retryAfterMs = nil
        case .failed:
            let retry = try values.decode(Int64.self, forKey: .retryAfterMs)
            guard retry >= 0 else {
                throw DecodingError.dataCorruptedError(
                    forKey: .retryAfterMs, in: values, debugDescription: "retry_after_ms is invalid"
                )
            }
            episodes = nil
            nextCursor = nil
            retryAfterMs = retry
        }
    }
}

/// Validates feed URLs returned by discovery resolve or device Lookup. A
/// usable feed URL must be a trimmed, non-empty, credential-free http(s) URL
/// with a host, and must never be an Apple Podcasts or Xiaoyuzhou directory
/// page itself.
public enum DiscoveryFeedURLPolicy {
    private static let directoryHosts: Set<String> = [
        "podcasts.apple.com",
        "itunes.apple.com",
        "xiaoyuzhoufm.com",
        "www.xiaoyuzhoufm.com",
        "anycast.website",
        "anycast-share.com",
    ]

    public static func validatedFeedURL(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let rawHost = components.host,
              !rawHost.isEmpty,
              components.user == nil,
              components.password == nil,
              components.percentEncodedUser == nil,
              components.percentEncodedPassword == nil
        else { return nil }
        guard !isDirectoryHost(rawHost) else { return nil }
        return trimmed
    }

    public static func isDirectoryHost(_ rawHost: String) -> Bool {
        var host = rawHost.lowercased()
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty else { return true }
        return directoryHosts.contains(host)
            || host.hasSuffix(".xiaoyuzhoufm.com")
            || host.hasSuffix(".anycast.website")
            || host.hasSuffix(".anycast-share.com")
    }
}

public enum DiscoveryResolveStatus: String, Decodable, Equatable, Sendable {
    case ok
    case notFound = "not_found"
    case notAFeed = "not_a_feed"
    case failed
}

public struct DiscoveryResolveChannel: Decodable, Equatable, Sendable {
    public let title: String
    public let description: String
    public let imageUrl: String
    public let link: String
    public let categories: [String]
    public let author: String
    public let email: String?
    public let appleId: Int64?
    public let podcastGuid: String?

    enum CodingKeys: String, CodingKey {
        case title
        case description
        case imageUrl = "image_url"
        case link
        case categories
        case author
        case email
        case appleId = "apple_id"
        case podcastGuid = "podcast_guid"
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        title = try values.decode(String.self, forKey: .title)
        description = try values.decode(String.self, forKey: .description)
        imageUrl = try values.decode(String.self, forKey: .imageUrl)
        link = try values.decode(String.self, forKey: .link)
        categories = try values.decode([String].self, forKey: .categories)
        author = try values.decode(String.self, forKey: .author)
        email = try decodeOptionalString(values, .email)
        appleId = try decodeOptionalPositiveInt64(values, .appleId)
        podcastGuid = try decodeOptionalString(values, .podcastGuid)
    }
}

public struct DiscoveryResolveEpisode: Decodable, Equatable, Sendable {
    public let guid: String?
    public let enclosureUrl: String
    public let title: String
    public let description: String
    public let durationMs: Int64?
    public let pubDateMs: Int64?
    public let imageUrl: String?

    enum CodingKeys: String, CodingKey {
        case guid
        case enclosureUrl = "enclosure_url"
        case title
        case description
        case durationMs = "duration_ms"
        case pubDateMs = "pub_date_ms"
        case imageUrl = "image_url"
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        guid = try decodeRequiredNullableString(values, .guid)
        enclosureUrl = try values.decode(String.self, forKey: .enclosureUrl)
        guard !enclosureUrl.isEmpty else {
            throw DecodingError.dataCorruptedError(
                forKey: .enclosureUrl, in: values, debugDescription: "enclosure_url must not be empty"
            )
        }
        title = try values.decode(String.self, forKey: .title)
        description = try values.decode(String.self, forKey: .description)
        durationMs = try decodeRequiredNullableInt64(values, .durationMs)
        pubDateMs = try decodeRequiredNullableInt64(values, .pubDateMs)
        imageUrl = try decodeRequiredNullableString(values, .imageUrl)
    }
}

public struct DiscoveryResolveResponse: Decodable, Equatable, Sendable {
    public let status: DiscoveryResolveStatus
    public let feedUrl: String?
    public let channel: DiscoveryResolveChannel?
    public let newestEpisode: DiscoveryResolveEpisode?
    public let retryAfterMs: Int64?

    enum CodingKeys: String, CodingKey {
        case status
        case feedUrl = "feed_url"
        case channel
        case newestEpisode = "newest_episode"
        case retryAfterMs = "retry_after_ms"
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        status = try values.decode(DiscoveryResolveStatus.self, forKey: .status)
        switch status {
        case .ok:
            let rawFeedUrl = try values.decode(String.self, forKey: .feedUrl)
            guard let decodedFeedUrl = DiscoveryFeedURLPolicy.validatedFeedURL(rawFeedUrl) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .feedUrl, in: values,
                    debugDescription: "feed_url must be a valid non-directory http(s) URL"
                )
            }
            feedUrl = decodedFeedUrl
            channel = try values.decode(DiscoveryResolveChannel.self, forKey: .channel)
            guard values.contains(.newestEpisode) else {
                throw DecodingError.keyNotFound(
                    CodingKeys.newestEpisode,
                    .init(codingPath: decoder.codingPath, debugDescription: "newest_episode is required")
                )
            }
            newestEpisode = try values.decodeNil(forKey: .newestEpisode)
                ? nil
                : values.decode(DiscoveryResolveEpisode.self, forKey: .newestEpisode)
            retryAfterMs = nil
        case .notFound, .notAFeed:
            feedUrl = nil
            channel = nil
            newestEpisode = nil
            retryAfterMs = nil
        case .failed:
            let retry = try values.decode(Int64.self, forKey: .retryAfterMs)
            guard retry >= 0 else {
                throw DecodingError.dataCorruptedError(
                    forKey: .retryAfterMs, in: values, debugDescription: "retry_after_ms is invalid"
                )
            }
            feedUrl = nil
            channel = nil
            newestEpisode = nil
            retryAfterMs = retry
        }
    }

    /// Maps an `ok` resolution to the one-row import shape, preserving full
    /// source descriptions and following #42's `lastUpdated` rule.
    public func podcastImportData(nowEpochMilliseconds: Int64) -> PodcastImportData? {
        guard status == .ok,
              let feedUrl = DiscoveryFeedURLPolicy.validatedFeedURL(feedUrl),
              let channel
        else { return nil }
        let lastUpdated: Int64?
        if let newestEpisode {
            lastUpdated = newestEpisode.pubDateMs
        } else {
            lastUpdated = nowEpochMilliseconds
        }
        var subscription = SubscriptionRow()
        subscription.rssFeedUrl = feedUrl
        subscription.title = channel.title
        subscription.description = channel.description
        subscription.imageUrl = channel.imageUrl
        subscription.link = channel.link
        subscription.categories = channel.categories.joined(separator: ",")
        subscription.author = channel.author
        subscription.email = channel.email
        subscription.lastUpdated = lastUpdated
        var rows: [FeedEpisodeRow] = []
        if let newestEpisode {
            var episode = FeedEpisodeRow()
            episode.guid = newestEpisode.guid
            episode.enclosureUrl = newestEpisode.enclosureUrl
            episode.title = newestEpisode.title
            episode.description = newestEpisode.description
            episode.duration = newestEpisode.durationMs
            episode.pubDate = newestEpisode.pubDateMs
            episode.imageUrl = newestEpisode.imageUrl
                ?? (channel.imageUrl.isEmpty ? nil : channel.imageUrl)
            episode.channelTitle = channel.title
            episode.rssFeedUrl = feedUrl
            rows = [episode]
        }
        return PodcastImportData(
            subscription: subscription,
            feedEpisodes: rows,
            feedId: nil,
            syncCursor: nil
        )
    }
}

extension APIClient {
    private func discoverySearchGET<T: Decodable>(
        path: String,
        query: [URLQueryItem],
        timeout: TimeInterval,
        as type: T.Type
    ) async throws -> T {
        guard var components = URLComponents(
            url: v2Host.appendingPathComponent(path), resolvingAgainstBaseURL: false
        ) else { throw APIError.invalidRequestURL }
        components.percentEncodedQuery = query
            .map { "\(Self.dartQueryComponent($0.name))=\(Self.dartQueryComponent($0.value ?? ""))" }
            .joined(separator: "&")
        guard let url = components.url else { throw APIError.invalidRequestURL }
        let request = HTTPClient.Request(
            url: url, method: .GET, headers: [:], body: nil, timeout: timeout
        )
        let response = try await client.send(request, maxAttempts: 1)
        guard response.status == 200 else {
            throw Self.decodeDiscoveryError(from: response)
        }
        do {
            return try JSONDecoder().decode(T.self, from: response.body)
        } catch {
            throw APIError.invalidJSON
        }
    }

    public func discoverySearchPodcastsV2(
        query: String,
        country: String,
        cursor: String? = nil
    ) async throws -> DiscoverySearchPodcastsResponse {
        let canonicalCountry = SettingsCodec.discoveryCountryCode(for: country)
        var items = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "country", value: canonicalCountry),
        ]
        if let cursor { items.append(URLQueryItem(name: "cursor", value: cursor)) }
        return try await discoverySearchGET(
            path: "api/v2/discovery/search/podcasts",
            query: items,
            timeout: 10,
            as: DiscoverySearchPodcastsResponse.self
        )
    }

    public func discoverySearchEpisodesV2(
        query: String,
        country: String,
        cursor: String? = nil
    ) async throws -> DiscoverySearchEpisodesResponse {
        let canonicalCountry = SettingsCodec.discoveryCountryCode(for: country)
        var items = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "country", value: canonicalCountry),
        ]
        if let cursor { items.append(URLQueryItem(name: "cursor", value: cursor)) }
        return try await discoverySearchGET(
            path: "api/v2/discovery/search/episodes",
            query: items,
            timeout: 10,
            as: DiscoverySearchEpisodesResponse.self
        )
    }

    public func discoveryAlternativesV2(
        feedURL: String,
        title: String,
        author: String,
        country: String
    ) async throws -> DiscoveryAlternativesResponse {
        let canonicalCountry = SettingsCodec.discoveryCountryCode(for: country)
        let response: DiscoveryAlternativesResponse = try await discoverySearchGET(
            path: "api/v2/discovery/podcasts/alternatives",
            query: [
                URLQueryItem(name: "feed_url", value: feedURL),
                URLQueryItem(name: "title", value: title),
                URLQueryItem(name: "author", value: author),
                URLQueryItem(name: "country", value: canonicalCountry),
            ],
            timeout: 10,
            as: DiscoveryAlternativesResponse.self
        )
        if response.status.isData, response.nextCursor != nil {
            throw APIError.invalidJSON
        }
        return response
    }

    private struct DiscoveryResolveRequestBody: Encodable {
        let url: String
        let country: String
    }

    public func discoveryResolveV2(
        url: String,
        country: String
    ) async throws -> DiscoveryResolveResponse {
        let body: Data
        do {
            body = try JSONEncoder().encode(
                DiscoveryResolveRequestBody(
                    url: url, country: SettingsCodec.discoveryCountryCode(for: country)
                )
            )
        } catch {
            throw APIError.invalidRequestURL
        }
        let request = HTTPClient.Request(
            url: v2Host.appendingPathComponent("api/v2/discovery/resolve"),
            method: .POST,
            headers: ["Content-Type": "application/json"],
            body: body,
            timeout: 15
        )
        let response = try await client.send(request, maxAttempts: 1)
        guard response.status == 200 else {
            throw Self.decodeDiscoveryError(from: response)
        }
        do {
            return try JSONDecoder().decode(DiscoveryResolveResponse.self, from: response.body)
        } catch {
            throw APIError.invalidJSON
        }
    }
}
