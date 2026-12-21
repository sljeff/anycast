import Foundation
import Testing
import UIKit
import AnycastKit
@testable import Anycast

private struct SearchV2Failure: Error, Equatable {}

private nonisolated final class SearchV2Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value

    init(_ value: Value) { self.value = value }

    func withLock<Result>(_ body: (inout Value) -> Result) -> Result {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }

    var current: Value {
        withLock { $0 }
    }
}

private actor SearchV2Gate {
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        if isOpen { return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func open() {
        isOpen = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

private nonisolated struct SearchV2Call: Equatable, Sendable {
    let query: String
    let country: String
    let cursor: String?
}

@Suite(.serialized)
@MainActor
struct SearchV2Tests {

    // MARK: - API contract

    @Test("Search and resolve endpoints are public, use exact query/body, and preserve descriptions")
    func publicEndpointsAndDescriptions() async throws {
        let description = "  <p>Full &amp; <b>untrimmed</b> description\nwith every byte.</p>  "
        FeedPoolWire.reset { record in
            switch record.path {
            case "/api/v2/discovery/search/podcasts":
                return .response(body: Self.jsonData([
                    "status": "ok",
                    "channels": [Self.apiChannelRecord(description: description)],
                    "next_cursor": "next-1",
                ]))
            case "/api/v2/discovery/search/episodes":
                return .response(body: Self.jsonData([
                    "status": "degraded",
                    "episodes": [Self.apiEpisodeRecord(description: description)],
                    "next_cursor": NSNull(),
                ]))
            case "/api/v2/discovery/podcasts/alternatives":
                return .response(body: Self.jsonData([
                    "status": "ok",
                    "channels": [Self.apiChannelRecord(description: description)],
                    "next_cursor": NSNull(),
                ]))
            case "/api/v2/discovery/resolve":
                return .response(body: Self.jsonData(Self.apiResolveRecord(description: description)))
            default:
                return .text(500, "unexpected")
            }
        }

        let api = APIClient(
            client: HTTPClient(protocolClasses: [FeedPoolWire.self]),
            tokenProvider: { "should-not-be-sent" },
            pinnedTokenProvider: { _, _, _ in "should-not-be-sent" },
            pinnedGenerationProvider: { 9 }
        )

        let podcasts = try await api.discoverySearchPodcastsV2(
            query: "Hello & world", country: "US", cursor: "cursor-1"
        )
        #expect(podcasts.status == .ok)
        #expect(podcasts.nextCursor == "next-1")
        let channel = try #require(podcasts.channels?.first)
        #expect(channel.description == description)
        #expect(channel.title == "  Show One  ")
        #expect(channel.appleId == 123456)
        #expect(channel.episodeCount == 42)
        #expect(channel.subscriptionRow.description == description)
        #expect(channel.subscriptionRow.categories == "Tech,Science")
        #expect(channel.subscriptionRow.email == nil)

        let episodes = try await api.discoverySearchEpisodesV2(
            query: "Hello & world", country: "US"
        )
        #expect(episodes.status == .degraded)
        #expect(episodes.nextCursor == nil)
        let episode = try #require(episodes.episodes?.first)
        #expect(episode.description == "Episode <em>notes</em> & more")
        #expect(episode.imageUrl == nil)
        #expect(episode.appleTrackId == 987654)
        #expect(episode.episodeWithChannel.episode.description == "Episode <em>notes</em> & more")
        #expect(episode.episodeWithChannel.episode.rssFeedUrl == "https://feeds.example/one.xml")

        let alternatives = try await api.discoveryAlternativesV2(
            feedURL: "https://feeds.example/one.xml",
            title: "Show One", author: "Author One", country: "GB"
        )
        #expect(alternatives.status == .ok)
        #expect(alternatives.channels?.count == 1)

        let resolved = try await api.discoveryResolveV2(
            url: "https://podcasts.apple.com/us/podcast/id123", country: "US"
        )
        let imported = try #require(resolved.podcastImportData(nowEpochMilliseconds: 99))
        #expect(imported.subscription.rssFeedUrl == "https://feeds.example/resolved.xml")
        #expect(imported.subscription.description == description)
        #expect(imported.subscription.lastUpdated == nil, "episode exists with a null pub_date")
        #expect(imported.feedEpisodes.first?.description == "Newest full notes")
        #expect(imported.feedEpisodes.first?.imageUrl == "https://cdn.example/resolved.jpg")
        #expect(imported.feedId == nil)
        #expect(imported.syncCursor == nil)

        let records = FeedPoolWire.records()
        #expect(records.count == 4)
        for record in records {
            #expect(record.token == nil, "public discovery calls never send Authorization")
        }
        let searchPodcasts = records[0]
        #expect(searchPodcasts.method == "GET")
        #expect(searchPodcasts.queryItems.map(\.name) == ["q", "country", "cursor"])
        #expect(Self.percentEncodedQuery(searchPodcasts) == "q=Hello+%26+world&country=US&cursor=cursor-1")
        #expect(searchPodcasts.timeout == 10)
        let searchEpisodes = records[1]
        #expect(searchEpisodes.queryItems.map(\.name) == ["q", "country"])
        #expect(Self.percentEncodedQuery(searchEpisodes) == "q=Hello+%26+world&country=US")
        let alternativesRecord = records[2]
        #expect(alternativesRecord.queryItems.map(\.name) == ["feed_url", "title", "author", "country"])
        #expect(Self.percentEncodedQuery(alternativesRecord) ==
            "feed_url=https%3A%2F%2Ffeeds.example%2Fone.xml&title=Show+One&author=Author+One&country=GB")
        let resolveRecordWire = records[3]
        #expect(resolveRecordWire.method == "POST")
        #expect(resolveRecordWire.headers["Content-Type"] == "application/json")
        #expect(resolveRecordWire.timeout == 15)
        let body = try JSONSerialization.jsonObject(with: resolveRecordWire.body) as? [String: String]
        #expect(body == ["url": "https://podcasts.apple.com/us/podcast/id123", "country": "US"])

        // Resolve with no newest episode uses response time.
        let noEpisode = try JSONDecoder().decode(
            DiscoveryResolveResponse.self,
            from: JSONSerialization.data(withJSONObject: [
                "status": "ok",
                "feed_url": "https://feeds.example/empty.xml",
                "channel": [
                    "title": "Empty Show", "description": "", "image_url": "",
                    "link": "", "categories": [], "author": "",
                ],
                "newest_episode": NSNull(),
            ])
        )
        let emptyImport = try #require(noEpisode.podcastImportData(nowEpochMilliseconds: 777))
        #expect(emptyImport.subscription.lastUpdated == 777)
        #expect(emptyImport.feedEpisodes.isEmpty)
        #expect(emptyImport.subscription.description == "")
    }

    @Test("Search, alternatives, resolve, and Apple Lookup canonicalize unsupported country codes")
    func countryCanonicalization() async throws {
        FeedPoolWire.reset { record in
            switch record.path {
            case "/api/v2/discovery/search/podcasts":
                return .response(body: Self.jsonData([
                    "status": "ok", "channels": [], "next_cursor": NSNull(),
                ]))
            case "/api/v2/discovery/search/episodes":
                return .response(body: Self.jsonData([
                    "status": "ok", "episodes": [], "next_cursor": NSNull(),
                ]))
            case "/api/v2/discovery/podcasts/alternatives":
                return .response(body: Self.jsonData([
                    "status": "ok", "channels": [], "next_cursor": NSNull(),
                ]))
            case "/api/v2/discovery/resolve":
                return .response(body: Self.jsonData(Self.apiResolveRecord(description: "d")))
            case "/lookup":
                return .response(body: Self.jsonData([
                    "resultCount": 0, "results": [],
                ]))
            default:
                return .text(500, "unexpected")
            }
        }
        let api = APIClient(
            client: HTTPClient(protocolClasses: [FeedPoolWire.self]),
            tokenProvider: { () async throws -> String? in nil }
        )
        _ = try await api.discoverySearchPodcastsV2(query: "q", country: "Hant")
        _ = try await api.discoverySearchEpisodesV2(query: "q", country: "TW")
        _ = try await api.discoveryAlternativesV2(
            feedURL: "https://feeds.example/one.xml", title: "Show", author: "Author", country: "HK"
        )
        _ = try await api.discoveryResolveV2(
            url: "https://podcasts.apple.com/us/podcast/id123", country: ""
        )
        let lookup = DiscoveryAppleLookupClient(
            client: HTTPClient(protocolClasses: [FeedPoolWire.self])
        )
        _ = try await lookup.lookupPodcast(appleID: 42, country: "TW")
        let records = FeedPoolWire.records()
        #expect(records.count == 5)
        for record in records {
            if let queryCountry = record.queryItems.first(where: { $0.name == "country" })?.value {
                #expect(queryCountry == "US", "unexpected country for \(record.path)")
            } else {
                let body = try JSONSerialization.jsonObject(with: record.body) as? [String: String]
                #expect(body?["country"] == "US", "unexpected country for \(record.path)")
            }
        }
    }

    @Test("Strict decoders reject malformed search pages, alternative cursors, and resolve payloads")
    func strictDecoding() async throws {
        func decodeChannels(_ object: [String: Any]) throws -> DiscoverySearchPodcastsResponse {
            try JSONDecoder().decode(
                DiscoverySearchPodcastsResponse.self,
                from: JSONSerialization.data(withJSONObject: object)
            )
        }
        func decodeEpisodes(_ object: [String: Any]) throws -> DiscoverySearchEpisodesResponse {
            try JSONDecoder().decode(
                DiscoverySearchEpisodesResponse.self,
                from: JSONSerialization.data(withJSONObject: object)
            )
        }

        #expect(throws: DecodingError.self) {
            _ = try decodeChannels([
                "status": "degraded", "channels": [], "next_cursor": NSNull(),
            ])
        }
        #expect(throws: DecodingError.self) {
            _ = try decodeChannels([
                "status": "ok", "channels": [], "next_cursor": "cursor",
            ])
        }
        #expect(throws: DecodingError.self) {
            _ = try decodeChannels([
                "status": "ok", "channels": (0..<21).map(Self.channelObject), "next_cursor": NSNull(),
            ])
        }
        #expect(throws: DecodingError.self) {
            _ = try decodeChannels([
                "status": "ok", "channels": [Self.channelObject(0)], "next_cursor": "",
            ])
        }
        #expect(throws: DecodingError.self) {
            _ = try decodeChannels(["status": "ok", "channels": [Self.channelObject(0)]])
        }
        #expect(throws: DecodingError.self) {
            _ = try decodeChannels([
                "status": "ok", "channels": [["feed_url": "x"]], "next_cursor": NSNull(),
            ])
        }
        #expect(throws: DecodingError.self) {
            _ = try decodeChannels([
                "status": "weird", "channels": [Self.channelObject(0)], "next_cursor": NSNull(),
            ])
        }
        #expect(throws: DecodingError.self) {
            _ = try decodeEpisodes([
                "status": "degraded", "episodes": [], "next_cursor": NSNull(),
            ])
        }
        #expect(throws: DecodingError.self) {
            _ = try decodeEpisodes([
                "status": "ok", "episodes": [], "next_cursor": "cursor",
            ])
        }
        #expect(throws: DecodingError.self) {
            _ = try decodeEpisodes([
                "status": "ok", "episodes": (0..<21).map(Self.episodeObject), "next_cursor": NSNull(),
            ])
        }
        #expect(throws: DecodingError.self) {
            _ = try decodeEpisodes([
                "status": "ok", "episodes": [Self.episodeObject(0)], "next_cursor": "",
            ])
        }
        #expect(throws: DecodingError.self) {
            _ = try decodeEpisodes(["status": "ok", "episodes": [Self.episodeObject(0)]])
        }
        #expect(throws: DecodingError.self) {
            _ = try decodeEpisodes([
                "status": "ok",
                "episodes": [Self.apiSearchEpisode(
                    guid: "g", enclosure: "https://cdn.example/e.mp3",
                    title: "E", pubDateMs: 1, feedURL: "https://feeds.example/x.xml",
                    enclosureURLOverride: ""
                )],
                "next_cursor": NSNull(),
            ])
        }

        // Only an episode-search row's embedded channel may carry an empty feed_url.
        let feedlessRow = Self.apiSearchEpisode(
            guid: "g", enclosure: "https://cdn.example/feedless.mp3",
            title: "Feedless", pubDateMs: 1, feedURL: "",
            appleTrackId: 904, feedlessChannel: true
        )
        let feedlessPage = try decodeEpisodes([
            "status": "ok", "episodes": [feedlessRow], "next_cursor": NSNull(),
        ])
        let feedlessEpisode = try #require(feedlessPage.episodes?.first)
        #expect(feedlessEpisode.channel.feedUrl == "")
        #expect(feedlessEpisode.enclosureUrl == "https://cdn.example/feedless.mp3")
        #expect(feedlessEpisode.appleTrackId == 904)
        let mapped = feedlessEpisode.episodeWithChannel
        #expect(mapped.episode.rssFeedUrl == nil)
        #expect(mapped.channel.rssFeedUrl == nil)
        #expect(mapped.episode.enclosureUrl == "https://cdn.example/feedless.mp3")
        #expect(mapped.episode.rssFeedUrl != mapped.episode.enclosureUrl)
        #expect(mapped.episode.title == "Feedless")
        #expect(mapped.episode.channelTitle == "Feedless Channel")

        var missingFeedChannel = Self.apiChannelRecord()
        missingFeedChannel.removeValue(forKey: "feed_url")
        var missingFeedEpisode = Self.apiSearchEpisode(
            guid: "g", enclosure: "https://cdn.example/e.mp3", title: "E",
            pubDateMs: 1, feedURL: ""
        )
        missingFeedEpisode["channel"] = missingFeedChannel
        #expect(throws: DecodingError.self) {
            _ = try decodeEpisodes([
                "status": "ok", "episodes": [missingFeedEpisode], "next_cursor": NSNull(),
            ])
        }
        var nullFeedChannel = Self.apiChannelRecord()
        nullFeedChannel["feed_url"] = NSNull()
        var nullFeedEpisode = missingFeedEpisode
        nullFeedEpisode["channel"] = nullFeedChannel
        #expect(throws: DecodingError.self) {
            _ = try decodeEpisodes([
                "status": "ok", "episodes": [nullFeedEpisode], "next_cursor": NSNull(),
            ])
        }

        var emptyFeedChannelObject = Self.channelObject(0)
        emptyFeedChannelObject["feed_url"] = ""
        #expect(throws: DecodingError.self) {
            _ = try decodeChannels([
                "status": "ok", "channels": [emptyFeedChannelObject], "next_cursor": NSNull(),
            ])
        }
        #expect(throws: DecodingError.self) {
            _ = try JSONDecoder().decode(
                DiscoveryChartsResponse.self,
                from: Self.jsonData([
                    "status": "ok",
                    "channels": [[
                        "feed_url": "", "title": "T", "description": "D",
                        "image_url": "", "link": "", "author": "",
                    ]],
                    "next_cursor": NSNull(),
                ])
            )
        }

        // Alternatives must not carry a next cursor through the API entry.
        FeedPoolWire.reset { record in
            guard record.path == "/api/v2/discovery/podcasts/alternatives" else {
                return .text(500, "unexpected")
            }
            return .response(body: Self.jsonData([
                "status": "ok", "channels": [Self.channelObject(0)], "next_cursor": "cursor",
            ]))
        }
        let api = APIClient(
            client: HTTPClient(protocolClasses: [FeedPoolWire.self]),
            tokenProvider: { nil }
        )
        await #expect(throws: Error.self) {
            _ = try await api.discoveryAlternativesV2(
                feedURL: "https://feeds.example/0.xml", title: "Show", author: "", country: "US"
            )
        }

        // Resolve shapes.
        func decodeResolve(_ object: [String: Any]) throws -> DiscoveryResolveResponse {
            try JSONDecoder().decode(
                DiscoveryResolveResponse.self,
                from: JSONSerialization.data(withJSONObject: object)
            )
        }
        #expect(throws: DecodingError.self) {
            _ = try decodeResolve([
                "status": "ok", "feed_url": "https://feeds.example/x.xml",
                "channel": [
                    "title": "T", "description": "D", "image_url": "", "link": "",
                    "categories": [], "author": "",
                ],
            ])
        }
        #expect(throws: DecodingError.self) {
            _ = try decodeResolve([
                "status": "ok", "feed_url": "",
                "channel": [
                    "title": "T", "description": "D", "image_url": "", "link": "",
                    "categories": [], "author": "",
                ],
                "newest_episode": NSNull(),
            ])
        }
        let invalidFeedURLs = [
            "   ",
            "not a url",
            "ftp://feeds.example/x.xml",
            "https://",
            "https://user:pass@feeds.example/x.xml",
            "https://podcasts.apple.com/us/podcast/id123",
            "https://itunes.apple.com/us/podcast?id=123",
            "https://www.xiaoyuzhoufm.com/podcast/abc",
            "https://xiaoyuzhoufm.com/episode/abc",
        ]
        for invalidFeedURL in invalidFeedURLs {
            #expect(throws: DecodingError.self, "rejects \(invalidFeedURL)") {
                _ = try decodeResolve([
                    "status": "ok", "feed_url": invalidFeedURL,
                    "channel": [
                        "title": "T", "description": "D", "image_url": "", "link": "",
                        "categories": [], "author": "",
                    ],
                    "newest_episode": NSNull(),
                ])
            }
        }
        let trimmedResolve = try decodeResolve([
            "status": "ok", "feed_url": "  https://feeds.example/trimmed.xml  ",
            "channel": [
                "title": "T", "description": "D", "image_url": "", "link": "",
                "categories": [], "author": "",
            ],
            "newest_episode": NSNull(),
        ])
        #expect(trimmedResolve.feedUrl == "https://feeds.example/trimmed.xml")
        #expect(DiscoveryFeedURLPolicy.validatedFeedURL("   ") == nil)
        #expect(DiscoveryFeedURLPolicy.validatedFeedURL("https://feeds.example/x.xml") == "https://feeds.example/x.xml")
        #expect(DiscoveryFeedURLPolicy.validatedFeedURL("https://podcasts.apple.com/us/podcast/id1") == nil)
        #expect(DiscoveryFeedURLPolicy.validatedFeedURL("https://www.xiaoyuzhoufm.com/podcast/a") == nil)

        #expect(throws: DecodingError.self) {
            _ = try decodeResolve(["status": "disabled"])
        }
        let notFound = try decodeResolve(["status": "not_found"])
        #expect(notFound.status == .notFound)
        #expect(notFound.podcastImportData(nowEpochMilliseconds: 1) == nil)
        let notAFeed = try decodeResolve(["status": "not_a_feed"])
        #expect(notAFeed.status == .notAFeed)
    }

    // MARK: - Search model: fallback, paging, dedupe

    @Test("First V2 failure falls back to V1; degraded data is shown without V1")
    func firstPageFallbackAndDegraded() async {
        let v1Calls = SearchV2Locked(0)
        let episodeV2Calls = SearchV2Locked(0)
        let v1Row = SubscriptionRow(rssFeedUrl: "https://v1.example/show.xml", title: "V1 Show")
        let degradedEpisode = Self.episode(1)
        let model = SearchPageViewModel(
            searchText: "decoder", country: "US",
            channelsV2: { _, _, _ in throw SearchV2Failure() },
            channelsV1: { _ in
                v1Calls.withLock { $0 += 1 }
                return [v1Row]
            },
            episodesV2: { _, _, _ in
                episodeV2Calls.withLock { $0 += 1 }
                return SearchEpisodesPage(items: [degradedEpisode], nextCursor: nil)
            },
            episodesV1: { _ in
                v1Calls.withLock { $0 += 1 }
                return []
            }
        )
        model.activate(tab: 0)
        await Self.waitUntil { model.channelsLoaded }
        #expect(model.channelsSource == .v1)
        #expect(model.channels.map(\.rssFeedUrl) == ["https://v1.example/show.xml"])
        #expect(model.channelsPhase == .loaded(count: 1))
        #expect(v1Calls.current == 1)
        #expect(episodeV2Calls.current == 0, "only the showing tab is fetched")

        model.activate(tab: 1)
        await Self.waitUntil { model.episodesLoaded }
        #expect(model.episodesSource == .v2)
        #expect(model.episodes.count == 1)
        #expect(v1Calls.current == 1, "degraded rows never fall back to V1")
        #expect(episodeV2Calls.current == 1)
    }

    @Test("Channel pages replace on first page, append at most 20 unseen rows, and stop at nil cursor")
    func channelsPaginationAndDedupe() async {
        let calls = SearchV2Locked<[String?]>([])
        let first = (0..<20).map { Self.channel($0) }
        let secondRows = Array((20..<39).map { Self.channel($0) }) + [
            Self.channel(0, feed: "https://feeds.example/0.xml"),
        ]
        let third = [
            Self.channel(40), Self.channel(41),
        ]
        let firstPage = SearchChannelsPage(rows: first, nextCursor: "cursor-1")
        let secondPage = SearchChannelsPage(rows: secondRows, nextCursor: "cursor-2")
        let thirdPage = SearchChannelsPage(rows: third, nextCursor: nil)
        let model = SearchPageViewModel(
            searchText: "show", country: "US",
            channelsV2: { _, _, cursor in
                calls.withLock { $0.append(cursor) }
                switch cursor {
                case nil: return firstPage
                case "cursor-1": return secondPage
                case "cursor-2": return thirdPage
                default: throw SearchV2Failure()
                }
            },
            channelsV1: { _ in [] },
            episodesV2: { _, _, _ in SearchEpisodesPage(items: [], nextCursor: nil) },
            episodesV1: { _ in [] }
        )
        model.activate(tab: 0)
        await Self.waitUntil { model.channelsLoaded }
        #expect(model.channels.count == 20)
        #expect(model.channelsNextCursor == "cursor-1")

        await model.loadMoreIfNeeded(tab: 0)
        #expect(model.channels.count == 39, "appends at most 20, skipping the duplicate")
        #expect(model.channelsNextCursor == "cursor-2")
        #expect(Set(model.channels.compactMap(\.title)).count == 39)

        await model.loadMoreIfNeeded(tab: 0)
        #expect(model.channels.count == 41)
        #expect(model.channelsNextCursor == nil)
        #expect(calls.current == [nil, "cursor-1", "cursor-2"])

        await model.loadMoreIfNeeded(tab: 0)
        #expect(calls.current == [nil, "cursor-1", "cursor-2"], "no request after nil cursor")
    }

    @Test("Channel dedupe uses feed URL, Apple ID, and podcast GUID identity keys")
    func channelDedupeIdentityKeys() async {
        let calls = SearchV2Locked<[String?]>([])
        let firstURL = "HTTPS://Feeds.Example:443/show.xml"
        let firstRow = Self.channel(1, feed: firstURL)
        let firstKeys = SearchDiscoveryIdentity.channelKeys(
            feedURL: firstURL, appleId: 123, podcastGuid: "GUID-ONE"
        )
        let uniqueRow = Self.channel(2)
        let secondPage = SearchChannelsPage(
            rows: [
                Self.channel(3, feed: "https://feeds.example/show.xml"),
                Self.channel(4),
                Self.channel(5),
                uniqueRow,
            ],
            identityKeys: [
                SearchDiscoveryIdentity.channelKeys(
                    feedURL: "https://feeds.example/show.xml", appleId: nil, podcastGuid: nil
                ),
                SearchDiscoveryIdentity.channelKeys(
                    feedURL: "https://feeds.example/4.xml", appleId: 123, podcastGuid: nil
                ),
                SearchDiscoveryIdentity.channelKeys(
                    feedURL: "https://feeds.example/5.xml", appleId: nil, podcastGuid: "guid-one"
                ),
                SearchDiscoveryIdentity.channelKeys(
                    feedURL: uniqueRow.rssFeedUrl ?? "", appleId: nil, podcastGuid: nil
                ),
            ],
            nextCursor: nil
        )
        let model = SearchPageViewModel(
            searchText: "show", country: "US",
            channelsV2: { _, _, cursor in
                calls.withLock { $0.append(cursor) }
                if cursor == nil {
                    return SearchChannelsPage(
                        rows: [firstRow], identityKeys: [firstKeys], nextCursor: "c1"
                    )
                }
                return secondPage
            },
            channelsV1: { _ in [] },
            episodesV2: { _, _, _ in SearchEpisodesPage(items: [], nextCursor: nil) },
            episodesV1: { _ in [] }
        )
        model.activate(tab: 0)
        await Self.waitUntil { model.channelsLoaded }
        await model.loadMoreIfNeeded(tab: 0)
        #expect(model.channels.map(\.rssFeedUrl) == [firstURL, uniqueRow.rssFeedUrl])
        #expect(model.channelsNextCursor == nil)
    }

    @Test("Episode pages keep same-guid different audio and dedupe enclosure, Apple ID, and same-feed title+date")
    func episodesPaginationAndDedupe() async {
        let calls = SearchV2Locked<[String?]>([])
        let first = (0..<20).map { Self.episode($0) }
        let firstIdentities = first.enumerated().map { index, item in
            SearchEpisodeIdentity(item: item, appleTrackId: index == 0 ? 555 : nil)
        }
        let duplicateByEnclosure = Self.episode(
            101, guid: "different-guid",
            enclosure: "HTTPS://CDN.Example:443/0.mp3"
        )
        let sameGuidDifferentAudio = Self.episode(
            102, guid: "guid-0", enclosure: "https://cdn.example/audio-alt.mp3"
        )
        let sameGuidSecondAudio = Self.episode(
            103, guid: "guid-0", enclosure: "https://cdn.example/audio-alt-2.mp3"
        )
        let duplicateByApple = Self.episode(
            104, guid: "unique-apple-guid", enclosure: "https://cdn.example/unique-apple.mp3"
        )
        let duplicateByTitleDate = Self.episode(
            105, guid: "unique-title-guid",
            enclosure: "https://cdn.example/unique-title.mp3",
            title: "  EPISODE   0 "
        )
        let otherFeedSameTitleDate = Self.episode(
            106, guid: "other-guid",
            enclosure: "https://cdn.example/other-feed.mp3",
            title: "Episode 0",
            feed: "https://feeds.example/other.xml"
        )
        let uniqueTitleDifferentDate = Self.episode(
            107, guid: "unique-date-guid",
            enclosure: "https://cdn.example/unique-date.mp3",
            title: "Episode 0", pubDate: 1_700_000_000_001
        )
        let uniqueNoDate = Self.episode(
            108, guid: "unique-nodate-guid",
            enclosure: "https://cdn.example/unique-nodate.mp3",
            title: "Episode 0", pubDate: nil
        )
        let secondItems = [
            duplicateByEnclosure, sameGuidDifferentAudio, sameGuidSecondAudio,
            duplicateByApple, duplicateByTitleDate, otherFeedSameTitleDate,
            uniqueTitleDifferentDate, uniqueNoDate,
        ]
        let secondIdentities = secondItems.map { item in
            SearchEpisodeIdentity(
                item: item,
                appleTrackId: item.episode.enclosureUrl == "https://cdn.example/unique-apple.mp3"
                    ? 555 : nil
            )
        }
        let model = SearchPageViewModel(
            searchText: "episode", country: "US",
            channelsV2: { _, _, _ in SearchChannelsPage(rows: [], nextCursor: nil) },
            channelsV1: { _ in [] },
            episodesV2: { _, _, cursor in
                calls.withLock { $0.append(cursor) }
                if cursor == nil {
                    return SearchEpisodesPage(
                        items: first, identities: firstIdentities, nextCursor: "e1"
                    )
                }
                return SearchEpisodesPage(
                    items: secondItems, identities: secondIdentities, nextCursor: nil
                )
            },
            episodesV1: { _ in [] }
        )
        model.activate(tab: 1)
        await Self.waitUntil { model.episodesLoaded }
        #expect(model.episodes.count == 20)
        await model.loadMoreIfNeeded(tab: 1)
        #expect(model.episodes.count == 25, "five distinct episodes append")
        let appended = model.episodes.dropFirst(20).compactMap(\.episode.enclosureUrl)
        #expect(appended == [
            "https://cdn.example/audio-alt.mp3",
            "https://cdn.example/audio-alt-2.mp3",
            "https://cdn.example/other-feed.mp3",
            "https://cdn.example/unique-date.mp3",
            "https://cdn.example/unique-nodate.mp3",
        ])
        #expect(model.episodesNextCursor == nil)
        #expect(calls.current == [nil, "e1"])

        // Without a differing enclosure, same-feed guid still dedupes; with
        // differing enclosures it never does.
        var state = SearchEpisodeDedupeState()
        let emptyOne = SearchEpisodeIdentity(
            feedURL: "https://feeds.example/show.xml", enclosureURL: "",
            guid: "guid-empty", appleTrackId: nil, title: "One", pubDateMs: 10
        )
        let emptyTwo = SearchEpisodeIdentity(
            feedURL: "https://feeds.example/show.xml", enclosureURL: "",
            guid: "guid-empty", appleTrackId: nil, title: "Two", pubDateMs: 11
        )
        let acceptsEmptyOne = state.accepts(emptyOne)
        let acceptsEmptyTwo = state.accepts(emptyTwo)
        #expect(acceptsEmptyOne)
        #expect(!acceptsEmptyTwo, "same guid and no differing enclosure dedupes")
        var distinctState = SearchEpisodeDedupeState()
        let audioOne = SearchEpisodeIdentity(
            feedURL: "https://feeds.example/show.xml", enclosureURL: "https://cdn.example/1.mp3",
            guid: "same-guid", appleTrackId: nil, title: "Same", pubDateMs: 10
        )
        let audioTwo = SearchEpisodeIdentity(
            feedURL: "https://feeds.example/show.xml", enclosureURL: "https://cdn.example/2.mp3",
            guid: "same-guid", appleTrackId: nil, title: "Same", pubDateMs: 10
        )
        let acceptsAudioOne = distinctState.accepts(audioOne)
        let acceptsAudioTwo = distinctState.accepts(audioTwo)
        #expect(acceptsAudioOne)
        #expect(acceptsAudioTwo, "different non-empty enclosures stay distinct")
    }

    @Test("Episode paging stops at 100 rows even if a cursor remains")
    func episodesStopAtHundred() async {
        let calls = SearchV2Locked<[String?]>([])
        let model = SearchPageViewModel(
            searchText: "episode", country: "US",
            channelsV2: { _, _, _ in SearchChannelsPage(rows: [], nextCursor: nil) },
            channelsV1: { _ in [] },
            episodesV2: { _, _, cursor in
                calls.withLock { $0.append(cursor) }
                let index = Int(cursor?.dropFirst() ?? "0") ?? 0
                let rows = (0..<20).map { Self.episode(index * 20 + $0) }
                return SearchEpisodesPage(items: rows, nextCursor: "p\(index + 1)")
            },
            episodesV1: { _ in [] }
        )
        model.activate(tab: 1)
        await Self.waitUntil { model.episodesLoaded }
        for _ in 0..<4 {
            await model.loadMoreIfNeeded(tab: 1)
        }
        #expect(model.episodes.count == 100)
        #expect(model.episodesNextCursor == nil)
        #expect(calls.current == [nil, "p1", "p2", "p3", "p4"])
        await model.loadMoreIfNeeded(tab: 1)
        #expect(calls.current.count == 5)
    }

    @Test("Channels stop at 100 even if the server offers a sixth page")
    func channelsStopAtHundred() async {
        let calls = SearchV2Locked<[String?]>([])
        let model = SearchPageViewModel(
            searchText: "show", country: "US",
            channelsV2: { _, _, cursor in
                let offset = calls.withLock { requests in
                    requests.append(cursor)
                    return (requests.count - 1) * 20
                }
                return SearchChannelsPage(
                    rows: (offset..<(offset + 20)).map { Self.channel($0) },
                    nextCursor: "after-\(offset + 20)"
                )
            },
            channelsV1: { _ in [] },
            episodesV2: { _, _, _ in throw SearchV2Failure() },
            episodesV1: { _ in [] }
        )
        model.activate(tab: 0)
        await Self.waitUntil { model.channelsLoaded }
        for total in [20, 40, 60, 80, 100] {
            #expect(model.channels.map(\.title) == (0..<total).map { "Show \($0)" })
            await model.loadMoreIfNeeded(tab: 0)
        }
        #expect(model.channels.count == 100)
        #expect(model.channelsNextCursor == nil)
        #expect(calls.current == [nil, "after-20", "after-40", "after-60", "after-80"])
    }

    @Test("Both tabs keep their own rows during cursor recovery and never request V1")
    func independentCursorRestarts() async {
        let channels = SearchV2Locked<[String?]>([])
        let episodes = SearchV2Locked<[String?]>([])
        let channelGate = SearchV2Gate()
        let episodeGate = SearchV2Gate()
        let oldChannels = (0..<20).map { Self.channel($0) }
        let oldEpisodes = (0..<20).map { Self.episode($0) }
        let model = SearchPageViewModel(
            searchText: "both", country: "US",
            channelsV2: { _, _, cursor in
                let count = channels.withLock { $0.append(cursor); return $0.count }
                if count == 1 { return SearchChannelsPage(rows: oldChannels, nextCursor: "c") }
                if cursor != nil { throw V2Error(status: 400, code: "cursor_expired", message: "expired") }
                await channelGate.wait()
                return SearchChannelsPage(rows: [Self.channel(81)], nextCursor: nil)
            },
            channelsV1: { _ in Issue.record("Unexpected V1 channels"); return [] },
            episodesV2: { _, _, cursor in
                let count = episodes.withLock { $0.append(cursor); return $0.count }
                if count == 1 { return SearchEpisodesPage(items: oldEpisodes, nextCursor: "e") }
                if cursor != nil { throw V2Error(status: 400, code: "cursor_expired", message: "expired") }
                await episodeGate.wait()
                return SearchEpisodesPage(items: [Self.episode(92)], nextCursor: nil)
            },
            episodesV1: { _ in Issue.record("Unexpected V1 episodes"); return [] }
        )
        model.activate(tab: 0)
        model.activate(tab: 1)
        await Self.waitUntil { model.channelsLoaded && model.episodesLoaded }
        let channelTask = Task { await model.loadMoreIfNeeded(tab: 0) }
        let episodeTask = Task { await model.loadMoreIfNeeded(tab: 1) }
        await Self.waitUntil { channels.current.count >= 3 && episodes.current.count >= 3 }
        #expect(channels.current == [nil, "c", nil])
        #expect(episodes.current == [nil, "e", nil])
        #expect(model.channels == oldChannels)
        #expect(model.episodes == oldEpisodes)
        await episodeGate.open()
        await episodeTask.value
        #expect(model.episodes == [Self.episode(92)])
        #expect(model.channels == oldChannels)
        await channelGate.open()
        await channelTask.value
        #expect(model.channels == [Self.channel(81)])
        #expect(model.episodes == [Self.episode(92)])
        #expect(model.channelsNextCursor == nil && model.episodesNextCursor == nil)
    }

    @Test("Late next pages for a previous query cannot alter either new result tab")
    func newQueryDiscardsBothLatePages() async throws {
        let box = try await FeedPoolTestSupport.makeContext(signedIn: false)
        defer { box.close() }
        let gate = SearchV2Gate()
        let pending = SearchV2Locked<Set<String>>([])
        let page = SearchPageViewController(context: box.context, loadCategories: { [] })
        page.setV2SearchTransport(
            channelsV2: { query, _, cursor in
                if query == "new" {
                    #expect(cursor == nil)
                    return SearchChannelsPage(rows: [Self.channel(101)], nextCursor: nil)
                }
                if cursor == nil {
                    return SearchChannelsPage(rows: (0..<20).map { Self.channel($0) }, nextCursor: "old-c")
                }
                _ = pending.withLock { $0.insert("channels") }
                await gate.wait()
                return SearchChannelsPage(rows: [Self.channel(21)], nextCursor: "late-c")
            },
            channelsV1: { _ in Issue.record("Unexpected V1 channels"); return [] },
            episodesV2: { query, _, cursor in
                if query == "new" {
                    #expect(cursor == nil)
                    return SearchEpisodesPage(items: [Self.episode(102)], nextCursor: nil)
                }
                if cursor == nil {
                    return SearchEpisodesPage(items: (0..<20).map { Self.episode($0) }, nextCursor: "old-e")
                }
                _ = pending.withLock { $0.insert("episodes") }
                await gate.wait()
                return SearchEpisodesPage(items: [Self.episode(22)], nextCursor: "late-e")
            },
            episodesV1: { _ in Issue.record("Unexpected V1 episodes"); return [] }
        )
        page.loadViewIfNeeded()
        page.search("old")
        page.selectSegmentForTests(1)
        let old = page.searchViewModelForTests
        await Self.waitUntil { old.channelsLoaded && old.episodesLoaded }
        let channelTask = Task { await old.loadMoreIfNeeded(tab: 0) }
        let episodeTask = Task { await old.loadMoreIfNeeded(tab: 1) }
        await Self.waitUntil { pending.current.count == 2 }
        #expect(pending.current == ["channels", "episodes"])
        page.search("new")
        page.selectSegmentForTests(1)
        await Self.waitUntil {
            page.searchViewModelForTests.channelsLoaded && page.searchViewModelForTests.episodesLoaded
        }
        #expect(page.searchViewModelForTests.channels == [Self.channel(101)])
        #expect(page.searchViewModelForTests.episodes == [Self.episode(102)])
        await gate.open()
        await channelTask.value
        await episodeTask.value
        let current = page.searchViewModelForTests
        #expect(current.channels == [Self.channel(101)])
        #expect(current.episodes == [Self.episode(102)])
        #expect(current.channelsNextCursor == nil && current.episodesNextCursor == nil)
    }

    @Test("Each tab allows only one in-flight next-page request")
    func singleInFlightPerTab() async {
        let gate = SearchV2Gate()
        let channelCalls = SearchV2Locked<[String?]>([])
        let episodeCalls = SearchV2Locked<[String?]>([])
        let model = SearchPageViewModel(
            searchText: "show", country: "US",
            channelsV2: { _, _, cursor in
                channelCalls.withLock { $0.append(cursor) }
                if cursor == nil {
                    return SearchChannelsPage(
                        rows: (0..<20).map { Self.channel($0) }, nextCursor: "c1"
                    )
                }
                await gate.wait()
                return SearchChannelsPage(rows: [Self.channel(20)], nextCursor: nil)
            },
            channelsV1: { _ in [] },
            episodesV2: { _, _, cursor in
                episodeCalls.withLock { $0.append(cursor) }
                if cursor == nil {
                    return SearchEpisodesPage(items: (0..<20).map { Self.episode($0) }, nextCursor: "e1")
                }
                await gate.wait()
                return SearchEpisodesPage(items: [Self.episode(20)], nextCursor: nil)
            },
            episodesV1: { _ in [] }
        )
        model.activate(tab: 0)
        model.activate(tab: 1)
        await Self.waitUntil { model.channelsLoaded && model.episodesLoaded }
        let first = Task { await model.loadMoreIfNeeded(tab: 0) }
        let episodes = Task { await model.loadMoreIfNeeded(tab: 1) }
        await Self.waitUntil { channelCalls.current.count == 2 && episodeCalls.current.count == 2 }
        let second = Task { await model.loadMoreIfNeeded(tab: 0) }
        let duplicate = Task { await model.loadMoreIfNeeded(tab: 1) }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(channelCalls.current == [nil, "c1"], "a second call is ignored while in flight")
        #expect(episodeCalls.current == [nil, "e1"])
        await gate.open()
        await first.value
        await second.value
        await episodes.value
        await duplicate.value
        #expect(model.channels.count == 21)
        #expect(model.episodes.count == 21)
        #expect(channelCalls.current == [nil, "c1"])
        #expect(episodeCalls.current == [nil, "e1"])
    }

    @Test("Later-page failures keep V2 rows and Retry retries the same cursor")
    func laterPageFailureRetry() async {
        let channelCalls = SearchV2Locked<[String?]>([])
        let v1Calls = SearchV2Locked(0)
        let episodeCalls = SearchV2Locked<[String?]>([])
        let episodeV1Calls = SearchV2Locked(0)
        let episodePage = (0..<20).map { Self.episode($0) }
        let channelPhase = SearchV2Locked(0)
        let episodePhase = SearchV2Locked(0)
        let model = SearchPageViewModel(
            searchText: "show", country: "US",
            channelsV2: { _, _, cursor in
                channelCalls.withLock { $0.append(cursor) }
                if cursor == nil {
                    return SearchChannelsPage(rows: (0..<20).map { Self.channel($0) }, nextCursor: "c1")
                }
                let attempt = channelPhase.withLock { value -> Int in
                    defer { value += 1 }
                    return value
                }
                if attempt == 0 { throw SearchV2Failure() }
                return SearchChannelsPage(rows: [Self.channel(20)], nextCursor: nil)
            },
            channelsV1: { _ in
                v1Calls.withLock { $0 += 1 }
                return []
            },
            episodesV2: { _, _, cursor in
                episodeCalls.withLock { $0.append(cursor) }
                if cursor == nil {
                    return SearchEpisodesPage(items: episodePage, nextCursor: "e1")
                }
                let attempt = episodePhase.withLock { value -> Int in
                    defer { value += 1 }
                    return value
                }
                if attempt == 0 { throw SearchV2Failure() }
                return SearchEpisodesPage(items: [Self.episode(20)], nextCursor: nil)
            },
            episodesV1: { _ in
                episodeV1Calls.withLock { $0 += 1 }
                return []
            }
        )
        model.activate(tab: 0)
        model.activate(tab: 1)
        await Self.waitUntil { model.channelsLoaded && model.episodesLoaded }
        let channelRows = model.channels
        let episodeItems = model.episodes

        await model.loadMoreIfNeeded(tab: 0)
        await model.loadMoreIfNeeded(tab: 1)
        #expect(model.channels == channelRows)
        #expect(model.episodes == episodeItems)
        #expect(model.channelsPageFailed)
        #expect(model.episodesPageFailed)
        #expect(model.channelsNextCursor == "c1")
        #expect(model.episodesNextCursor == "e1")
        #expect(v1Calls.current == 0)
        #expect(episodeV1Calls.current == 0)
        #expect(model.channelsSource == .v2)
        #expect(model.episodesSource == .v2)

        // Automatic scrolling does not retry while the failure persists.
        await model.loadMoreIfNeeded(tab: 0)
        #expect(channelCalls.current == [nil, "c1"])

        model.retry(tab: 0)
        model.retry(tab: 1)
        await Self.waitUntil {
            !model.channelsPageFailed && !model.episodesPageFailed
                && model.channels.count == 21 && model.episodes.count == 21
        }
        #expect(model.channelsPageFailed == false)
        #expect(model.episodesPageFailed == false)
        #expect(model.channels.count == 21)
        #expect(model.episodes.count == 21)
        #expect(channelCalls.current == [nil, "c1", "c1"])
        #expect(episodeCalls.current == [nil, "e1", "e1"])
        #expect(v1Calls.current == 0)
        #expect(episodeV1Calls.current == 0)
    }

    @Test("cursor_expired requires HTTP 400, restarts V2 page 1 without V1, and replaces only on success")
    func cursorExpiredRecovery() async throws {
        let calls = SearchV2Locked<[String?]>([])
        let v1Calls = SearchV2Locked(0)
        let initialRows = (0..<20).map { Self.channel($0) }
        let replacedRows = [Self.channel(50), Self.channel(51)]
        let phase = SearchV2Locked(0)
        let model = SearchPageViewModel(
            searchText: "show", country: "US",
            channelsV2: { _, _, cursor in
                calls.withLock { $0.append(cursor) }
                let current = phase.withLock { value -> Int in
                    defer { value += 1 }
                    return value
                }
                switch current {
                case 0:
                    return SearchChannelsPage(rows: initialRows, nextCursor: "c1")
                case 1:
                    #expect(cursor == "c1")
                    throw V2Error(status: 400, code: "cursor_expired", message: "expired")
                case 2:
                    #expect(cursor == nil)
                    return SearchChannelsPage(rows: replacedRows, nextCursor: "c2")
                default:
                    throw SearchV2Failure()
                }
            },
            channelsV1: { _ in
                v1Calls.withLock { $0 += 1 }
                return []
            },
            episodesV2: { _, _, _ in SearchEpisodesPage(items: [], nextCursor: nil) },
            episodesV1: { _ in [] }
        )
        model.activate(tab: 0)
        await Self.waitUntil { model.channelsLoaded }
        await model.loadMoreIfNeeded(tab: 0)
        #expect(model.channels == replacedRows)
        #expect(model.channelsSource == .v2)
        #expect(model.channelsNextCursor == "c2")
        #expect(!model.channelsPageFailed)
        #expect(v1Calls.current == 0)
        #expect(calls.current == [nil, "c1", nil])

        // Retry after a failed restart stays on V2 page 1 and keeps the old rows.
        let failCalls = SearchV2Locked<[String?]>([])
        let failV1 = SearchV2Locked(0)
        let failPhase = SearchV2Locked(0)
        let failModel = SearchPageViewModel(
            searchText: "show", country: "US",
            channelsV2: { _, _, cursor in
                failCalls.withLock { $0.append(cursor) }
                let current = failPhase.withLock { value -> Int in
                    defer { value += 1 }
                    return value
                }
                switch current {
                case 0:
                    return SearchChannelsPage(rows: initialRows, nextCursor: "c1")
                case 1:
                    throw V2Error(status: 400, code: "cursor_expired", message: "expired")
                case 2:
                    throw SearchV2Failure()
                default:
                    #expect(cursor == nil)
                    return SearchChannelsPage(rows: replacedRows, nextCursor: nil)
                }
            },
            channelsV1: { _ in
                failV1.withLock { $0 += 1 }
                return []
            },
            episodesV2: { _, _, _ in SearchEpisodesPage(items: [], nextCursor: nil) },
            episodesV1: { _ in [] }
        )
        failModel.activate(tab: 0)
        await Self.waitUntil { failModel.channelsLoaded }
        await failModel.loadMoreIfNeeded(tab: 0)
        #expect(failModel.channels == initialRows)
        #expect(failModel.channelsPageFailed)
        #expect(failV1.current == 0)
        #expect(failCalls.current == [nil, "c1", nil])

        failModel.retry(tab: 0)
        await Self.waitUntil { failModel.channels == replacedRows }
        #expect(failModel.channels == replacedRows)
        #expect(failCalls.current == [nil, "c1", nil, nil])
        #expect(failV1.current == 0)

        // A cursor_expired error with any status other than 400 is an ordinary page failure.
        let statusCalls = SearchV2Locked<[String?]>([])
        let statusV1 = SearchV2Locked(0)
        let statusPhase = SearchV2Locked(0)
        let statusModel = SearchPageViewModel(
            searchText: "show", country: "US",
            channelsV2: { _, _, cursor in
                statusCalls.withLock { $0.append(cursor) }
                let current = statusPhase.withLock { value -> Int in
                    defer { value += 1 }
                    return value
                }
                switch current {
                case 0:
                    return SearchChannelsPage(rows: initialRows, nextCursor: "c1")
                case 1:
                    throw V2Error(status: 500, code: "cursor_expired", message: "expired")
                default:
                    return SearchChannelsPage(rows: [Self.channel(60)], nextCursor: nil)
                }
            },
            channelsV1: { _ in
                statusV1.withLock { $0 += 1 }
                return []
            },
            episodesV2: { _, _, _ in SearchEpisodesPage(items: [], nextCursor: nil) },
            episodesV1: { _ in [] }
        )
        statusModel.activate(tab: 0)
        await Self.waitUntil { statusModel.channelsLoaded }
        await statusModel.loadMoreIfNeeded(tab: 0)
        #expect(statusModel.channels == initialRows)
        #expect(statusModel.channelsPageFailed)
        statusModel.retry(tab: 0)
        await Self.waitUntil { statusModel.channels.count == 21 }
        #expect(statusCalls.current == [nil, "c1", "c1"])
        #expect(statusV1.current == 0)
    }

    @Test("Country changes reset cursors, reload only started tabs, and drop stale responses")
    func countryChangeDropsStale() async {
        let gate = SearchV2Gate()
        let calls = SearchV2Locked<[SearchV2Call]>([])
        let episodeCalls = SearchV2Locked<[SearchV2Call]>([])
        let model = SearchPageViewModel(
            searchText: "show", country: "us",
            channelsV2: { query, country, cursor in
                calls.withLock {
                    $0.append(SearchV2Call(query: query, country: country, cursor: cursor))
                }
                if country == "US" {
                    await gate.wait()
                    return SearchChannelsPage(
                        rows: [Self.channel(1, title: "US Show")], nextCursor: "us-cursor"
                    )
                }
                return SearchChannelsPage(
                    rows: [Self.channel(2, title: "GB Show")], nextCursor: "gb-cursor"
                )
            },
            channelsV1: { _ in [] },
            episodesV2: { query, country, cursor in
                episodeCalls.withLock {
                    $0.append(SearchV2Call(query: query, country: country, cursor: cursor))
                }
                return SearchEpisodesPage(items: [Self.episode(1)], nextCursor: nil)
            },
            episodesV1: { _ in [] }
        )
        #expect(model.country == "US")
        model.activate(tab: 0)
        await Self.waitUntil { calls.current.count == 1 }
        #expect(model.channelsLoading)

        model.countryDidChange(to: "gb")
        #expect(model.country == "GB")
        await Self.waitUntil { model.channelsLoaded && model.channels.count == 1 }
        #expect(model.channels.first?.title == "GB Show")
        await gate.open()
        try? await Task.sleep(for: .milliseconds(80))
        #expect(model.channels.first?.title == "GB Show", "late US response is dropped")
        #expect(model.channelsNextCursor == "gb-cursor")
        #expect(calls.current.map(\.country) == ["US", "GB"])
        #expect(calls.current.map(\.cursor) == [nil, nil])
        #expect(episodeCalls.current.isEmpty, "unstarted tab waits until selected")

        model.activate(tab: 1)
        await Self.waitUntil { model.episodesLoaded }
        #expect(episodeCalls.current.count == 1)
        #expect(episodeCalls.current.first?.country == "GB")

        // Changing country resets both started tabs and clears old cursors.
        model.countryDidChange(to: "US")
        await Self.waitUntil { calls.current.count == 3 && episodeCalls.current.count == 2 }
        #expect(calls.current.last?.country == "US")
        #expect(calls.current.last?.cursor == nil)
        #expect(episodeCalls.current.last?.country == "US")
        #expect(episodeCalls.current.last?.cursor == nil)
        await gate.open()
    }

    @Test("SearchPageViewModel canonicalizes invalid initial and changed country codes")
    func invalidCountryCanonicalization() async {
        let calls = SearchV2Locked<[SearchV2Call]>([])
        let model = SearchPageViewModel(
            searchText: "show", country: "Hant",
            channelsV2: { query, country, cursor in
                calls.withLock {
                    $0.append(SearchV2Call(query: query, country: country, cursor: cursor))
                }
                return SearchChannelsPage(
                    rows: [Self.channel(1, title: "US Show")], nextCursor: nil
                )
            },
            channelsV1: { _ in [] },
            episodesV2: { _, _, _ in
                SearchEpisodesPage(items: [], nextCursor: nil)
            },
            episodesV1: { _ in [] }
        )
        #expect(model.country == "US")
        model.activate(tab: 0)
        await Self.waitUntil { calls.current.count == 1 }
        #expect(calls.current.first?.country == "US")

        model.countryDidChange(to: "Hant")
        model.countryDidChange(to: "TW")
        model.countryDidChange(to: "")
        #expect(model.country == "US")
        #expect(calls.current.count == 1)

        model.countryDidChange(to: " gb ")
        #expect(model.country == "GB")
        await Self.waitUntil { calls.current.count == 2 }
        #expect(calls.current.last?.country == "GB")
    }

    @Test("Strict page validation rejects malformed pages before applying or appending")
    func modelValidatesInjectedPages() async {
        let v1Calls = SearchV2Locked(0)
        let malformed = SearchChannelsPage(
            rows: (0..<21).map { Self.channel($0) }, nextCursor: nil
        )
        let model = SearchPageViewModel(
            searchText: "show", country: "US",
            channelsV2: { _, _, _ in malformed },
            channelsV1: { _ in
                v1Calls.withLock { $0 += 1 }
                return [Self.channel(99, title: "V1 Fallback")]
            },
            episodesV2: { _, _, _ in
                SearchEpisodesPage(items: [Self.episode(1)], nextCursor: "e1")
            },
            episodesV1: { _ in [] }
        )
        model.activate(tab: 0)
        await Self.waitUntil { model.channelsLoaded }
        #expect(model.channelsSource == .v1)
        #expect(model.channels.first?.title == "V1 Fallback")
        #expect(v1Calls.current == 1)

        // A malformed later page keeps rows and surfaces Retry, never V1.
        let nextModel = SearchPageViewModel(
            searchText: "show", country: "US",
            channelsV2: { _, _, cursor in
                if cursor == nil {
                    return SearchChannelsPage(
                        rows: (0..<20).map { Self.channel($0) }, nextCursor: "c1"
                    )
                }
                return SearchChannelsPage(rows: [], nextCursor: "should-not-be-here")
            },
            channelsV1: { _ in
                v1Calls.withLock { $0 += 1 }
                return []
            },
            episodesV2: { _, _, _ in SearchEpisodesPage(items: [], nextCursor: nil) },
            episodesV1: { _ in [] }
        )
        nextModel.activate(tab: 0)
        await Self.waitUntil { nextModel.channelsLoaded }
        let rows = nextModel.channels
        await nextModel.loadMoreIfNeeded(tab: 0)
        #expect(nextModel.channels == rows)
        #expect(nextModel.channelsPageFailed)
        #expect(v1Calls.current == 1)
    }

    @Test("Device Apple Lookup sends the exact public lookup request and validates records")
    func appleLookupClient() async throws {
        FeedPoolWire.reset { record in
            guard record.url.host == "itunes.apple.com", record.path == "/lookup" else {
                return .text(500, "unexpected endpoint")
            }
            let id = record.queryItems.first { $0.name == "id" }?.value ?? ""
            if id == "42" {
                return .response(body: Self.jsonData([
                    "resultCount": 2,
                    "results": [
                        ["trackId": 99, "feedUrl": "https://wrong.example/feed.xml"],
                        [
                            "trackId": 42,
                            "trackName": "Looked Up Show",
                            "collectionName": "Looked Up Show",
                            "feedUrl": "https://feeds.example/looked-up.xml",
                            "artworkUrl600": "https://cdn.example/600.jpg",
                            "artworkUrl100": "https://cdn.example/100.jpg",
                            "trackViewUrl": "https://podcasts.apple.com/show/id42",
                            "artistName": "Lookup Author",
                            "description": "Lookup description",
                            "trackCount": 12,
                            "genres": ["Tech", "News"],
                        ],
                    ],
                ]))
            }
            if id == "43" {
                return .response(body: Self.jsonData([
                    "resultCount": 1,
                    "results": [
                        [
                            "trackId": 43,
                            "trackName": "Bad Feed Show",
                            "feedUrl": "javascript:alert(1)",
                        ],
                    ],
                ]))
            }
            if id == "44" {
                return .response(body: Self.jsonData([
                    "resultCount": 1,
                    "results": [
                        [
                            "trackId": 44,
                            "trackName": "Directory Show",
                            "feedUrl": "https://podcasts.apple.com/us/podcast/id44",
                        ],
                    ],
                ]))
            }
            if id == "45" {
                return .response(body: Self.jsonData([
                    "resultCount": 1,
                    "results": [
                        [
                            "trackId": "+45",
                            "trackName": "Plus String Show",
                            "feedUrl": "https://feeds.example/plus.xml",
                        ],
                    ],
                ]))
            }
            if id == "46" {
                return .response(body: Self.jsonData([
                    "resultCount": 1,
                    "results": [
                        [
                            "trackId": 46,
                            "trackName": "Trimmed Feed Show",
                            "feedUrl": "  https://feeds.example/trimmed.xml  ",
                        ],
                    ],
                ]))
            }
            if id == "47" {
                return .response(body: Self.jsonData([
                    "resultCount": 1,
                    "results": [
                        [
                            "trackId": 47,
                            "trackName": "Xiaoyuzhou Directory Show",
                            "feedUrl": "https://www.xiaoyuzhoufm.com/podcast/abc",
                        ],
                    ],
                ]))
            }
            if id == "9223372036854775807" {
                return .text(200, #"{"results":[{"trackId":9223372036854775807,"feedUrl":"https://feeds.example/huge.xml"}]}"#)
            }
            return .text(503, "down")
        }

        let client = DiscoveryAppleLookupClient(
            client: HTTPClient(protocolClasses: [FeedPoolWire.self])
        )
        let podcast = try #require(await client.lookupPodcast(appleID: 42, country: "gb"))
        #expect(podcast.appleId == 42)
        #expect(podcast.feedUrl == "https://feeds.example/looked-up.xml")
        #expect(podcast.title == "Looked Up Show")
        #expect(podcast.author == "Lookup Author")
        #expect(podcast.description == "Lookup description")
        #expect(podcast.imageUrl == "https://cdn.example/600.jpg")
        #expect(podcast.link == "https://podcasts.apple.com/show/id42")
        #expect(podcast.episodeCount == 12)
        #expect(podcast.genres == ["Tech", "News"])

        let records = FeedPoolWire.records()
        #expect(records.count == 1)
        let record = records[0]
        #expect(record.method == "GET")
        #expect(record.url.scheme == "https")
        #expect(record.url.port == nil)
        #expect(record.queryItems.map(\.name) == ["id", "country", "entity"])
        #expect(record.queryItems.map(\.value) == ["42", "GB", "podcast"])
        #expect(record.timeout == 10)
        #expect(record.token == nil)
        #expect(!record.headers.keys.contains { $0.lowercased() == "authorization" })

        // Non-http(s), directory, blank, and non-ASCII/huge ids are rejected.
        let badFeed = try #require(await client.lookupPodcast(appleID: 43, country: "US"))
        #expect(badFeed.feedUrl == nil)
        let directoryFeed = try #require(await client.lookupPodcast(appleID: 44, country: "US"))
        #expect(directoryFeed.feedUrl == nil)
        let trimmedFeed = try #require(await client.lookupPodcast(appleID: 46, country: "US"))
        #expect(trimmedFeed.feedUrl == "https://feeds.example/trimmed.xml")
        let xiaoyuzhouDirectory = try #require(await client.lookupPodcast(appleID: 47, country: "US"))
        #expect(xiaoyuzhouDirectory.feedUrl == nil)
        let plusStringResult = try? await client.lookupPodcast(appleID: 45, country: "US")
        #expect(plusStringResult == nil)
        let huge = try? await client.lookupPodcast(appleID: Int64.max, country: "US")
        #expect(huge == nil)

        // Invalid ids never issue a request; unsupported countries fall back to US.
        let countBefore = FeedPoolWire.records().count
        do {
            _ = try await client.lookupPodcast(appleID: 0, country: "US")
            Issue.record("invalid id must throw")
        } catch let error as DiscoveryAppleLookupError {
            #expect(error == .invalidRequest)
        }
        #expect(FeedPoolWire.records().count == countBefore)
        for invalidCountry in ["USA", "Hant", "TW", ""] {
            let fallback = try #require(
                await client.lookupPodcast(appleID: 42, country: invalidCountry)
            )
            #expect(fallback.appleId == 42)
            let fallbackRecord = try #require(FeedPoolWire.records().last)
            #expect(fallbackRecord.queryItems.map(\.value) == ["42", "US", "podcast"])
        }
        #expect(FeedPoolWire.records().count == countBefore + 4)

        // HTTP and malformed responses surface typed errors.
        FeedPoolWire.resetHandler { _ in .text(503, "down") }
        do {
            _ = try await client.lookupPodcast(appleID: 42, country: "US")
            Issue.record("503 must throw")
        } catch let error as DiscoveryAppleLookupError {
            #expect(error == .httpStatus(503))
        }
        FeedPoolWire.resetHandler { _ in .text(200, "not json") }
        do {
            _ = try await client.lookupPodcast(appleID: 42, country: "US")
            Issue.record("malformed body must throw")
        } catch let error as DiscoveryAppleLookupError {
            #expect(error == .invalidResponse)
        }
    }

    @Test("Search page keeps V2 rows and shows its Retry bar after a later-page failure")
    func searchPageRetryBarUI() async throws {
        let box = try await FeedPoolTestSupport.makeContext(signedIn: false)
        defer { box.close() }
        let calls = SearchV2Locked<[String?]>([])
        let phase = SearchV2Locked(0)
        let page = SearchPageViewController(context: box.context, loadCategories: { [] })
        page.setV2SearchTransport(
            channelsV2: { _, _, cursor in
                calls.withLock { $0.append(cursor) }
                if cursor == nil {
                    return SearchChannelsPage(
                        rows: (0..<20).map { Self.channel($0) }, nextCursor: "c1"
                    )
                }
                let attempt = phase.withLock { value -> Int in
                    defer { value += 1 }
                    return value
                }
                if attempt == 0 { throw SearchV2Failure() }
                return SearchChannelsPage(rows: [Self.channel(20)], nextCursor: nil)
            },
            channelsV1: { _ in [] },
            episodesV2: { _, _, _ in SearchEpisodesPage(items: [], nextCursor: nil) },
            episodesV1: { _ in [] }
        )
        let window = Self.makeWindow()
        window.rootViewController = Self.wrap(page)
        window.makeKeyAndVisible()
        page.loadViewIfNeeded()
        page.search("show")
        await Self.waitUntil { page.searchViewModelForTests.channelsLoaded }
        #expect(page.searchViewModelForTests.channels.count == 20)

        await page.searchViewModelForTests.loadMoreIfNeeded(tab: 0)
        #expect(page.searchViewModelForTests.channelsPageFailed)
        await Self.waitUntil {
            guard let button = Self.button("search-channels-retry", in: page.view) else { return false }
            return Self.isOnScreen(button)
        }
        let retry = try #require(Self.button("search-channels-retry", in: page.view))
        #expect(Self.isOnScreen(retry))
        #expect(page.searchViewModelForTests.channels.count == 20)

        retry.sendActions(for: .touchUpInside)
        await Self.waitUntil {
            page.searchViewModelForTests.channels.count == 21
                && !page.searchViewModelForTests.channelsPageFailed
        }
        #expect(page.searchViewModelForTests.channels.count == 21)
        #expect(calls.current == [nil, "c1", "c1"])

        await Self.waitUntil {
            guard let button = Self.button("search-channels-retry", in: page.view) else { return true }
            return !Self.isOnScreen(button)
        }
        if let button = Self.button("search-channels-retry", in: page.view) {
            #expect(!Self.isOnScreen(button))
        }
        window.isHidden = true
    }

    @Test("Search page updates both tabs' country from the Charts country notification")
    func searchPageCountryNotification() async throws {
        let box = try await FeedPoolTestSupport.makeContext(signedIn: false)
        defer { box.close() }
        let channelCountries = SearchV2Locked<[String]>([])
        let episodeCountries = SearchV2Locked<[String]>([])
        let page = SearchPageViewController(context: box.context, loadCategories: { [] })
        page.setV2SearchTransport(
            channelsV2: { _, country, _ in
                channelCountries.withLock { $0.append(country) }
                return SearchChannelsPage(rows: [Self.channel(1)], nextCursor: nil)
            },
            channelsV1: { _ in [] },
            episodesV2: { _, country, _ in
                episodeCountries.withLock { $0.append(country) }
                return SearchEpisodesPage(items: [Self.episode(1)], nextCursor: nil)
            },
            episodesV1: { _ in [] }
        )
        let window = Self.makeWindow()
        window.rootViewController = Self.wrap(page)
        window.makeKeyAndVisible()
        page.loadViewIfNeeded()
        page.search("show")
        await Self.waitUntil { page.searchViewModelForTests.channelsLoaded }
        #expect(channelCountries.current == ["US"])
        #expect(episodeCountries.current.isEmpty)

        var settings = box.context.settingsBox.current
        settings.countryCode = "GB"
        box.context.settingsBox.update(settings)
        NotificationCenter.default.post(
            name: SettingsCoordinator.countryCodeDidChange, object: nil,
            userInfo: [SettingsCoordinator.countryCodeKey: "GB"]
        )
        await Self.waitUntil {
            channelCountries.current.last == "GB" && page.searchViewModelForTests.channelsLoaded
        }
        #expect(channelCountries.current == ["US", "GB"])
        #expect(episodeCountries.current.isEmpty, "the unstarted tab waits for selection")
        page.selectSegmentForTests(1)
        await Self.waitUntil { episodeCountries.current == ["GB"] }
        #expect(episodeCountries.current == ["GB"])
        window.isHidden = true
    }

    @Test("Discovery queries encode literal plus as %2B and spaces as +")
    func queryPlusEncoding() async throws {
        FeedPoolWire.reset { record in
            switch record.path {
            case "/api/v2/discovery/search/podcasts":
                return .response(body: Self.jsonData([
                    "status": "ok", "channels": [], "next_cursor": NSNull(),
                ]))
            case "/api/v2/discovery/podcasts/alternatives":
                return .response(body: Self.jsonData([
                    "status": "ok", "channels": [], "next_cursor": NSNull(),
                ]))
            default:
                return .text(500, "unexpected")
            }
        }
        let api = APIClient(
            client: HTTPClient(protocolClasses: [FeedPoolWire.self]),
            tokenProvider: { nil }
        )
        _ = try await api.discoverySearchPodcastsV2(query: "C++", country: "US")
        _ = try await api.discoveryAlternativesV2(
            feedURL: "https://feeds.example/feed+plus.xml",
            title: "A+B C", author: "x+y", country: "US"
        )
        let records = FeedPoolWire.records()
        #expect(records.count == 2)
        #expect(Self.percentEncodedQuery(records[0]) == "q=C%2B%2B&country=US")
        #expect(Self.percentEncodedQuery(records[1]) ==
            "feed_url=https%3A%2F%2Ffeeds.example%2Ffeed%2Bplus.xml&title=A%2BB+C&author=x%2By&country=US")
    }

    @Test("Identity normalization keeps scheme and trailing slash, drops default ports, and lowercases host and podcast GUID")
    func identityNormalization() {
        #expect(SearchDiscoveryIdentity.normalizedURLKey("HTTP://Example.COM:80/feed")
            == "http://example.com/feed")
        #expect(SearchDiscoveryIdentity.normalizedURLKey("https://Example.com:443/feed/")
            == "https://example.com/feed/")
        #expect(SearchDiscoveryIdentity.normalizedURLKey("http://example.com/feed")
            != SearchDiscoveryIdentity.normalizedURLKey("https://example.com/feed"))
        #expect(SearchDiscoveryIdentity.normalizedURLKey("https://example.com/feed")
            != SearchDiscoveryIdentity.normalizedURLKey("https://example.com/feed/"))
        #expect(SearchDiscoveryIdentity.normalizedURLKey("https://Example.COM:8443/Path?q=1#frag")
            == "https://example.com:8443/Path?q=1")
        let keys = SearchDiscoveryIdentity.channelKeys(
            feedURL: "HTTPS://Feeds.Example:443/Feed",
            appleId: nil, podcastGuid: "  GUID-Foo  "
        )
        #expect(keys == ["feed:https://feeds.example/Feed", "guid:guid-foo"])
    }

    @Test("Real API decoding keeps same-guid different audio and dedupes same-page, cross-page, and same-feed title+date")
    func realAPIEpisodeDedupe() async throws {
        FeedPoolWire.reset { record in
            guard record.path == "/api/v2/discovery/search/episodes" else {
                return .text(500, "unexpected")
            }
            let cursor = record.queryItems.first { $0.name == "cursor" }?.value
            if cursor == nil {
                return .response(body: Self.jsonData([
                    "status": "ok",
                    "episodes": [
                        Self.apiSearchEpisode(
                            guid: "same-guid", enclosure: "https://cdn.example/a.mp3",
                            title: "Episode", pubDateMs: 100,
                            feedURL: "https://Feeds.Example:443/show.xml"
                        ),
                        Self.apiSearchEpisode(
                            guid: "g2", enclosure: "https://cdn.example/b.mp3",
                            title: "Trailer", pubDateMs: 200,
                            feedURL: "https://feeds.example/show.xml"
                        ),
                        Self.apiSearchEpisode(
                            guid: "g3", enclosure: "https://cdn.example/c.mp3",
                            title: "Trailer", pubDateMs: 200,
                            feedURL: "https://feeds.example/other.xml"
                        ),
                        // Same-page duplicate: same feed + normalized enclosure.
                        Self.apiSearchEpisode(
                            guid: "dup-page", enclosure: "HTTPS://CDN.Example:443/a.mp3",
                            title: "Episode copy", pubDateMs: 101,
                            feedURL: "https://feeds.example/show.xml"
                        ),
                    ],
                    "next_cursor": "e1",
                ]))
            }
            return .response(body: Self.jsonData([
                "status": "ok",
                "episodes": [
                    // Cross-page duplicate of the second row's enclosure.
                    Self.apiSearchEpisode(
                        guid: "cross-page", enclosure: "https://cdn.example/b.mp3",
                        title: "Cross page copy", pubDateMs: 201,
                        feedURL: "https://feeds.example/show.xml"
                    ),
                    // Same feed + guid, different audio: kept (same title/date too).
                    Self.apiSearchEpisode(
                        guid: "same-guid", enclosure: "https://cdn.example/a-2.mp3",
                        title: "Episode", pubDateMs: 100,
                        feedURL: "https://feeds.example/show.xml"
                    ),
                    // Same feed normalized title + release date: deduped.
                    Self.apiSearchEpisode(
                        guid: "g4", enclosure: "https://cdn.example/d.mp3",
                        title: "  TRAILER ", pubDateMs: 200,
                        feedURL: "https://feeds.example/show.xml"
                    ),
                    // Same title + date on another feed: kept.
                    Self.apiSearchEpisode(
                        guid: "g5", enclosure: "https://cdn.example/e.mp3",
                        title: "Trailer", pubDateMs: 200,
                        feedURL: "https://feeds.example/third.xml"
                    ),
                ],
                "next_cursor": NSNull(),
            ]))
        }
        let api = APIClient(
            client: HTTPClient(protocolClasses: [FeedPoolWire.self]),
            tokenProvider: { nil }
        )
        let model = SearchPageViewModel(searchText: "episode", api: api, country: "US")
        model.activate(tab: 1)
        await Self.waitUntil { model.episodesLoaded }
        #expect(model.episodes.map(\.episode.enclosureUrl) == [
            "https://cdn.example/a.mp3",
            "https://cdn.example/b.mp3",
            "https://cdn.example/c.mp3",
        ])
        await model.loadMoreIfNeeded(tab: 1)
        #expect(model.episodes.map(\.episode.enclosureUrl) == [
            "https://cdn.example/a.mp3",
            "https://cdn.example/b.mp3",
            "https://cdn.example/c.mp3",
            "https://cdn.example/a-2.mp3",
            "https://cdn.example/e.mp3",
        ])
        #expect(model.episodesNextCursor == nil)
        #expect(FeedPoolWire.records().count == 2)
    }

    @Test("Episode search accepts mixed pool and Apple rows whose embedded channel has an empty feed URL")
    func mixedEpisodeSearchWithFeedlessAppleRows() async throws {
        let v1Calls = SearchV2Locked(0)
        let episodeCalls = SearchV2Locked<[String?]>([])
        let poolFeed = "https://feeds.example/pool.xml"
        FeedPoolWire.reset { record in
            guard record.path == "/api/v2/discovery/search/episodes" else {
                return .text(500, "unexpected")
            }
            let cursor = record.queryItems.first { $0.name == "cursor" }?.value
            episodeCalls.withLock { $0.append(cursor) }
            if cursor == nil {
                let poolRows = (0..<18).map { index in
                    Self.apiSearchEpisode(
                        guid: "pool-guid-\(index)",
                        enclosure: "https://cdn.example.com/pool-\(index).mp3",
                        title: "Pool \(index)", pubDateMs: 1_000 + Int64(index),
                        feedURL: poolFeed, feedlessChannel: false
                    )
                }
                let feedless = Self.apiFeedlessAppleEpisode(
                    appleTrackId: 904,
                    enclosure: "https://cdn.example.com/feedless.mp3",
                    title: "Feedless 904"
                )
                let duplicateEnclosure = Self.apiFeedlessAppleEpisode(
                    appleTrackId: 999,
                    enclosure: "https://CDN.Example.com/feedless.mp3",
                    title: "Feedless enclosure copy"
                )
                return .response(body: Self.jsonData([
                    "status": "ok",
                    "episodes": poolRows + [feedless, duplicateEnclosure],
                    "next_cursor": "episodes-2",
                ]))
            }
            #expect(cursor == "episodes-2")
            return .response(body: Self.jsonData([
                "status": "ok",
                "episodes": [
                    Self.apiSearchEpisode(
                        guid: "pool-guid-18", enclosure: "https://cdn.example.com/pool-18.mp3",
                        title: "Pool 18", pubDateMs: 1_018, feedURL: poolFeed
                    ),
                    Self.apiSearchEpisode(
                        guid: "pool-guid-19", enclosure: "https://cdn.example.com/pool-19.mp3",
                        title: "Pool 19", pubDateMs: 1_019, feedURL: poolFeed
                    ),
                    Self.apiFeedlessAppleEpisode(
                        appleTrackId: 905,
                        enclosure: "https://cdn.example.com/feedless-905.mp3",
                        title: "Feedless 905"
                    ),
                    Self.apiFeedlessAppleEpisode(
                        appleTrackId: 904,
                        enclosure: "https://cdn.example.com/feedless-904-copy.mp3",
                        title: "Feedless 904 copy"
                    ),
                    Self.apiFeedlessAppleEpisode(
                        appleTrackId: 1001,
                        enclosure: "https://CDN.Example.com/feedless.mp3",
                        title: "Feedless cross-page enclosure copy"
                    ),
                ],
                "next_cursor": NSNull(),
            ]))
        }
        let api = APIClient(
            client: HTTPClient(protocolClasses: [FeedPoolWire.self]),
            tokenProvider: { nil }
        )
        let model = SearchPageViewModel(
            searchText: "xue", country: "US",
            channelsV2: { _, _, _ in SearchChannelsPage(rows: [], nextCursor: nil) },
            channelsV1: { _ in throw SearchV2Failure() },
            episodesV2: { query, country, cursor in
                let response = try await api.discoverySearchEpisodesV2(
                    query: query, country: country, cursor: cursor
                )
                guard response.status.isData, let raw = response.episodes,
                      DiscoverySearchEpisodesResponse.isValidPage(
                          status: response.status, episodes: raw, nextCursor: response.nextCursor
                      )
                else { throw SearchPageProviderError.unavailable }
                return SearchEpisodesPage(
                    items: raw.map(\.episodeWithChannel),
                    identities: raw.map { SearchEpisodeIdentity(episode: $0) },
                    nextCursor: response.nextCursor
                )
            },
            episodesV1: { _ in
                v1Calls.withLock { $0 += 1 }
                return []
            }
        )
        model.activate(tab: 1)
        await Self.waitUntil { model.episodesLoaded }
        #expect(v1Calls.current == 0)
        #expect(model.episodesSource == .v2)
        #expect(model.episodes.count == 19)
        #expect(model.episodesNextCursor == "episodes-2")
        #expect(model.episodes.prefix(18).map(\.episode.title) == (0..<18).map { "Pool \($0)" })
        #expect(model.episodes.prefix(18).allSatisfy {
            $0.episode.rssFeedUrl == poolFeed && $0.channel.rssFeedUrl == poolFeed
        })
        let feedless = model.episodes[18]
        #expect(feedless.episode.title == "Feedless 904")
        #expect(feedless.episode.enclosureUrl == "https://cdn.example.com/feedless.mp3")
        #expect(feedless.episode.rssFeedUrl == nil)
        #expect(feedless.channel.rssFeedUrl == nil)
        #expect(feedless.episode.rssFeedUrl != feedless.episode.enclosureUrl)
        #expect(feedless.channel.title == "Feedless Channel")
        #expect(feedless.episode.channelTitle == "Feedless Channel")
        #expect(model.episodes.map(\.episode.title).contains("Feedless enclosure copy") == false)

        await model.loadMoreIfNeeded(tab: 1)
        #expect(v1Calls.current == 0)
        #expect(episodeCalls.current == [nil, "episodes-2"])
        #expect(model.episodes.count == 22)
        #expect(model.episodesNextCursor == nil)
        #expect(model.episodes.suffix(3).map(\.episode.title) == [
            "Pool 18", "Pool 19", "Feedless 905",
        ])
        let secondFeedless = try #require(model.episodes.last)
        #expect(secondFeedless.episode.title == "Feedless 905")
        #expect(secondFeedless.episode.enclosureUrl == "https://cdn.example.com/feedless-905.mp3")
        #expect(secondFeedless.episode.rssFeedUrl == nil)
        #expect(secondFeedless.channel.rssFeedUrl == nil)
        #expect(model.episodes.map(\.episode.title).contains("Feedless 904 copy") == false)
        #expect(model.episodes.map(\.episode.title).contains("Feedless cross-page enclosure copy") == false)
        let records = FeedPoolWire.records()
        #expect(records.count == 2)
        #expect(records.map { $0.path } == [
            "/api/v2/discovery/search/episodes", "/api/v2/discovery/search/episodes",
        ])
        #expect(records.map { $0.queryItems.first { $0.name == "cursor" }?.value } == [nil, "episodes-2"])
    }

    @Test("Fast tab switches do not duplicate an in-flight first page, while failure retry still works")
    func tabActivationSingleFirstPage() async {
        let gate = SearchV2Gate()
        let channelCalls = SearchV2Locked<[String?]>([])
        let model = SearchPageViewModel(
            searchText: "q", country: "US",
            channelsV2: { _, _, cursor in
                channelCalls.withLock { $0.append(cursor) }
                await gate.wait()
                return SearchChannelsPage(rows: [Self.channel(0)], nextCursor: nil)
            },
            channelsV1: { _ in [] },
            episodesV2: { _, _, _ in SearchEpisodesPage(items: [], nextCursor: nil) },
            episodesV1: { _ in [] }
        )
        model.activate(tab: 0)
        await Self.waitUntil { channelCalls.current == [nil] }
        model.activate(tab: 1)
        await Self.waitUntil { model.episodesLoaded }
        model.activate(tab: 0)
        model.activate(tab: 1)
        model.activate(tab: 0)
        try? await Task.sleep(for: .milliseconds(50))
        #expect(channelCalls.current == [nil])
        #expect(model.channelsLoading)
        await gate.open()
        await Self.waitUntil { model.channelsLoaded }
        #expect(channelCalls.current == [nil])
        #expect(model.channels.count == 1)

        // A failed first page remains retryable (V2 then succeeds).
        let attempts = SearchV2Locked(0)
        let failureModel = SearchPageViewModel(
            searchText: "q", country: "US",
            channelsV2: { _, _, _ in
                let attempt = attempts.withLock { value -> Int in
                    defer { value += 1 }
                    return value
                }
                if attempt == 0 { throw SearchV2Failure() }
                return SearchChannelsPage(rows: [Self.channel(7)], nextCursor: nil)
            },
            channelsV1: { _ in throw SearchV2Failure() },
            episodesV2: { _, _, _ in SearchEpisodesPage(items: [], nextCursor: nil) },
            episodesV1: { _ in [] }
        )
        failureModel.activate(tab: 0)
        await Self.waitUntil { failureModel.channelsFailed && !failureModel.channelsLoading }
        #expect(attempts.current == 1)
        failureModel.retry(tab: 0)
        await Self.waitUntil { failureModel.channelsLoaded }
        #expect(failureModel.channels.first?.title == "Show 7")
        #expect(attempts.current == 2)
    }

    @Test("cursor_expired recovery allows only one page-1 restart while in flight")
    func cursorRecoverySingleFirstPage() async {
        let gate = SearchV2Gate()
        let calls = SearchV2Locked<[String?]>([])
        let phase = SearchV2Locked(0)
        let initialRows = (0..<20).map { Self.channel($0) }
        let replacement = [Self.channel(50), Self.channel(51)]
        let model = SearchPageViewModel(
            searchText: "q", country: "US",
            channelsV2: { _, _, cursor in
                calls.withLock { $0.append(cursor) }
                let current = phase.withLock { value -> Int in
                    defer { value += 1 }
                    return value
                }
                switch current {
                case 0:
                    return SearchChannelsPage(rows: initialRows, nextCursor: "c1")
                case 1:
                    throw V2Error(status: 400, code: "cursor_expired", message: "expired")
                case 2:
                    await gate.wait()
                    return SearchChannelsPage(rows: replacement, nextCursor: nil)
                default:
                    return SearchChannelsPage(rows: [Self.channel(99)], nextCursor: nil)
                }
            },
            channelsV1: { _ in [] },
            episodesV2: { _, _, _ in SearchEpisodesPage(items: [], nextCursor: nil) },
            episodesV1: { _ in [] }
        )
        model.activate(tab: 0)
        await Self.waitUntil { model.channelsLoaded }
        let recovery = Task { await model.loadMoreIfNeeded(tab: 0) }
        await Self.waitUntil { calls.current.count == 3 }
        model.retry(tab: 0)
        model.activate(tab: 0)
        let extra = Task { await model.loadMoreIfNeeded(tab: 0) }
        try? await Task.sleep(for: .milliseconds(80))
        #expect(calls.current == [nil, "c1", nil])
        await gate.open()
        await recovery.value
        await extra.value
        await Self.waitUntil { model.channels.count == replacement.count && !model.channelsPageFailed }
        #expect(model.channels.map(\.title) == ["Show 50", "Show 51"])
        #expect(calls.current == [nil, "c1", nil])
    }

    @Test("Same-order episode refresh updates displayed content and cards while keeping the action group")
    func sameOrderEpisodeRefresh() async throws {
        let (context, directory) = try await ShowListTestContext.make()
        defer { try? FileManager.default.removeItem(at: directory) }
        let oldItems = [
            Self.displayEpisode(enclosure: "https://cdn.example/same0.mp3", title: "Old One", description: "Old description one", show: "Old Show"),
            Self.displayEpisode(enclosure: "https://cdn.example/same1.mp3", title: "Old Two", description: "Old description two", show: "Old Show"),
        ]
        let newItems = [
            Self.displayEpisode(enclosure: "https://cdn.example/same0.mp3", title: "New One", description: "New description one", show: "New Show"),
            Self.displayEpisode(enclosure: "https://cdn.example/same1.mp3", title: "New Two", description: "New description two", show: "New Show"),
        ]
        let current = SearchV2Locked<[APIClient.EpisodeWithChannel]>(oldItems)
        let model = SearchPageViewModel(
            searchText: "q",
            fetchChannels: { _ in [] },
            fetchEpisodes: { _ in current.current }
        )
        let page = SearchEpisodesPageViewController(context: context, viewModel: model)
        let window = Self.makeWindow()
        window.rootViewController = page
        window.makeKeyAndVisible()
        page.loadViewIfNeeded()
        model.activate(tab: 1)
        await Self.waitUntil { page.displayedEpisodes.count == 2 }
        window.layoutIfNeeded()
        let collection = try #require(page.edgeScrollView as? ListActionCollectionView)
        collection.layoutIfNeeded()
        let firstID = "https://cdn.example/same0.mp3"
        let card = try #require(collection.cellForItem(at: IndexPath(item: 0, section: 0)) as? EpisodeCardCell)
        card.onCardTap?()
        await Self.waitUntil { page.actionController.selectedID == firstID }
        #expect(!page.actionController.groupView.isHidden)

        current.withLock { $0 = newItems }
        model.retry(tab: 1)
        await Self.waitUntil {
            page.displayedEpisodes.count == 2
                && page.displayedEpisodes.first?.episode.description == "New description one"
        }
        window.layoutIfNeeded()
        collection.layoutIfNeeded()
        #expect(page.displayedEpisodes.first?.episode.title == "New One")
        #expect(page.displayedEpisodes.first?.channel.title == "New Show")
        #expect(page.actionController.selectedID == firstID, "action group stays bound to the enclosure identity")
        #expect(!page.actionController.groupView.isHidden)
        let updatedCard = try #require(collection.cellForItem(at: IndexPath(item: 0, section: 0)) as? EpisodeCardCell)
        await Self.waitUntil {
            let labels = Self.labels(in: updatedCard)
            return labels.contains("New One") && labels.contains("New Show")
        }
        let cardLabels = Self.labels(in: updatedCard)
        #expect(cardLabels.contains("New One"))
        #expect(cardLabels.contains("New Show"))
        #expect(!cardLabels.contains("Old One"))
        let add = try #require(page.actionController.groupView.button(for: "add"))
        add.sendActions(for: .touchUpInside)
        let playlist = context.database.playlistRepository()
        await Self.waitUntil { (try? await playlist.episode(byEnclosureURL: firstID)) != nil }
        let added = try #require(try await playlist.episode(byEnclosureURL: firstID))
        #expect(added.title == "New One")
        #expect(added.description == "New description one")
        #expect(added.channelTitle == "New Show")
        page.actionController.close(animated: false)
        window.isHidden = true
    }

    // MARK: - Helpers

    nonisolated private static func jsonData(_ object: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: object)
    }

    nonisolated private static func apiChannelRecord(description: String) -> [String: Any] {
        [
            "feed_url": "https://feeds.example/one.xml",
            "title": "  Show One  ",
            "description": description,
            "image_url": "https://cdn.example/one.jpg",
            "link": "https://example.test/one",
            "categories": ["Tech", "Science"],
            "author": "  Author One  ",
            "apple_id": 123456,
            "podcast_guid": "guid-one",
            "episode_count": 42,
            "latest_episode_at": 1_700_000_000_000,
            "health": "healthy",
        ]
    }

    nonisolated private static func apiChannelRecord() -> [String: Any] {
        [
            "feed_url": "https://feeds.example/one.xml",
            "title": "  Show One  ",
            "description": "d",
            "image_url": "https://cdn.example/one.jpg",
            "link": "https://example.test/one",
            "categories": ["Tech", "Science"],
            "author": "  Author One  ",
            "apple_id": 123456,
            "podcast_guid": "guid-one",
            "episode_count": 42,
            "latest_episode_at": 1_700_000_000_000,
            "health": "healthy",
        ]
    }

    nonisolated private static func apiEpisodeRecord(description: String) -> [String: Any] {
        [
            "guid": NSNull(),
            "enclosure_url": "https://cdn.example/e1.mp3",
            "title": "Episode One",
            "description": "Episode <em>notes</em> & more",
            "duration_ms": NSNull(),
            "pub_date_ms": NSNull(),
            "image_url": NSNull(),
            "apple_track_id": 987654,
            "channel": apiChannelRecord(description: description),
        ]
    }

    nonisolated private static func apiResolveRecord(description: String) -> [String: Any] {
        [
            "status": "ok",
            "feed_url": "https://feeds.example/resolved.xml",
            "channel": [
                "title": "Resolved Show",
                "description": description,
                "image_url": "https://cdn.example/resolved.jpg",
                "link": "https://example.test/resolved",
                "categories": ["News"],
                "author": "Resolved Author",
                "email": "resolved@example.test",
                "apple_id": 555,
                "podcast_guid": "resolved-guid",
            ],
            "newest_episode": [
                "guid": NSNull(),
                "enclosure_url": "https://cdn.example/resolved.mp3",
                "title": "Newest",
                "description": "Newest full notes",
                "duration_ms": NSNull(),
                "pub_date_ms": NSNull(),
                "image_url": NSNull(),
            ],
        ]
    }

    nonisolated private static func channelObject(_ index: Int) -> [String: Any] {
        [
            "feed_url": "https://feeds.example/\(index).xml",
            "title": "Show \(index)", "description": "d", "image_url": "",
            "link": "", "categories": [], "author": "",
            "apple_id": NSNull(), "podcast_guid": NSNull(),
            "episode_count": NSNull(), "latest_episode_at": NSNull(),
            "health": "unknown",
        ]
    }

    nonisolated private static func episodeObject(_ index: Int) -> [String: Any] {
        [
            "guid": NSNull(), "enclosure_url": "https://cdn.example/\(index).mp3",
            "title": "E\(index)", "description": "d", "duration_ms": NSNull(),
            "pub_date_ms": NSNull(), "image_url": NSNull(),
            "channel": channelObject(index),
        ]
    }

    nonisolated private static func apiSearchChannel(
        feedURL: String, title: String = "Show"
    ) -> [String: Any] {
        [
            "feed_url": feedURL,
            "title": title,
            "description": "Show description",
            "image_url": "https://cdn.example/show.jpg",
            "link": "https://example.test/show",
            "categories": ["Tech"],
            "author": "Show Author",
            "apple_id": NSNull(),
            "podcast_guid": NSNull(),
            "episode_count": NSNull(),
            "latest_episode_at": NSNull(),
            "health": "healthy",
        ]
    }

    nonisolated private static func apiSearchEpisode(
        guid: String,
        enclosure: String,
        title: String,
        pubDateMs: Int64,
        feedURL: String,
        appleTrackId: Int64? = nil,
        feedlessChannel: Bool = false,
        enclosureURLOverride: String? = nil
    ) -> [String: Any] {
        var object: [String: Any] = [
            "guid": guid,
            "enclosure_url": enclosureURLOverride ?? enclosure,
            "title": title,
            "description": "Episode description",
            "duration_ms": 60_000,
            "pub_date_ms": pubDateMs,
            "image_url": NSNull(),
            "channel": apiSearchChannel(feedURL: feedURL),
        ]
        if let appleTrackId { object["apple_track_id"] = appleTrackId }
        if feedlessChannel { object["channel"] = apiFeedlessChannel() }
        return object
    }

    nonisolated private static func apiFeedlessChannel() -> [String: Any] {
        [
            "feed_url": "",
            "title": "Feedless Channel",
            "description": "",
            "image_url": "",
            "link": "",
            "categories": [],
            "author": "Feedless Artist",
            "apple_id": 1234567,
            "podcast_guid": NSNull(),
            "episode_count": NSNull(),
            "latest_episode_at": NSNull(),
            "health": "unknown",
        ]
    }

    nonisolated private static func apiFeedlessAppleEpisode(
        appleTrackId: Int64,
        enclosure: String,
        title: String
    ) -> [String: Any] {
        [
            "guid": NSNull(),
            "enclosure_url": enclosure,
            "title": title,
            "description": "",
            "duration_ms": NSNull(),
            "pub_date_ms": NSNull(),
            "image_url": NSNull(),
            "apple_track_id": appleTrackId,
            "channel": apiFeedlessChannel(),
        ]
    }

    nonisolated private static func percentEncodedQuery(_ record: FeedPoolWire.Recorded) -> String? {
        URLComponents(url: record.url, resolvingAgainstBaseURL: false)?.percentEncodedQuery
    }

    nonisolated private static func displayEpisode(
        enclosure: String, title: String, description: String, show: String
    ) -> APIClient.EpisodeWithChannel {
        var episode = FeedEpisodeRow()
        episode.guid = "guid-" + enclosure
        episode.enclosureUrl = enclosure
        episode.title = title
        episode.description = description
        episode.pubDate = 100
        episode.channelTitle = show
        episode.rssFeedUrl = "https://feeds.example/show.xml"
        return APIClient.EpisodeWithChannel(
            episode: episode,
            channel: SubscriptionRow(rssFeedUrl: "https://feeds.example/show.xml", title: show)
        )
    }

    @MainActor private static func labels(in view: UIView) -> [String] {
        var result: [String] = []
        if let label = view as? UILabel, let text = label.text, !label.isHidden {
            result.append(text)
        }
        for subview in view.subviews {
            if subview.isHidden { continue }
            result.append(contentsOf: labels(in: subview))
        }
        return result
    }

    nonisolated private static func channel(
        _ index: Int, feed: String? = nil, title: String? = nil
    ) -> SubscriptionRow {
        SubscriptionRow(
            rssFeedUrl: feed ?? "https://feeds.example/\(index).xml",
            title: title ?? "Show \(index)",
            description: "Description \(index)",
            imageUrl: "https://cdn.example/\(index).jpg",
            link: "https://example.test/\(index)",
            categories: "Tech,Science",
            author: "Author \(index)",
            email: "show\(index)@example.test",
            lastUpdated: 1_700_000_000_000
        )
    }

    nonisolated private static func episode(
        _ index: Int,
        guid: String? = nil,
        enclosure: String? = nil,
        title: String? = nil,
        pubDate: Int64? = 1_700_000_000_000,
        feed: String = "https://feeds.example/show.xml"
    ) -> APIClient.EpisodeWithChannel {
        var episode = FeedEpisodeRow()
        episode.guid = guid ?? "guid-\(index)"
        episode.enclosureUrl = enclosure ?? "https://cdn.example/\(index).mp3"
        episode.title = title ?? "Episode \(index)"
        episode.description = "Episode description \(index)"
        episode.duration = 1_800_000
        episode.pubDate = pubDate
        episode.imageUrl = "https://cdn.example/\(index).jpg"
        episode.channelTitle = "Show"
        episode.rssFeedUrl = feed
        return APIClient.EpisodeWithChannel(
            episode: episode,
            channel: SubscriptionRow(rssFeedUrl: feed, title: "Show")
        )
    }

    @MainActor private static func makeWindow() -> UIWindow {
        let frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            let window = UIWindow(windowScene: scene)
            window.frame = frame
            return window
        }
        return UIWindow(frame: frame)
    }

    @MainActor private static func wrap(_ page: SearchPageViewController) -> UIViewController {
        guard #available(iOS 26.0, *) else { return page }
        let navigation = UINavigationController(rootViewController: page)
        navigation.setNavigationBarHidden(true, animated: false)
        return navigation
    }

    @MainActor private static func isOnScreen(_ view: UIView) -> Bool {
        var current: UIView? = view
        while let view = current {
            if view.isHidden { return false }
            current = view.superview
        }
        return true
    }

    @MainActor private static func button(_ identifier: String, in view: UIView) -> UIButton? {
        if let button = view as? UIButton, button.accessibilityIdentifier == identifier {
            return button
        }
        for subview in view.subviews {
            if let found = button(identifier, in: subview) { return found }
        }
        return nil
    }

    @MainActor private static func waitUntil(
        timeout: TimeInterval = 3,
        _ condition: @escaping @MainActor () async -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }
}

