import Foundation
import Testing
import AnycastKit
@testable import Anycast

@Suite(.serialized)
@MainActor
struct FeedPoolMappingTests {

    private func fixture(_ name: String) throws -> Data {
        let url = TestRepoAssets.repoRoot
            .appendingPathComponent("test/fixtures/feed_pool/\(name)")
        return try Data(contentsOf: url)
    }

    @Test("Parity fixture maps channel and newest episode through the shared helper")
    func parityFixtureMapping() throws {
        let previewObject = try JSONSerialization.jsonObject(
            with: try fixture("parity.preview.json")
        ) as! [String: Any]
        let answerJSON: [String: Any] = [
            "url": "https://example.test/parity/feed.xml",
            "status": "ok",
            "feed_id": "feed-parity",
            "identity_mode": "guid",
            "channel": previewObject["channel"]!,
            "newest_episode": previewObject["newest_episode"]!,
            "history_complete": true,
            "sync_cursor": "cursor-parity",
        ]
        let data = try JSONSerialization.data(withJSONObject: [
            "status": "ok",
            "feeds": [answerJSON],
        ])
        let response = try JSONDecoder().decode(FeedPoolPreviewResponse.self, from: data)
        let answer = try #require(response.feeds?.first)
        let channel = try #require(answer.channel)
        let newest = try #require(answer.newestEpisode)

        let mapped = FeedEpisodeMapping.poolImportData(
            rssFeedUrl: "https://example.test/parity/feed.xml",
            feedId: "feed-parity",
            syncCursor: "cursor-parity",
            channel: channel,
            newestEpisode: newest,
            nowEpochMilliseconds: 9_999
        )
        #expect(mapped.feedId == "feed-parity")
        #expect(mapped.syncCursor == "cursor-parity")
        #expect(mapped.subscription.rssFeedUrl == "https://example.test/parity/feed.xml")
        #expect(mapped.subscription.title == "Parity Show")
        #expect(mapped.subscription.description == "Channel notes & info")
        #expect(mapped.subscription.imageUrl == "https://cdn.example.test/parity-show.jpg")
        #expect(mapped.subscription.link == "https://example.test/parity")
        #expect(mapped.subscription.categories == "Tech,Science")
        #expect(mapped.subscription.author == "  Parity Author  ")
        #expect(mapped.subscription.email == "parity@example.test")
        #expect(mapped.subscription.lastUpdated == 1_765_022_400_000)
        let episode = try #require(mapped.feedEpisodes.first)
        #expect(episode.title == "Latest Episode")
        #expect(episode.description == "Latest & top notes")
        #expect(episode.duration == 3_723_000)
        #expect(episode.enclosureUrl == "https://cdn.example.test/parity-latest.mp3")
        #expect(episode.guid == "guid-parity-latest")
        #expect(episode.rssFeedUrl == "https://example.test/parity/feed.xml")
        #expect(episode.channelTitle == "Parity Show")
        #expect(episode.imageUrl == "https://cdn.example.test/parity-show.jpg")

        // The same XML fixture lands the same channel fields through the
        // direct parser helper.
        let parsed = try #require(PodcastFeedParser.parse(
            rssFeedUrl: "https://example.test/parity/feed.xml",
            xmlData: try fixture("parity.xml"),
            onlyFirstEpisode: false,
            nowEpochMilliseconds: 9_999
        ))
        #expect(parsed.subscription.title == mapped.subscription.title)
        #expect(parsed.subscription.description == mapped.subscription.description)
        #expect(parsed.subscription.imageUrl == mapped.subscription.imageUrl)
        #expect(parsed.subscription.categories == mapped.subscription.categories)
        #expect(parsed.subscription.author == mapped.subscription.author)
        #expect(parsed.subscription.email == mapped.subscription.email)
    }

    @Test("Mapping trims fields, keeps a >6KB body, falls back to channel artwork and uses now when no episode exists")
    func mappingRules() throws {
        let longBody = "<p>" + String(repeating: "x", count: 7_000) + "</p>"
        let channel = FeedSyncChannel(
            title: "  Channel  ",
            description: "<p>  Body  </p>",
            imageUrl: "https://cdn.example.test/channel.jpg",
            link: "https://example.test",
            categories: ["A", "B"],
            author: " Author ",
            email: "e@example.test"
        )
        let episode = FeedPoolEpisode(
            guid: "g1",
            enclosureUrl: "https://cdn.example.test/1.mp3",
            title: "  Title  ",
            description: "  \(longBody)  ",
            durationMs: 12_000,
            pubDateMs: nil,
            imageUrl: nil
        )
        let subscription = FeedEpisodeMapping.poolSubscription(
            channel: channel,
            rssFeedUrl: "https://example.test/feed",
            newestEpisode: episode,
            nowEpochMilliseconds: 555
        )
        #expect(subscription.title == "Channel")
        #expect(subscription.description == "Body")
        #expect(subscription.lastUpdated == nil)
        #expect(subscription.categories == "A,B")
        let row = FeedEpisodeMapping.poolEpisode(
            episode,
            channel: channel,
            rssFeedUrl: "https://example.test/feed"
        )
        #expect(row.title == "Title")
        #expect(row.description == longBody)
        #expect(row.imageUrl == "https://cdn.example.test/channel.jpg")
        #expect(row.channelTitle == "Channel")
        #expect(row.guid == "g1")
        #expect(row.rssFeedUrl == "https://example.test/feed")

        let empty = FeedEpisodeMapping.poolImportData(
            rssFeedUrl: "https://example.test/feed",
            feedId: "f",
            syncCursor: "c",
            channel: channel,
            newestEpisode: nil,
            nowEpochMilliseconds: 555
        )
        #expect(empty.feedEpisodes.isEmpty)
        #expect(empty.subscription.lastUpdated == 555)
    }

    @Test("Decoding rejects missing required preview fields and the removed disabled status")
    func strictPreviewDecoding() throws {
        for missing in ["feed_id", "identity_mode", "channel", "newest_episode", "history_complete", "sync_cursor"] {
            var answer: [String: Any] = FeedPoolTestSupport.previewOK(url: "https://example.test/f")
            answer.removeValue(forKey: missing)
            let data = try JSONSerialization.data(withJSONObject: ["status": "ok", "feeds": [answer]])
            #expect(throws: Error.self) {
                _ = try JSONDecoder().decode(FeedPoolPreviewResponse.self, from: data)
            }
        }
        var badChannel = FeedPoolTestSupport.channel()
        badChannel["author"] = NSNull()
        var answer = FeedPoolTestSupport.previewOK(url: "https://example.test/f")
        answer["channel"] = badChannel
        let badData = try JSONSerialization.data(withJSONObject: ["status": "ok", "feeds": [answer]])
        #expect(throws: Error.self) {
            _ = try JSONDecoder().decode(FeedPoolPreviewResponse.self, from: badData)
        }
        #expect(throws: (any Error).self) {
            _ = try JSONDecoder().decode(
                FeedPoolPreviewResponse.self,
                from: Data(#"{"status":"disabled","retry_after_ms":60000}"#.utf8)
            )
        }
        #expect(throws: (any Error).self) {
            _ = try JSONDecoder().decode(
                FeedPoolEpisodesResponse.self,
                from: Data(#"{"status":"disabled","retry_after_ms":60000}"#.utf8)
            )
        }

        let emptyCursor = Data(#"{"status":"ok","episodes":[],"next_cursor":"","history_complete":true}"#.utf8)
        #expect(throws: (any Error).self) {
            _ = try JSONDecoder().decode(FeedPoolEpisodesResponse.self, from: emptyCursor)
        }
        let nullCursor = Data(#"{"status":"ok","episodes":[],"next_cursor":null,"history_complete":true}"#.utf8)
        let decodedNull = try JSONDecoder().decode(FeedPoolEpisodesResponse.self, from: nullCursor)
        #expect(decodedNull.nextCursor == nil)
    }

    @Test("API requests preserve preview body/auth and public episode query/header rules")
    func apiRequests() async throws {
        let auth = AuthController()
        auth.setCurrentUID("uid-a")
        let api = FeedPoolTestSupport.makeAPI(auth: auth)
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                let body = try! JSONSerialization.jsonObject(with: record.body) as! [String: Any]
                let urls = body["urls"] as! [String]
                return .response(body: FeedPoolTestSupport.previewResponse(
                    urls.map { FeedPoolTestSupport.previewOK(url: $0) }
                ))
            }
            if record.path.hasPrefix("/api/v2/feeds/") {
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    [FeedPoolTestSupport.episode()], nextCursor: "next-c", historyComplete: true
                ))
            }
            return .text(404, "no")
        }
        let preview = try await api.previewFeedsV2(
            expectedUID: "uid-a",
            expectedGeneration: auth.authGeneration,
            urls: ["https://a.example/f", "https://b.example/f"]
        )
        #expect(preview.feeds?.count == 2)
        let previewRecord = try #require(FeedPoolWire.apiRecords().first)
        #expect(previewRecord.method == "POST")
        #expect(previewRecord.token == "test-token")
        #expect(previewRecord.timeout == 10)
        let body = try JSONSerialization.jsonObject(with: previewRecord.body) as! [String: Any]
        #expect(body["urls"] as? [String] == ["https://a.example/f", "https://b.example/f"])

        let page = try await api.feedEpisodesV2(
            feedId: "feed-1", order: .oldest, cursor: "cur-1"
        )
        #expect(page.episodes?.count == 1)
        let pageRecord = try #require(FeedPoolWire.apiRecords().last)
        #expect(pageRecord.method == "GET")
        #expect(pageRecord.token == nil)
        #expect(pageRecord.timeout == 10)
        let names = pageRecord.queryItems.map(\.name)
        #expect(!names.contains("limit"))
        #expect(pageRecord.queryItems.first { $0.name == "order" }?.value == "oldest")
        #expect(pageRecord.queryItems.first { $0.name == "cursor" }?.value == "cur-1")

        _ = try await api.feedEpisodesV2(feedId: "feed-1", order: .newest, cursor: nil)
        let newestRecord = try #require(FeedPoolWire.apiRecords().last)
        #expect(newestRecord.queryItems.isEmpty)
        #expect(newestRecord.token == nil)
    }

    @Test("All three tracked parity fixtures agree field-for-field for channel, episodes, newest and oldest")
    func threeFixtureFullParity() throws {
        let feedURL = "https://example.test/parity/feed.xml"
        let parsed = try #require(PodcastFeedParser.parse(
            rssFeedUrl: feedURL,
            xmlData: try fixture("parity.xml"),
            onlyFirstEpisode: false,
            nowEpochMilliseconds: 123
        ))

        let previewObject = try JSONSerialization.jsonObject(
            with: try fixture("parity.preview.json")
        ) as! [String: Any]
        let previewEnvelope: [String: Any] = [
            "status": "ok",
            "feeds": [[
                "url": feedURL,
                "status": "ok",
                "feed_id": "feed-parity",
                "identity_mode": "guid",
                "channel": previewObject["channel"]!,
                "newest_episode": previewObject["newest_episode"]!,
                "history_complete": true,
                "sync_cursor": "cursor-parity",
            ]],
        ]
        let previewData = try JSONSerialization.data(withJSONObject: previewEnvelope)
        let preview = try JSONDecoder().decode(FeedPoolPreviewResponse.self, from: previewData)
        let answer = try #require(preview.feeds?.first)
        let channel = try #require(answer.channel)
        let newest = try #require(answer.newestEpisode)

        let mappedSubscription = FeedEpisodeMapping.poolSubscription(
            channel: channel,
            rssFeedUrl: feedURL,
            newestEpisode: newest,
            nowEpochMilliseconds: 123
        )
        #expect(mappedSubscription == parsed.subscription)

        let mappedNewest = FeedEpisodeMapping.poolEpisode(
            newest, channel: channel, rssFeedUrl: feedURL
        )
        let parsedByURL = Dictionary(uniqueKeysWithValues: parsed.feedEpisodes.compactMap { row in
            row.enclosureUrl.map { ($0, row) }
        })
        let parsedLatest = try #require(parsedByURL["https://cdn.example.test/parity-latest.mp3"])
        #expect(mappedNewest == parsedLatest)
        #expect(mappedNewest.guid == "guid-parity-latest")
        #expect(mappedNewest.pubDate == 1_765_022_400_000)

        let episodesObject = try JSONSerialization.jsonObject(
            with: try fixture("parity.episodes.json")
        ) as! [String: Any]
        let newestRaw = try #require(episodesObject["newest"] as? [[String: Any]])
        let oldestRaw = try #require(episodesObject["oldest"] as? [[String: Any]])

        func decodeMapped(_ raw: [[String: Any]]) throws -> [FeedEpisodeRow] {
            let envelope: [String: Any] = [
                "status": "ok",
                "episodes": raw,
                "next_cursor": NSNull(),
                "history_complete": true,
            ]
            let data = try JSONSerialization.data(withJSONObject: envelope)
            let page = try JSONDecoder().decode(FeedPoolEpisodesResponse.self, from: data)
            return try #require(page.episodes).map {
                FeedEpisodeMapping.poolEpisode($0, channel: channel, rssFeedUrl: feedURL)
            }
        }

        let newestRows = try decodeMapped(newestRaw)
        let oldestRows = try decodeMapped(oldestRaw)
        #expect(newestRows.count == 9)
        #expect(oldestRows.count == newestRows.count)
        #expect(oldestRows.map(\.enclosureUrl) == newestRows.map(\.enclosureUrl).reversed())
        for (newestRow, oldestRow) in zip(newestRows, oldestRows.reversed()) {
            #expect(newestRow == oldestRow)
            let enclosure = try #require(newestRow.enclosureUrl)
            let parserRow = try #require(parsedByURL[enclosure])
            #expect(newestRow == parserRow)
            #expect(newestRow.guid != nil)
        }
        let long = try #require(newestRows.first {
            $0.enclosureUrl == "https://cdn.example.test/parity-long.mp3"
        })
        #expect(long.description?.count == 6_217)
        #expect(long.description?.contains("START-") == true)
        #expect(long.description?.contains("-END") == true)
        let html = try #require(newestRows.first {
            $0.enclosureUrl == "https://cdn.example.test/parity-html-summary.mp3"
        })
        #expect(html.description == "<p>Description loses &amp; stays HTML</p>")
        let plain = try #require(newestRows.first {
            $0.enclosureUrl == "https://cdn.example.test/parity-summary.mp3"
        })
        #expect(plain.description == "Plain summary wins & raw")
        #expect(newestRows.first?.title == "Latest Episode")
        #expect(oldestRows.first?.title == "Undated Notes")
    }

}
