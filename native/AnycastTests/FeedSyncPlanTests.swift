import Foundation
import Testing
@testable import AnycastKit

@Suite(.serialized)
struct FeedSyncPlanTests {

    private func subscription(
        _ url: String,
        id: Int64? = 1,
        title: String = "Show",
        lastUpdated: Int64? = nil
    ) -> SubscriptionRow {
        SubscriptionRow(
            id: id,
            rssFeedUrl: url,
            title: title,
            description: "Old description",
            imageUrl: "https://old.example/cover.jpg",
            link: "https://old.example",
            categories: "Old",
            author: "Old Author",
            email: "old@example.test",
            lastUpdated: lastUpdated
        )
    }

    private func wireEpisode(
        _ enclosureUrl: String,
        guid: String? = nil,
        title: String = "Episode",
        description: String = "Description",
        durationMs: Int64? = 60_000,
        pubDateMs: Int64? = 1_000,
        firstSeenMs: Int64 = 500,
        imageUrl: String? = nil
    ) -> FeedSyncEpisode {
        FeedSyncEpisode(
            id: 1,
            guid: guid,
            enclosureUrl: enclosureUrl,
            title: title,
            description: description,
            durationMs: durationMs,
            pubDateMs: pubDateMs,
            firstSeenMs: firstSeenMs,
            imageUrl: imageUrl
        )
    }

    private func wireChannel(
        title: String = "Show",
        description: String = "Description",
        imageUrl: String = "https://img.example/cover.jpg",
        link: String = "https://example.test",
        categories: [String] = ["News"],
        author: String = "Author",
        email: String = "author@example.test"
    ) -> FeedSyncChannel {
        FeedSyncChannel(
            title: title,
            description: description,
            imageUrl: imageUrl,
            link: link,
            categories: categories,
            author: author,
            email: email
        )
    }

    private func makeFreshDatabase() async throws -> (AppDatabase, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("anycast-feed-plan-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try await AppDatabase.openAt(
            directory.appendingPathComponent("anycast.db"), localeIdentifier: "en_US"
        )
        return (database, directory)
    }

    // MARK: - Merge decisions

    @Test("Updated answers map channel, episodes, cursor and commit in one transaction")
    func updatedMapsAndCommits() async throws {
        let feedURL = "https://updated.example/feed.xml"
        let local = subscription(feedURL, id: 42, title: "Old Show", lastUpdated: 900_000)
        let response = FeedSyncResponse(
            status: .ok,
            hasMore: true,
            features: ["feed_pool_sync": true],
            feeds: [
                .updated(
                    url: feedURL,
                    feedId: "feed-updated",
                    identityMode: .guid,
                    channel: wireChannel(title: "  Updated Show  ", description: "<p>Notes &amp; more</p>"),
                    episodes: [
                        wireEpisode("https://cdn.example/a.mp3", guid: "a", pubDateMs: 1_000_000),
                        wireEpisode("https://cdn.example/b.mp3", guid: "b", pubDateMs: 1_000_000),
                        wireEpisode(
                            "https://cdn.example/c.mp3", guid: "c",
                            title: "  Episode C  ", pubDateMs: nil, firstSeenMs: 700_000
                        ),
                    ],
                    syncCursor: "cursor-1",
                    hasMore: true
                ),
            ]
        )

        let (database, directory) = try await makeFreshDatabase()
        defer { SandboxCleanup.remove(directory, closing: [database.queue]) }
        try await database.subscriptionRepository().addMany([local])
        let localSnapshot = try #require(
            try await database.feedRepository().syncSnapshot().first
        )
        let plan = FeedSyncPlan.plan(
            response: response,
            requestedURLs: [feedURL],
            subscriptions: [local],
            existingEnclosureURLs: [],
            existingGuidKeys: [],
            existingSyncCursors: [feedURL: "old-cursor"],
            existingLifecycleTokens: [feedURL: localSnapshot.lifecycleToken],
            nowEpochMilliseconds: 2_000_000
        )
        #expect(!plan.isMalformed)
        #expect(plan.featureFlags == ["feed_pool_sync": true])
        #expect(plan.moreFeedURLs == [feedURL])
        #expect(plan.continuationURLs == [feedURL])
        #expect(plan.directFetchURLs.isEmpty)
        let merge = try #require(plan.merges.first)
        #expect(merge.expectedSubscriptionId == 42)
        #expect(merge.expectedSyncCursor == .present("old-cursor"))
        #expect(merge.expectedLifecycleToken == localSnapshot.lifecycleToken)
        #expect(merge.identityMode == .guid)
        #expect(merge.hasMore)
        #expect(merge.episodes.count == 3)
        #expect(merge.episodes.first { $0.enclosureUrl == "https://cdn.example/c.mp3" }?.pubDate == 700_000)
        #expect(merge.episodes.first { $0.enclosureUrl == "https://cdn.example/c.mp3" }?.title == "Episode C")
        #expect(merge.subscription.id == 42)
        #expect(merge.subscription.title == "Updated Show")
        #expect(merge.subscription.description == "Notes & more")
        #expect(merge.subscription.lastUpdated == 1_000_000)
        #expect(merge.syncState == FeedSyncStateRow(
            rssFeedUrl: feedURL, feedId: "feed-updated",
            syncCursor: "cursor-1", syncedAt: 2_000_000
        ))

        try await database.feedSyncStateRepository().upsert(FeedSyncStateRow(
            rssFeedUrl: feedURL, feedId: "old-feed", syncCursor: "old-cursor", syncedAt: 1
        ))
        let applied = try await database.feedRepository().applySyncMerges([merge])
        #expect(applied.appliedURLs == [feedURL])
        #expect(applied.appliedCursors[feedURL] == "cursor-1")
        let stored = try await database.feedRepository().listAll()
        #expect(stored.count == 3)
        let storedSubscription = try await database.subscriptionRepository().listAll().first
        #expect(storedSubscription?.id == 42)
        #expect(storedSubscription?.title == "Updated Show")
        #expect(storedSubscription?.lastUpdated == 1_000_000)
        let state = try await database.feedSyncStateRepository().get(rssFeedURL: feedURL)
        #expect(state == merge.syncState)
    }

    @Test("GUID mode skips existing and duplicate GUIDs while enclosure mode keeps duplicate GUIDs")
    func identityModeHandling() async throws {
        let feedURL = "https://identity.example/feed.xml"
        let otherFeed = "https://other.example/feed.xml"
        let local = subscription(feedURL, id: 7, title: "Identity Show")
        let episodes = [
            wireEpisode("https://cdn.example/same-url.mp3", guid: "guid-new-1"),
            wireEpisode("https://cdn.example/same-guid.mp3", guid: "guid-existing"),
            wireEpisode("https://cdn.example/dup-guid-1.mp3", guid: "guid-dup"),
            wireEpisode("https://cdn.example/dup-guid-2.mp3", guid: "guid-dup"),
            wireEpisode("https://cdn.example/empty-guid-1.mp3", guid: ""),
            wireEpisode("https://cdn.example/empty-guid-2.mp3", guid: ""),
        ]
        let identities = FeedInboxIdentity(
            enclosureUrls: ["https://cdn.example/same-url.mp3"],
            guidKeys: [
                FeedSyncGuidKey(rssFeedUrl: feedURL, guid: "guid-existing"),
                FeedSyncGuidKey(rssFeedUrl: otherFeed, guid: "guid-dup"),
            ]
        )
        let guidResponse = FeedSyncResponse(
            status: .ok,
            hasMore: false,
            feeds: [
                .updated(
                    url: feedURL, feedId: "f", identityMode: .guid,
                    channel: wireChannel(), episodes: episodes,
                    syncCursor: "cursor-guid", hasMore: false
                ),
            ]
        )
        let guidPlan = FeedSyncPlan.plan(
            response: guidResponse,
            requestedURLs: [feedURL],
            subscriptions: [local],
            existingEnclosureURLs: identities.enclosureUrls,
            existingGuidKeys: identities.guidKeys,
            nowEpochMilliseconds: 1_000
        )
        let guidMerge = try #require(guidPlan.merges.first)
        #expect(guidMerge.episodes.map(\.enclosureUrl) == [
            "https://cdn.example/dup-guid-1.mp3",
            "https://cdn.example/empty-guid-1.mp3",
            "https://cdn.example/empty-guid-2.mp3",
        ])

        let enclosureResponse = FeedSyncResponse(
            status: .ok,
            hasMore: false,
            feeds: [
                .updated(
                    url: feedURL, feedId: "f", identityMode: .enclosure,
                    channel: wireChannel(), episodes: episodes,
                    syncCursor: "cursor-enclosure", hasMore: false
                ),
            ]
        )
        let enclosurePlan = FeedSyncPlan.plan(
            response: enclosureResponse,
            requestedURLs: [feedURL],
            subscriptions: [local],
            existingEnclosureURLs: identities.enclosureUrls,
            existingGuidKeys: identities.guidKeys,
            nowEpochMilliseconds: 1_000
        )
        let enclosureMerge = try #require(enclosurePlan.merges.first)
        #expect(enclosureMerge.identityMode == .enclosure)
        #expect(enclosureMerge.episodes.map(\.enclosureUrl) == [
            "https://cdn.example/same-guid.mp3",
            "https://cdn.example/dup-guid-1.mp3",
            "https://cdn.example/dup-guid-2.mp3",
            "https://cdn.example/empty-guid-1.mp3",
            "https://cdn.example/empty-guid-2.mp3",
        ])

        // Repository also consumes identity_mode: enclosure mode inserts both
        // episodes sharing the same GUID; guid mode keeps only the first.
        let (database, directory) = try await makeFreshDatabase()
        defer { SandboxCleanup.remove(directory, closing: [database.queue]) }
        try await database.subscriptionRepository().addMany([local])
        let localToken = try #require(
            try await database.feedRepository().syncSnapshot().first
        ).lifecycleToken
        let enclosureMergeForDB = FeedSyncMerge(
            rssFeedUrl: feedURL,
            subscription: local,
            episodes: [
                FeedEpisodeRow(
                    title: "First", enclosureUrl: "https://cdn.example/dup1.mp3",
                    pubDate: 1_000, rssFeedUrl: feedURL, guid: "same-guid"
                ),
                FeedEpisodeRow(
                    title: "Second", enclosureUrl: "https://cdn.example/dup2.mp3",
                    pubDate: 2_000, rssFeedUrl: feedURL, guid: "same-guid"
                ),
            ],
            syncState: FeedSyncStateRow(
                rssFeedUrl: feedURL, feedId: "f", syncCursor: "cursor-enclosure", syncedAt: 1
            ),
            identityMode: .enclosure,
            expectedSubscriptionId: 7,
            expectedLifecycleToken: localToken
        )
        let applied = try await database.feedRepository().applySyncMerges([enclosureMergeForDB])
        #expect(applied.appliedURLs == [feedURL])
        let stored = try await database.feedRepository().listAll()
        #expect(stored.count == 2)
        #expect(Set(stored.compactMap(\.guid)) == ["same-guid"])
    }

    // MARK: - Routing

    @Test("Answers route to direct-only, pending, deferred, invalid and continuation buckets")
    func answerRouting() {
        let urls = (0..<8).map { "https://f\($0).example/feed.xml" }
        let subs = urls.enumerated().map { index, url in
            subscription(url, id: Int64(index + 1))
        }
        let response = FeedSyncResponse(
            status: .ok,
            hasMore: true,
            features: ["feed_pool_sync": true, "other": false],
            feeds: [
                .unchanged(url: urls[0]),
                .updated(
                    url: urls[1], feedId: "f1", identityMode: .guid,
                    channel: wireChannel(), episodes: [],
                    syncCursor: "c1", hasMore: true
                ),
                .updated(
                    url: urls[2], feedId: "f2", identityMode: .guid,
                    channel: wireChannel(), episodes: [],
                    syncCursor: "c2", hasMore: false
                ),
                .deferred(url: urls[3], reason: .pageBudget),
                .deferred(url: urls[4], reason: .capacity),
                .deferred(url: urls[5], reason: nil),
                .pending(url: urls[6]),
                .directOnly(url: urls[7], reason: "private_network"),
                .invalid(url: "https://f8.example/feed.xml"),
            ]
        )
        let requested = urls + ["https://f8.example/feed.xml"]
        let plan = FeedSyncPlan.plan(
            response: response,
            requestedURLs: requested,
            subscriptions: subs,
            existingEnclosureURLs: [],
            nowEpochMilliseconds: 10
        )
        #expect(!plan.isMalformed)
        #expect(plan.directFetchURLs == [urls[7]])
        #expect(plan.pendingURLs == [urls[6]])
        #expect(plan.deferredPageBudgetURLs == [urls[3]])
        #expect(plan.deferredCapacityURLs == [urls[4], urls[5]])
        #expect(plan.invalidURLs == ["https://f8.example/feed.xml"])
        #expect(plan.moreFeedURLs == [urls[1]])
        #expect(plan.continuationURLs == [urls[1], urls[3]])
        #expect(plan.merges.map(\.rssFeedUrl) == [urls[1], urls[2]])
        #expect(plan.directFetchURLs.contains(urls[6]) == false, "pending never triggers direct fetch")
    }

    @Test("Coverage is validated against the current page request URLs only")
    func partialPageCoverage() {
        let a = "https://a.example/feed.xml"
        let b = "https://b.example/feed.xml"
        let extra = "https://extra.example/feed.xml"
        let subs = [subscription(a, id: 1), subscription(b, id: 2)]

        let localSubset = FeedSyncResponse(
            status: .ok,
            hasMore: false,
            features: ["feed_pool_sync": true],
            feeds: [.unchanged(url: b)]
        )
        let valid = FeedSyncPlan.plan(
            response: localSubset,
            requestedURLs: [b],
            subscriptions: subs,
            existingEnclosureURLs: []
        )
        #expect(!valid.isMalformed)
        #expect(valid.featureFlags == ["feed_pool_sync": true])

        let invalidCases: [[FeedSyncAnswer]] = [
            [],
            [.unchanged(url: a)],
            [.unchanged(url: b), .unchanged(url: a)],
            [.unchanged(url: b), .unchanged(url: b)],
            [.unchanged(url: b), .unchanged(url: extra)],
        ]
        for answers in invalidCases {
            let plan = FeedSyncPlan.plan(
                response: FeedSyncResponse(
                    status: .ok, hasMore: false,
                    features: ["feed_pool_sync": true], feeds: answers
                ),
                requestedURLs: [b],
                subscriptions: subs,
                existingEnclosureURLs: [],
                nowEpochMilliseconds: 10
            )
            #expect(plan.isMalformed)
            #expect(plan.merges.isEmpty)
            #expect(plan.directFetchURLs.isEmpty)
            #expect(plan.featureFlags.isEmpty, "malformed response must not overwrite flags")
        }
    }

    @Test("Disabled response keeps features and routes all subscriptions to direct fetch")
    func disabledPlan() {
        let a = "https://a.example/feed.xml"
        let b = "https://b.example/feed.xml"
        let plan = FeedSyncPlan.plan(
            response: FeedSyncResponse(
                status: .disabled,
                hasMore: false,
                features: ["feed_pool_sync": false]
            ),
            requestedURLs: [a, b],
            subscriptions: [subscription(a, id: 1), subscription(b, id: 2)],
            existingEnclosureURLs: []
        )
        #expect(plan.isDisabled)
        #expect(!plan.isMalformed)
        #expect(plan.featureFlags == ["feed_pool_sync": false])
        #expect(plan.merges.isEmpty)
        #expect(plan.directFetchURLs == [a, b])
    }

    // MARK: - Wire contract decoding

    @Test("New wire contract decodes all answer variants and rejects missing updated fields")
    func wireContractDecoding() throws {
        let body = """
            {"status":"ok","has_more":true,"features":{"feed_pool_sync":true},"feeds":[
              {"url":"https://a.example/feed.xml","status":"unchanged"},
              {"url":"https://b.example/feed.xml","status":"updated","feed_id":"f1",
               "identity_mode":"enclosure",
               "channel":{"title":"Show","description":"Desc","image_url":"https://img.example/c.jpg",
                          "link":"https://b.example","categories":["News"],"author":"A","email":"E"},
               "episodes":[],"sync_cursor":"c1","has_more":true},
              {"url":"https://c.example/feed.xml","status":"deferred","reason":"page_budget"},
              {"url":"https://d.example/feed.xml","status":"pending"},
              {"url":"https://e.example/feed.xml","status":"direct_only","reason":"private_network"},
              {"url":"https://f.example/feed.xml","status":"invalid"}
            ]}
            """
        let decoded = try JSONDecoder().decode(FeedSyncResponse.self, from: Data(body.utf8))
        #expect(decoded.status == .ok)
        #expect(decoded.hasMore)
        #expect(decoded.features == ["feed_pool_sync": true])
        #expect(decoded.feeds.count == 6)
        if case let .updated(url, feedId, mode, channel, episodes, cursor, hasMore) = decoded.feeds[1] {
            #expect(url == "https://b.example/feed.xml")
            #expect(feedId == "f1")
            #expect(mode == .enclosure)
            #expect(channel.title == "Show")
            #expect(episodes.isEmpty)
            #expect(cursor == "c1")
            #expect(hasMore)
        } else {
            Issue.record("expected updated answer")
        }
        #expect(decoded.feeds[2] == .deferred(url: "https://c.example/feed.xml", reason: .pageBudget))
        #expect(decoded.feeds[3] == .pending(url: "https://d.example/feed.xml"))
        #expect(decoded.feeds[4] == .directOnly(url: "https://e.example/feed.xml", reason: "private_network"))
        #expect(decoded.feeds[5] == .invalid(url: "https://f.example/feed.xml"))

        let disabled = try JSONDecoder().decode(
            FeedSyncResponse.self,
            from: Data(#"{"status":"disabled","features":{"feed_pool_sync":false}}"#.utf8)
        )
        #expect(disabled.status == .disabled)
        #expect(disabled.features == ["feed_pool_sync": false])
        #expect(disabled.feeds.isEmpty)

        let completeChannel = """
            {"title":"","description":"","image_url":"","link":"","categories":[],"author":"","email":""}
            """
        #expect(throws: (any Error).self) {
            _ = try JSONDecoder().decode(FeedSyncAnswer.self, from: Data("""
                {"url":"https://b.example/feed.xml","status":"updated","feed_id":"f1",
                 "identity_mode":"guid","channel":\(completeChannel),"sync_cursor":"c1","has_more":false}
                """.utf8))
        }
        #expect(throws: (any Error).self) {
            _ = try JSONDecoder().decode(FeedSyncAnswer.self, from: Data("""
                {"url":"https://b.example/feed.xml","status":"updated","feed_id":"f1",
                 "identity_mode":"guid","channel":\(completeChannel),"episodes":[],"has_more":false}
                """.utf8))
        }
        #expect(throws: (any Error).self) {
            _ = try JSONDecoder().decode(FeedSyncAnswer.self, from: Data("""
                {"url":"https://b.example/feed.xml","status":"updated","feed_id":"f1",
                 "identity_mode":"guid","channel":\(completeChannel),"episodes":[],"sync_cursor":"c1"}
                """.utf8))
        }
        #expect(throws: (any Error).self) {
            _ = try JSONDecoder().decode(
                FeedSyncResponse.self,
                from: Data(#"{"status":"ok","features":{},"feeds":[]}"#.utf8)
            )
        }
        // `features` is required and non-null for both ok and disabled.
        for body in [
            #"{"status":"ok","has_more":false,"feeds":[]}"#,
            #"{"status":"ok","has_more":false,"features":null,"feeds":[]}"#,
            #"{"status":"disabled"}"#,
            #"{"status":"disabled","features":null}"#,
        ] {
            #expect(throws: (any Error).self) {
                _ = try JSONDecoder().decode(FeedSyncResponse.self, from: Data(body.utf8))
            }
        }

        // All seven channel keys are required; the six string fields accept
        // empty strings but reject explicit null or missing keys.
        var channelObject: [String: Any] = [
            "title": "",
            "description": "",
            "image_url": "",
            "link": "",
            "categories": [],
            "author": "",
            "email": "",
        ]
        func updatedBody(channel: [String: Any]) -> Data {
            let updated: [String: Any] = [
                "url": "https://b.example/feed.xml",
                "status": "updated",
                "feed_id": "f1",
                "identity_mode": "guid",
                "channel": channel,
                "episodes": [],
                "sync_cursor": "c1",
                "has_more": false,
            ]
            return try! JSONSerialization.data(withJSONObject: updated)
        }
        let decodedEmptyChannel = try JSONDecoder().decode(
            FeedSyncAnswer.self, from: updatedBody(channel: channelObject)
        )
        if case let .updated(_, _, _, channel, _, _, _) = decodedEmptyChannel {
            #expect(channel.title == "")
            #expect(channel.description == "")
            #expect(channel.imageUrl == "")
            #expect(channel.link == "")
            #expect(channel.author == "")
            #expect(channel.email == "")
            #expect(channel.categories.isEmpty)
        } else {
            Issue.record("expected updated answer")
        }
        for missingKey in ["title", "description", "image_url", "link", "categories", "author", "email"] {
            var incomplete = channelObject
            incomplete.removeValue(forKey: missingKey)
            #expect(throws: (any Error).self, "\(missingKey)") {
                _ = try JSONDecoder().decode(
                    FeedSyncAnswer.self, from: updatedBody(channel: incomplete)
                )
            }
        }
        for nullableKey in ["title", "description", "image_url", "link", "author", "email"] {
            var nullValue = channelObject
            nullValue[nullableKey] = NSNull()
            #expect(throws: (any Error).self, "\(nullableKey) null") {
                _ = try JSONDecoder().decode(
                    FeedSyncAnswer.self, from: updatedBody(channel: nullValue)
                )
            }
        }
        var nullCategories = channelObject
        nullCategories["categories"] = NSNull()
        #expect(throws: (any Error).self) {
            _ = try JSONDecoder().decode(
                FeedSyncAnswer.self, from: updatedBody(channel: nullCategories)
            )
        }
    }

    // MARK: - Local boundary classifier

    @Test("Only obvious local, private, credential or non-http URLs are isolated for direct fetch")
    func localBoundaryClassifier() {
        let ordinary = [
            "https://feeds.example.com/show.xml",
            "http://podcast.example.org/rss",
            "https://8.8.8.8/feed.xml",
            "https://user.example.com:8443/feed",
            "https://[2001:4860:4860::8888]/feed.xml",
        ]
        for url in ordinary {
            #expect(!FeedSyncURLBoundary.requiresDirectFetch(url), "\(url)")
        }
        let local = [
            "http://localhost:8080/feed.xml",
            "http://127.0.0.1/feed.xml",
            "http://10.0.0.5/feed.xml",
            "http://172.20.10.2/feed.xml",
            "http://192.168.1.4/feed.xml",
            "http://169.254.1.1/feed.xml",
            "http://[::1]/feed.xml",
            "http://[0:0:0:0:0:0:0:1]/feed.xml",
            "http://[::ffff:127.0.0.1]/feed.xml",
            "http://[0:0:0:0:0:ffff:192.168.1.1]/feed.xml",
            "http://[fd12::1]/feed.xml",
            "http://[fc00::abcd]/feed.xml",
            "http://[fe80::1]/feed.xml",
            "http://[febf::1]/feed.xml",
            "http://[::]/feed.xml",
            "http://intranet/feed.xml",
            "http://printer.local/feed.xml",
            "http://user:pass@example.com/feed.xml",
            "https://user@example.com/feed.xml",
            "ftp://example.com/feed.xml",
            "file:///tmp/feed.xml",
            "not a url",
        ]
        for url in local {
            #expect(FeedSyncURLBoundary.requiresDirectFetch(url), "\(url)")
        }
    }

    // MARK: - Parser parity

    @Test("Sync episode/channel mapping matches PodcastFeedParser for identical values")
    func parserParity() throws {
        let feedURL = "https://parity.example/feed.xml"
        let episodeURL = "https://parity.example/ep1.mp3"
        let coverURL = "https://parity.example/cover.jpg"
        let pubDateMs: Int64 = 1_700_000_000_000

        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <rss version="2.0" xmlns:itunes="http://www.itunes.com/dtds/podcast-1.0.dtd">
        <channel>
          <title>  Parity Show  </title>
          <description><![CDATA[<p>Show &amp; notes</p>]]></description>
          <link>https://parity.example</link>
          <category>News</category>
          <category>Tech</category>
          <image><url>https://parity.example/cover.jpg</url></image>
          <itunes:author> Author Name </itunes:author>
          <itunes:owner><itunes:email>mail@example.test</itunes:email></itunes:owner>
          <item>
            <title>  Episode One  </title>
            <description>  Episode &amp; description  </description>
            <guid>guid-ep-1</guid>
            <pubDate>Tue, 14 Nov 2023 22:13:20 GMT</pubDate>
            <enclosure url="https://parity.example/ep1.mp3" length="1" type="audio/mpeg"/>
            <itunes:duration>01:02:03</itunes:duration>
          </item>
        </channel>
        </rss>
        """
        let parsed = try #require(PodcastFeedParser.parse(
            rssFeedUrl: feedURL,
            xmlData: Data(xml.utf8),
            onlyFirstEpisode: false,
            nowEpochMilliseconds: 1_700_000_500_000
        ))
        let parsedSubscription = parsed.subscription
        let parsedEpisode = try #require(parsed.feedEpisodes.first)

        let local = subscription(feedURL, id: 1, title: "Parity Show", lastUpdated: nil)
        let wireChannel = wireChannel(
            title: "  Parity Show  ",
            description: "<p>Show &amp; notes</p>",
            imageUrl: coverURL,
            link: "https://parity.example",
            categories: ["News", "Tech"],
            author: " Author Name ",
            email: "mail@example.test"
        )
        let wireEpisode = wireEpisode(
            episodeURL,
            guid: "guid-ep-1",
            title: "  Episode One  ",
            description: "  Episode & description  ",
            durationMs: 3_723_000,
            pubDateMs: pubDateMs,
            firstSeenMs: 1_700_000_100_000,
            imageUrl: coverURL
        )
        let response = FeedSyncResponse(
            status: .ok,
            hasMore: false,
            feeds: [
                .updated(
                    url: feedURL,
                    feedId: "feed-parity",
                    identityMode: .guid,
                    channel: wireChannel,
                    episodes: [wireEpisode],
                    syncCursor: "cursor-parity",
                    hasMore: false
                ),
            ]
        )
        let plan = FeedSyncPlan.plan(
            response: response,
            requestedURLs: [feedURL],
            subscriptions: [local],
            existingEnclosureURLs: [],
            nowEpochMilliseconds: 1_700_000_200_000
        )
        let merge = try #require(plan.merges.first)
        let syncEpisode = try #require(merge.episodes.first)

        #expect(syncEpisode == parsedEpisode)
        #expect(merge.subscription.title == parsedSubscription.title)
        #expect(merge.subscription.description == parsedSubscription.description)
        #expect(merge.subscription.imageUrl == parsedSubscription.imageUrl)
        #expect(merge.subscription.link == parsedSubscription.link)
        #expect(merge.subscription.categories == parsedSubscription.categories)
        #expect(merge.subscription.author == parsedSubscription.author)
        #expect(merge.subscription.email == parsedSubscription.email)
        #expect(merge.subscription.lastUpdated == parsedSubscription.lastUpdated)
        #expect(syncEpisode.guid == "guid-ep-1")
        #expect(syncEpisode.pubDate == pubDateMs)
        #expect(syncEpisode.channelTitle == "Parity Show")
    }
}
