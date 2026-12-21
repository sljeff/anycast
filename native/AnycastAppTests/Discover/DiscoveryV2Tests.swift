import Foundation
import Testing
import UIKit
import AnycastKit
@testable import Anycast

@Suite(.serialized)
@MainActor
struct DiscoveryV2Tests {

    nonisolated private static let categoryRows: [(Int, String, String)] = [
        (1301, "Arts", "10021"),
        (1321, "Business", "10028"),
        (1303, "Comedy", "10035"),
        (1304, "Education", "10039"),
        (1483, "Fiction", "10044"),
        (1502, "Leisure", "10048"),
        (1511, "Government", "10057"),
        (1487, "History", "10058"),
        (1512, "Health & Fitness", "10059"),
        (1305, "Kids & Family", "10066"),
        (1310, "Music", "10071"),
        (1489, "News", "10075"),
        (1314, "Religion & Spirituality", "10083"),
        (1533, "Science", "10091"),
        (1324, "Society & Culture", "10101"),
        (1545, "Sports", "10107"),
        (1318, "Technology", "10123"),
        (1488, "True Crime", "10124"),
        (1309, "TV & Film", "10125"),
    ]

    nonisolated private static func categoriesData(
        status: String = "ok",
        rows: [(Int, String, String)]? = nil
    ) -> Data {
        let categories = (rows ?? Self.categoryRows).map { id, name, legacy in
            [
                "id": id,
                "name": name,
                "v1_category_id": legacy,
            ] as [String: Any]
        }
        return try! JSONSerialization.data(withJSONObject: [
            "status": status,
            "categories": categories,
        ])
    }

    nonisolated private static func channelJSON(
        feedUrl: String,
        title: String,
        description: String = "Description",
        imageUrl: String = "https://cdn.example.test/img.jpg",
        link: String = "https://example.test/show",
        author: String = "Author",
        appleId: Any? = nil,
        podcastGuid: Any? = nil,
        episodeCount: Any? = nil
    ) -> [String: Any] {
        [
            "feed_url": feedUrl,
            "title": title,
            "description": description,
            "image_url": imageUrl,
            "link": link,
            "author": author,
            "apple_id": appleId ?? NSNull(),
            "podcast_guid": podcastGuid ?? NSNull(),
            "episode_count": episodeCount ?? NSNull(),
        ]
    }

    nonisolated private static func chartData(
        status: String = "ok",
        channels: [[String: Any]],
        nextCursor: String? = nil
    ) -> Data {
        try! JSONSerialization.data(withJSONObject: [
            "status": status,
            "channels": channels,
            "next_cursor": nextCursor ?? NSNull(),
        ])
    }

    nonisolated private static func pageChannels(_ page: Int, count: Int = 20) -> [[String: Any]] {
        (0..<count).map { index in
            Self.channelJSON(
                feedUrl: "https://feeds.example.test/p\(page)-\(index).xml",
                title: "P\(page)-\(index)",
                description: "Description p\(page)-\(index)"
            )
        }
    }

    nonisolated private static func makeAPI() -> APIClient {
        APIClient(
            client: HTTPClient(protocolClasses: [FeedPoolWire.self]),
            tokenProvider: { () async throws -> String? in
                throw URLError(.notConnectedToInternet)
            }
        )
    }

    nonisolated private static func makeCache() -> (DiscoverChannelCache, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DiscoveryV2Tests-\(UUID().uuidString)", isDirectory: true)
        return (DiscoverChannelCache(directory: directory), directory)
    }

    private func waitUntil(
        timeout: TimeInterval = 4,
        _ condition: @MainActor () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    nonisolated private static func v1CategoriesData() -> Data {
        let data: [[String: Any]] = [
            ["id": "10021", "name": "Arts", "image_url": "", "night_image_url": ""],
            ["id": "10028", "name": "Business", "image_url": "", "night_image_url": ""],
        ]
        return try! JSONSerialization.data(withJSONObject: ["data": data])
    }

    nonisolated private static func v1ListData(_ rows: [(String, String, String)]) -> Data {
        let list: [[String: Any]] = rows.map { url, title, description in
            [
                "rss_url": url,
                "title": title,
                "description": description,
                "small_cover_url": "https://cdn.example.test/v1.jpg",
                "link": "https://v1.example.test/show",
                "keywords": ["Arts"],
                "author": "V1 Author",
            ]
        }
        return try! JSONSerialization.data(withJSONObject: ["data": ["list": list]])
    }

    nonisolated private static func chartRecords() -> [FeedPoolWire.Recorded] {
        FeedPoolWire.records().filter { $0.path == "/api/v2/discovery/charts" }
    }

    nonisolated private static func v1Records() -> [FeedPoolWire.Recorded] {
        FeedPoolWire.records().filter {
            $0.path == "/api/categories" || $0.path == "/api/top-channels"
        }
    }

    nonisolated private static func assertNoAuthorization(_ records: [FeedPoolWire.Recorded]) {
        for record in records {
            #expect(record.token == nil)
            #expect(!record.headers.keys.contains { $0.lowercased() == "authorization" })
        }
    }

    // MARK: - API decoding

    @Test("Discovery categories and charts decode strictly and retain full descriptions")
    func strictDecodingAndDescriptionPreservation() throws {
        let categories = try JSONDecoder().decode(
            DiscoveryCategoriesResponse.self, from: Self.categoriesData()
        )
        #expect(categories.status == .ok)
        #expect(categories.retryAfterMs == nil)
        let decoded = try #require(categories.categories)
        #expect(decoded.count == 19)
        #expect(decoded.count == Self.categoryRows.count)
        #expect(Set(decoded.map(\.id)).count == 19)
        #expect(!decoded.contains { $0.name == "Audiobooks" })
        for (index, expected) in Self.categoryRows.enumerated() {
            #expect(decoded[index].id == expected.0)
            #expect(decoded[index].name == expected.1)
            #expect(decoded[index].v1CategoryID == expected.2)
        }

        let failedCategories = try JSONDecoder().decode(
            DiscoveryCategoriesResponse.self,
            from: Data(#"{"status":"failed","retry_after_ms":1234}"#.utf8)
        )
        #expect(failedCategories.status == .failed)
        #expect(failedCategories.retryAfterMs == 1_234)
        let degradedCategories = try JSONDecoder().decode(
            DiscoveryCategoriesResponse.self, from: Self.categoriesData(status: "degraded")
        )
        #expect(degradedCategories.status == .degraded)
        #expect(degradedCategories.categories?.count == 19)

        for invalid in [
            #"{"status":"weird","categories":[]}"#,
            #"{"status":"ok"}"#,
            #"{"status":"ok","categories":[{"id":1301,"name":"Arts"}]}"#,
            #"{"status":"ok","categories":[{"id":0,"name":"Arts","v1_category_id":"10021"}]}"#,
            #"{"status":"ok","categories":[{"id":1301,"name":"","v1_category_id":"10021"}]}"#,
            #"{"status":"ok","categories":[{"id":1301,"name":"Arts","v1_category_id":""}]}"#,
            #"{"status":"disabled","retry_after_ms":60000}"#,
            #"{"status":"failed","retry_after_ms":-1}"#,
        ] {
            #expect(throws: Error.self) {
                _ = try JSONDecoder().decode(
                    DiscoveryCategoriesResponse.self, from: Data(invalid.utf8)
                )
            }
        }

        var duplicateID = Self.categoryRows
        duplicateID[1] = (duplicateID[0].0, duplicateID[1].1, duplicateID[1].2)
        var duplicateLegacy = Self.categoryRows
        duplicateLegacy[1] = (duplicateLegacy[1].0, duplicateLegacy[1].1, duplicateLegacy[0].2)
        for invalidCatalog in [
            Self.categoriesData(rows: Array(Self.categoryRows.prefix(18))),
            Self.categoriesData(rows: duplicateID),
            Self.categoriesData(rows: duplicateLegacy),
            Self.categoriesData(rows: Self.categoryRows + [(9999, "Extra", "99999")]),
        ] {
            #expect(throws: Error.self) {
                _ = try JSONDecoder().decode(
                    DiscoveryCategoriesResponse.self, from: invalidCatalog
                )
            }
        }

        let longDescription = "  " + String(repeating: "<p>Long description 😀 line</p>", count: 350) + "\n "
        #expect(longDescription.utf8.count > 10_000)
        let first = Self.channelJSON(
            feedUrl: "https://feeds.example.test/first.xml",
            title: "  First Show  ",
            description: longDescription,
            imageUrl: "https://cdn.example.test/first.jpg",
            link: "https://example.test/first",
            author: "  First Author  ",
            appleId: 123456,
            podcastGuid: "guid-first",
            episodeCount: 42
        )
        var second = Self.channelJSON(
            feedUrl: "https://feeds.example.test/second.xml",
            title: "Second Show",
            description: "",
            appleId: NSNull(),
            podcastGuid: NSNull(),
            episodeCount: NSNull()
        )
        second.removeValue(forKey: "apple_id")
        second.removeValue(forKey: "podcast_guid")
        second.removeValue(forKey: "episode_count")
        let charts = try JSONDecoder().decode(
            DiscoveryChartsResponse.self,
            from: Self.chartData(channels: [first, second], nextCursor: "cursor-1")
        )
        #expect(charts.status == .ok)
        #expect(charts.nextCursor == "cursor-1")
        #expect(charts.retryAfterMs == nil)
        let channels = try #require(charts.channels)
        #expect(channels.count == 2)
        #expect(channels[0].feedUrl == "https://feeds.example.test/first.xml")
        #expect(channels[0].title == "  First Show  ")
        #expect(channels[0].description == longDescription)
        #expect(channels[0].imageUrl == "https://cdn.example.test/first.jpg")
        #expect(channels[0].link == "https://example.test/first")
        #expect(channels[0].author == "  First Author  ")
        #expect(channels[0].appleId == 123456)
        #expect(channels[0].podcastGuid == "guid-first")
        #expect(channels[0].episodeCount == 42)
        let mapped = channels[0].subscriptionRow
        #expect(mapped.rssFeedUrl == channels[0].feedUrl)
        #expect(mapped.title == "  First Show  ")
        #expect(mapped.description == longDescription)
        #expect(mapped.description?.utf8.count == longDescription.utf8.count)
        #expect(mapped.imageUrl == channels[0].imageUrl)
        #expect(mapped.link == "https://example.test/first")
        #expect(mapped.author == "  First Author  ")
        #expect(mapped.lastUpdated == nil)
        #expect(channels[1].appleId == nil)
        #expect(channels[1].podcastGuid == nil)
        #expect(channels[1].episodeCount == nil)
        #expect(channels[1].description == "")

        let degraded = try JSONDecoder().decode(
            DiscoveryChartsResponse.self,
            from: Self.chartData(status: "degraded", channels: [first], nextCursor: nil)
        )
        #expect(degraded.status == .degraded)
        #expect(degraded.status.isData)
        #expect(degraded.channels?.count == 1)
        #expect(degraded.nextCursor == nil)

        let emptyOK = try JSONDecoder().decode(
            DiscoveryChartsResponse.self,
            from: Self.chartData(status: "ok", channels: [], nextCursor: nil)
        )
        #expect(emptyOK.status == .ok)
        #expect(emptyOK.channels?.isEmpty == true)
        #expect(emptyOK.nextCursor == nil)

        let decodedFailed = try JSONDecoder().decode(
            DiscoveryChartsResponse.self,
            from: Data(#"{"status":"failed","retry_after_ms":9000}"#.utf8)
        )
        #expect(decodedFailed.status == .failed)
        #expect(decodedFailed.status.isData == false)
        #expect(decodedFailed.channels == nil)
        #expect(decodedFailed.nextCursor == nil)
        #expect(decodedFailed.retryAfterMs == 9000)

        let noCursorKey = try JSONSerialization.data(withJSONObject: [
            "status": "ok",
            "channels": [first],
        ])
        let emptyCursor = Self.chartData(channels: [first], nextCursor: "")
        let missingChannelField = {
            var missing = first
            missing.removeValue(forKey: "description")
            return Self.chartData(channels: [missing])
        }()
        let nullDescription = {
            var wrong = first
            wrong["description"] = NSNull()
            return Self.chartData(channels: [wrong])
        }()
        let badOptionalType = {
            var wrong = first
            wrong["apple_id"] = "not-a-number"
            return Self.chartData(channels: [wrong])
        }()
        let emptyFeedURL = Self.chartData(channels: [Self.channelJSON(feedUrl: "", title: "Empty")])
        let degradedEmpty = Self.chartData(status: "degraded", channels: [], nextCursor: nil)
        let emptyWithCursor = Self.chartData(status: "ok", channels: [], nextCursor: "cursor-1")
        let degradedEmptyWithCursor = Self.chartData(
            status: "degraded", channels: [], nextCursor: "cursor-1"
        )
        let tooManyRows = Self.chartData(channels: Self.pageChannels(1, count: 21))
        for invalid in [
            Data(#"{"status":"weird","channels":[],"next_cursor":null}"#.utf8),
            Data(#"{"status":"ok","next_cursor":null}"#.utf8),
            Data(#"{"status":"disabled","retry_after_ms":60000}"#.utf8),
            Data(#"{"status":"failed","retry_after_ms":-1}"#.utf8),
            noCursorKey,
            emptyCursor,
            missingChannelField,
            nullDescription,
            badOptionalType,
            emptyFeedURL,
            degradedEmpty,
            emptyWithCursor,
            degradedEmptyWithCursor,
            tooManyRows,
        ] {
            #expect(throws: Error.self) {
                _ = try JSONDecoder().decode(DiscoveryChartsResponse.self, from: invalid)
            }
        }
    }

    @Test("Public discovery calls omit auth and error codes distinguish cursor failures")
    func publicAPICallsAndErrors() async throws {
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/discovery/categories" {
                return .response(body: Self.categoriesData())
            }
            if record.path == "/api/v2/discovery/charts" {
                let cursor = record.queryItems.first { $0.name == "cursor" }?.value
                return .response(body: Self.chartData(
                    channels: [Self.channelJSON(
                        feedUrl: "https://feeds.example.test/api.xml",
                        title: "API Show"
                    )],
                    nextCursor: cursor == nil ? "cursor-2" : nil
                ))
            }
            return .text(404, "unexpected")
        }
        let api = Self.makeAPI()
        let categories = try await api.discoveryCategoriesV2()
        #expect(categories.categories?.count == 19)
        let first = try await api.discoveryChartsV2(categoryID: 1301, country: "US")
        #expect(first.status == .ok)
        #expect(first.channels?.count == 1)
        #expect(first.nextCursor == "cursor-2")
        let second = try await api.discoveryChartsV2(
            categoryID: "1301", country: "US", cursor: "cursor-2"
        )
        #expect(second.nextCursor == nil)

        let records = FeedPoolWire.records()
        #expect(records.count == 3)
        #expect(records.allSatisfy { $0.method == "GET" })
        Self.assertNoAuthorization(records)
        #expect(records[0].path == "/api/v2/discovery/categories")
        #expect(records[0].queryItems.isEmpty)
        #expect(records[1].path == "/api/v2/discovery/charts")
        #expect(records[1].queryItems.map(\.name) == ["category_id", "country"])
        #expect(records[1].queryItems.map(\.value) == ["1301", "US"])
        #expect(records[2].queryItems.map(\.name) == ["category_id", "country", "cursor"])
        #expect(records[2].queryItems.map(\.value) == ["1301", "US", "cursor-2"])

        FeedPoolWire.reset { _ in
            .response(status: 400, body: Data(#"{"error":"cursor_expired"}"#.utf8))
        }
        do {
            _ = try await api.discoveryChartsV2(
                categoryID: 1301, country: "US", cursor: "old"
            )
            Issue.record("expected cursor_expired")
        } catch let error as V2Error {
            #expect(error.status == 400)
            #expect(error.code == "cursor_expired")
            #expect(error.retryable == false)
            #expect(error.retryAfterSeconds == nil)
        }
        Self.assertNoAuthorization(FeedPoolWire.records())

        FeedPoolWire.reset { _ in
            .response(status: 400, body: Data(#"{"error":"invalid_cursor"}"#.utf8))
        }
        do {
            _ = try await api.discoveryChartsV2(
                categoryID: 1301, country: "US", cursor: "bad"
            )
            Issue.record("expected invalid_cursor")
        } catch let error as V2Error {
            #expect(error.status == 400)
            #expect(error.code == "invalid_cursor")
        }

        FeedPoolWire.reset { _ in
            .response(
                status: 429,
                body: Data(#"{"error":"rate_limited"}"#.utf8),
                headers: ["Retry-After": "17"]
            )
        }
        do {
            _ = try await api.discoveryChartsV2(categoryID: 1301, country: "US")
            Issue.record("expected rate_limited")
        } catch let error as V2Error {
            #expect(error.status == 429)
            #expect(error.code == "rate_limited")
            #expect(error.retryable == true)
            #expect(error.retryAfterSeconds == 17)
        }

        FeedPoolWire.reset { _ in .response(body: Data("<html>bad</html>".utf8)) }
        do {
            _ = try await api.discoveryCategoriesV2()
            Issue.record("expected invalidJSON")
        } catch let error as APIClient.APIError {
            #expect(error == .invalidJSON)
        }

        FeedPoolWire.reset { _ in
            .response(body: Data(#"{"status":"failed","retry_after_ms":60000}"#.utf8))
        }
        let failed = try await api.discoveryCategoriesV2()
        #expect(failed.status == .failed)
        #expect(failed.retryAfterMs == 60_000)
        Self.assertNoAuthorization(FeedPoolWire.records())
    }

    @Test("Discovery V2 charts and Discover models canonicalize unsupported country codes")
    func countryCanonicalization() async throws {
        let (cache, directory) = Self.makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/discovery/categories" {
                return .response(body: Self.categoriesData())
            }
            if record.path == "/api/v2/discovery/charts" {
                return .response(body: Self.chartData(
                    channels: [Self.channelJSON(
                        feedUrl: "https://feeds.example.test/canonical.xml",
                        title: "Canonical Show"
                    )],
                    nextCursor: nil
                ))
            }
            return .text(500, "unexpected")
        }
        let api = Self.makeAPI()
        for input in ["Hant", "Hans", "TW", "", " us "] {
            _ = try await api.discoveryChartsV2(categoryID: 1301, country: input)
        }
        let directRecords = Self.chartRecords()
        #expect(directRecords.count == 5)
        for record in directRecords {
            #expect(record.queryItems.first { $0.name == "country" }?.value == "US")
        }

        FeedPoolWire.reset { record in
            if record.path == "/api/v2/discovery/categories" {
                return .response(body: Self.categoriesData())
            }
            if record.path == "/api/v2/discovery/charts" {
                return .response(body: Self.chartData(
                    channels: [Self.channelJSON(
                        feedUrl: "https://feeds.example.test/model.xml",
                        title: "Model Show"
                    )],
                    nextCursor: nil
                ))
            }
            return .text(500, "unexpected")
        }
        let viewModel = DiscoverViewModel(
            api: api, countryProvider: { "Hant" }, cache: cache
        )
        viewModel.loadCategories()
        await waitUntil {
            guard let page = viewModel.pages[0] else { return false }
            return !viewModel.categoriesLoading && page.hasLoaded && !page.isFetching && !page.isLoading
        }
        let page = try #require(viewModel.pages[0])
        #expect(page.channels.map(\.title) == ["Model Show"])
        #expect(Self.chartRecords().last?.queryItems.first { $0.name == "country" }?.value == "US")
        #expect(cache.load(categoryID: "1301", country: "US", source: .v2)?.count == 1)
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(files.contains("v2_1301_US.json"))

        let direct = DiscoverCategoryPageModel(
            categoryID: "1301", v1CategoryID: "10021", source: .v2, api: api, cache: cache
        )
        direct.load(country: "TW")
        await waitUntil { direct.hasLoaded && !direct.isFetching && !direct.isLoading }
        #expect(Self.chartRecords().last?.queryItems.first { $0.name == "country" }?.value == "US")
        #expect(cache.load(categoryID: "1301", country: "US", source: .v2)?.count == 1)
    }

    // MARK: - Categories and charts integration

    @Test("V2 categories retain legacy ids and degraded charts render without any V1 request")
    func v2CategoriesAndDegradedChart() async throws {
        let (cache, directory) = Self.makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        let longDescription = "  " + String(repeating: "Full chart description 😀 ", count: 500) + " "
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/discovery/categories" {
                return .response(body: Self.categoriesData())
            }
            if record.path == "/api/v2/discovery/charts" {
                return .response(body: Self.chartData(
                    status: "degraded",
                    channels: [
                        Self.channelJSON(
                            feedUrl: "https://feeds.example.test/degraded-1.xml",
                            title: "Degraded One",
                            description: longDescription,
                            appleId: 123
                        ),
                        Self.channelJSON(
                            feedUrl: "https://feeds.example.test/degraded-2.xml",
                            title: "Degraded Two",
                            description: ""
                        ),
                    ],
                    nextCursor: nil
                ))
            }
            return .text(500, "unexpected")
        }
        let viewModel = DiscoverViewModel(
            api: Self.makeAPI(), countryProvider: { "US" }, cache: cache
        )
        viewModel.loadCategories()
        await waitUntil { !viewModel.categoriesLoading }
        #expect(viewModel.categories.count == 19)
        #expect(viewModel.categories.allSatisfy { $0.source == .v2 })
        #expect(viewModel.categories[0].id == "1301")
        #expect(viewModel.categories[0].v1CategoryID == "10021")
        #expect(viewModel.categories[18].name == "TV & Film")
        #expect(viewModel.categories[18].v1CategoryID == "10125")
        #expect(viewModel.categoriesPhase == .loaded(names: Self.categoryRows.map(\.1)))

        await waitUntil {
            guard let page = viewModel.pages[0] else { return false }
            return page.hasLoaded && !page.isFetching && !page.isLoading
        }
        let page = try #require(viewModel.pages[0])
        #expect(page.source == .v2)
        #expect(page.nextCursor == nil)
        #expect(page.channels.map(\.title) == ["Degraded One", "Degraded Two"])
        #expect(page.channels[0].description == longDescription)
        #expect(page.channels[0].description?.utf8.count == longDescription.utf8.count)
        #expect(page.phase == .loaded(rssURLs: page.channels.compactMap(\.rssFeedUrl)))

        let records = FeedPoolWire.records()
        Self.assertNoAuthorization(records)
        #expect(records.filter { $0.path == "/api/v2/discovery/categories" }.count == 1)
        let charts = Self.chartRecords()
        #expect(charts.count == 1)
        #expect(charts[0].queryItems.map(\.name) == ["category_id", "country"])
        #expect(charts[0].queryItems.map(\.value) == ["1301", "US"])
        #expect(Self.v1Records().isEmpty, "degraded is data, never a V1 fallback")
    }

    @Test("V2 category failure, empty list or malformed payload falls back wholly to V1")
    func v2CategoryFailureFallsBackToV1() async throws {
        enum Failure { case malformed, http, empty, failed }
        for failure in [Failure.malformed, .http, .empty, .failed] {
            let (cache, directory) = Self.makeCache()
            defer { try? FileManager.default.removeItem(at: directory) }
            FeedPoolWire.reset { record in
                if record.path == "/api/v2/discovery/categories" {
                    switch failure {
                    case .malformed:
                        return .response(body: Data("not-json".utf8))
                    case .http:
                        return .text(503, "down")
                    case .empty:
                        return .response(body: Data(
                            #"{"status":"ok","categories":[]}"#.utf8
                        ))
                    case .failed:
                        return .response(body: Data(
                            #"{"status":"failed","retry_after_ms":60000}"#.utf8
                        ))
                    }
                }
                if record.path == "/api/categories" {
                    return .response(body: Self.v1CategoriesData())
                }
                if record.path == "/api/top-channels" {
                    let category = record.queryItems.first { $0.name == "category_id" }?.value
                    return .response(body: Self.v1ListData([
                        ("https://v1.example.test/\(category ?? "none").xml", "V1 Chart", "V1 desc"),
                    ]))
                }
                return .text(500, "unexpected")
            }
            let viewModel = DiscoverViewModel(
                api: Self.makeAPI(), countryProvider: { "US" }, cache: cache
            )
            viewModel.loadCategories()
            await waitUntil {
                guard let page = viewModel.pages[0] else { return false }
                return !viewModel.categoriesLoading && !page.isFetching && !page.isLoading
            }
            #expect(viewModel.categories.map(\.name) == ["Arts", "Business"])
            #expect(viewModel.categories.map(\.id) == ["10021", "10028"])
            #expect(viewModel.categories.map(\.v1CategoryID) == ["10021", "10028"])
            #expect(viewModel.categories.allSatisfy { $0.source == .v1 })
            let page = try #require(viewModel.pages[0])
            #expect(page.source == .v1)
            #expect(page.channels.map(\.title) == ["V1 Chart"])
            let v1Charts = FeedPoolWire.records().filter { $0.path == "/api/top-channels" }
            #expect(v1Charts.count == 1)
            #expect(v1Charts[0].queryItems.first { $0.name == "category_id" }?.value == "10021")
            #expect(v1Charts[0].queryItems.first { $0.name == "country" }?.value == "US")
            #expect(Self.chartRecords().isEmpty, "V1 category mode never calls V2 charts")
            Self.assertNoAuthorization(FeedPoolWire.records())
        }
    }

    @Test("V2 categories with 18, 20 or duplicate ids/legacy ids fall back wholly to V1")
    func v2CategoriesRequireNineteenUniqueIDs() async throws {
        var duplicateID = Self.categoryRows
        duplicateID[1] = (duplicateID[0].0, duplicateID[1].1, duplicateID[1].2)
        var duplicateLegacy = Self.categoryRows
        duplicateLegacy[1] = (duplicateLegacy[1].0, duplicateLegacy[1].1, duplicateLegacy[0].2)
        let malformedCatalogs: [Data] = [
            Self.categoriesData(rows: Array(Self.categoryRows.prefix(18))),
            Self.categoriesData(rows: Self.categoryRows + [(9999, "Extra", "99999")]),
            Self.categoriesData(rows: duplicateID),
            Self.categoriesData(rows: duplicateLegacy),
        ]
        for catalog in malformedCatalogs {
            let (cache, directory) = Self.makeCache()
            defer { try? FileManager.default.removeItem(at: directory) }
            FeedPoolWire.reset { record in
                if record.path == "/api/v2/discovery/categories" {
                    return .response(body: catalog)
                }
                if record.path == "/api/categories" {
                    return .response(body: Self.v1CategoriesData())
                }
                if record.path == "/api/top-channels" {
                    let category = record.queryItems.first { $0.name == "category_id" }?.value
                    return .response(body: Self.v1ListData([
                        ("https://v1.example.test/\(category ?? "none").xml", "V1 Chart", "desc"),
                    ]))
                }
                return .text(500, "unexpected")
            }
            let viewModel = DiscoverViewModel(
                api: Self.makeAPI(), countryProvider: { "US" }, cache: cache
            )
            viewModel.loadCategories()
            await waitUntil {
                guard let page = viewModel.pages[0] else { return false }
                return !viewModel.categoriesLoading && !page.isFetching && !page.isLoading
            }
            #expect(viewModel.categories.count == 2)
            #expect(viewModel.categories.allSatisfy { $0.source == .v1 })
            #expect(viewModel.categories.map(\.id) == ["10021", "10028"])
            let page = try #require(viewModel.pages[0])
            #expect(page.source == .v1)
            #expect(page.channels.map(\.title) == ["V1 Chart"])
            #expect(FeedPoolWire.records().filter { $0.path == "/api/v2/discovery/categories" }
                .count == 1)
            #expect(Self.chartRecords().isEmpty, "malformed V2 catalog must not request V2 charts")
            let v1 = FeedPoolWire.records().filter { $0.path == "/api/top-channels" }
            #expect(v1.count == 1)
            #expect(v1[0].queryItems.first { $0.name == "category_id" }?.value == "10021")
        }
    }

    @Test("First V2 chart malformed or HTTP failure falls back through the legacy id")
    func firstChartFailureUsesLegacyID() async throws {
        enum Failure { case malformed, http }
        for failure in [Failure.malformed, .http] {
            let (cache, directory) = Self.makeCache()
            defer { try? FileManager.default.removeItem(at: directory) }
            FeedPoolWire.reset { record in
                if record.path == "/api/v2/discovery/charts" {
                    switch failure {
                    case .malformed:
                        return .response(body: Data("broken".utf8))
                    case .http:
                        return .text(503, "down")
                    }
                }
                if record.path == "/api/top-channels" {
                    let category = record.queryItems.first { $0.name == "category_id" }?.value
                    return .response(body: Self.v1ListData([
                        ("https://v1.example.test/chart.xml", "V1 \(category ?? "none")", "desc"),
                    ]))
                }
                return .text(500, "unexpected")
            }
            let model = DiscoverCategoryPageModel(
                categoryID: "1301", v1CategoryID: "10021", source: .v2,
                api: Self.makeAPI(), cache: cache
            )
            model.load(country: "US")
            await waitUntil { model.hasLoaded && !model.isFetching && !model.isLoading }
            #expect(model.source == .v1)
            #expect(model.channels.map(\.title) == ["V1 10021"])
            #expect(model.nextCursor == nil)
            let charts = Self.chartRecords()
            #expect(charts.count == 1)
            #expect(charts[0].queryItems.map(\.value) == ["1301", "US"])
            let v1 = FeedPoolWire.records().filter { $0.path == "/api/top-channels" }
            #expect(v1.count == 1)
            #expect(v1[0].queryItems.map(\.value) == ["10021", "US"])
            Self.assertNoAuthorization(FeedPoolWire.records())
        }
    }

    @Test("Malformed first V2 chart pages fall back to V1 using the legacy id")
    func malformedFirstChartPagesFallBackToV1() async throws {
        enum Kind { case degradedEmpty, emptyWithCursor, tooManyRows, invalidJSON }
        for kind in [Kind.degradedEmpty, .emptyWithCursor, .tooManyRows, .invalidJSON] {
            let (cache, directory) = Self.makeCache()
            defer { try? FileManager.default.removeItem(at: directory) }
            FeedPoolWire.reset { record in
                if record.path == "/api/v2/discovery/charts" {
                    switch kind {
                    case .degradedEmpty:
                        return .response(body: Self.chartData(
                            status: "degraded", channels: [], nextCursor: nil
                        ))
                    case .emptyWithCursor:
                        return .response(body: Self.chartData(
                            status: "ok", channels: [], nextCursor: "c1"
                        ))
                    case .tooManyRows:
                        return .response(body: Self.chartData(
                            channels: Self.pageChannels(1, count: 21), nextCursor: nil
                        ))
                    case .invalidJSON:
                        return .response(body: Data("not-json".utf8))
                    }
                }
                if record.path == "/api/top-channels" {
                    return .response(body: Self.v1ListData([
                        ("https://v1.example.test/fallback.xml", "V1 Fallback", "V1 desc"),
                    ]))
                }
                return .text(500, "unexpected")
            }
            let model = DiscoverCategoryPageModel(
                categoryID: "1301", v1CategoryID: "10021", source: .v2,
                api: Self.makeAPI(), cache: cache
            )
            model.load(country: "US")
            await waitUntil { model.hasLoaded && !model.isFetching && !model.isLoading }
            #expect(model.source == .v1)
            #expect(model.channels.map(\.title) == ["V1 Fallback"])
            #expect(model.nextCursor == nil)
            #expect(Self.chartRecords().count == 1)
            let v1 = FeedPoolWire.records().filter { $0.path == "/api/top-channels" }
            #expect(v1.count == 1)
            #expect(v1[0].queryItems.map(\.value) == ["10021", "US"])
            #expect(Self.v1Records().count == 1)
        }
    }

    @Test("Failed first V2 chart falls back with the legacy id and writes only the V1 cache key")
    func firstChartFallbackAndCacheKeys() async throws {
        let (cache, directory) = Self.makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        let oldV1Rows = [
            SubscriptionRow(
                rssFeedUrl: "https://v1.example.test/old.xml",
                title: "Old V1 Cached",
                description: "Old V1 description"
            ),
        ]
        cache.save(oldV1Rows, categoryID: "10021", country: "US", source: .v1)
        let chartGate = DispatchSemaphore(value: 0)
        let v1Gate = DispatchSemaphore(value: 0)
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/discovery/charts" {
                return .response(body: Data(
                    #"{"status":"failed","retry_after_ms":60000}"#.utf8
                )).gated(chartGate)
            }
            if record.path == "/api/top-channels" {
                let category = record.queryItems.first { $0.name == "category_id" }?.value
                return .response(body: Self.v1ListData([
                    ("https://v1.example.test/\(category ?? "none").xml", "New V1 Chart", "desc"),
                ])).gated(v1Gate)
            }
            return .text(500, "unexpected")
        }
        let model = DiscoverCategoryPageModel(
            categoryID: "1301", v1CategoryID: "10021", source: .v2,
            api: Self.makeAPI(), cache: cache
        )
        model.load(country: "US")
        await waitUntil { Self.chartRecords().count == 1 }
        #expect(model.channels.isEmpty, "the V2 source must not preload V1 cache")
        chartGate.signal()
        await waitUntil { FeedPoolWire.records().contains { $0.path == "/api/top-channels" } }
        #expect(model.source == .v1)
        #expect(model.channels.map(\.title) == ["Old V1 Cached"])
        v1Gate.signal()
        await waitUntil { model.hasLoaded && !model.isFetching && !model.isLoading }
        #expect(model.source == .v1)
        #expect(model.channels.map(\.title) == ["New V1 Chart"])
        #expect(model.nextCursor == nil)
        #expect(cache.load(categoryID: "10021", country: "US", source: .v1)?.map(\.title)
            == ["New V1 Chart"])
        #expect(cache.load(categoryID: "1301", country: "US", source: .v2) == nil)
        let charts = Self.chartRecords()
        #expect(charts.count == 1)
        #expect(charts[0].queryItems.first { $0.name == "category_id" }?.value == "1301")
        let v1 = FeedPoolWire.records().filter { $0.path == "/api/top-channels" }
        #expect(v1.count == 1)
        #expect(v1[0].queryItems.first { $0.name == "category_id" }?.value == "10021")
        #expect(v1[0].queryItems.first { $0.name == "country" }?.value == "US")
        Self.assertNoAuthorization(FeedPoolWire.records())
    }

    @Test("Cache keys isolate V1 and V2 entries and ignore unversioned legacy files")
    func cacheSourceIsolation() throws {
        let (cache, directory) = Self.makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        let v1Rows = [
            SubscriptionRow(
                rssFeedUrl: "https://v1.example.test/feed.xml",
                title: "V1 Cached",
                description: "V1 description"
            ),
        ]
        cache.save(v1Rows, categoryID: "10021", country: "US", source: .v1)
        #expect(cache.load(categoryID: "10021", country: "US", source: .v1)?.map(\.title)
            == ["V1 Cached"])
        #expect(cache.load(categoryID: "10021", country: "US", source: .v2) == nil)

        let v2Rows = [
            SubscriptionRow(
                rssFeedUrl: "https://v2.example.test/feed.xml",
                title: "V2 Cached",
                description: "V2 description",
                imageUrl: "https://v2.example.test/art.jpg",
                link: "https://v2.example.test/show",
                categories: nil,
                author: "V2 Author",
                email: nil
            ),
        ]
        cache.save(v2Rows, categoryID: "1301", country: "US", source: .v2)
        let loaded = try #require(cache.load(categoryID: "1301", country: "US", source: .v2))
        #expect(loaded.count == 1)
        #expect(loaded[0].description == "V2 description")
        #expect(loaded[0].imageUrl == "https://v2.example.test/art.jpg")
        #expect(loaded[0].link == "https://v2.example.test/show")
        #expect(loaded[0].author == "V2 Author")
        #expect(cache.load(categoryID: "1301", country: "US", source: .v1) == nil)
        #expect(cache.load(categoryID: "1301", country: "DE", source: .v2) == nil)

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let legacy = try JSONSerialization.data(withJSONObject: [[
            "rssFeedUrl": "https://legacy.example.test/feed.xml",
            "title": "Legacy Unversioned",
        ]])
        try legacy.write(to: directory.appendingPathComponent("10021_US.json"))
        #expect(cache.load(categoryID: "10021", country: "US", source: .v1)?.map(\.title)
            == ["V1 Cached"])
        #expect(cache.load(categoryID: "10021", country: "US", source: .v2) == nil)
    }

    // MARK: - Paging and cancellation

    @Test("V2 paging appends at most 20 unseen rows, allows one in-flight page and stops on null")
    func cursorPagingSingleFlightAndDedup() async throws {
        let (cache, directory) = Self.makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        let gate = DispatchSemaphore(value: 0)
        let page2Channels = Self.pageChannels(2, count: 20)
        let page2Data = Self.chartData(channels: page2Channels, nextCursor: "c3")
        let page3Channels: [[String: Any]] = [
            page2Channels[0],
            page2Channels[1],
            Self.channelJSON(
                feedUrl: "https://feeds.example.test/p3-0.xml", title: "P3-0",
                description: "Description p3-0"
            ),
            Self.channelJSON(
                feedUrl: "https://feeds.example.test/p3-1.xml", title: "P3-1",
                description: "Description p3-1"
            ),
            Self.channelJSON(
                feedUrl: "https://feeds.example.test/p3-2.xml", title: "P3-2",
                description: "Description p3-2"
            ),
        ]
        #expect(page3Channels.count == 5)
        let page3Data = Self.chartData(channels: page3Channels, nextCursor: nil)
        FeedPoolWire.reset { record in
            guard record.path == "/api/v2/discovery/charts" else {
                return .text(500, "unexpected")
            }
            let cursor = record.queryItems.first { $0.name == "cursor" }?.value
            switch cursor {
            case nil:
                return .response(body: Self.chartData(
                    channels: Self.pageChannels(1), nextCursor: "c2"
                ))
            case "c2":
                return .response(body: page2Data).gated(gate)
            case "c3":
                return .response(body: page3Data)
            default:
                return .text(400, "bad cursor")
            }
        }
        let model = DiscoverCategoryPageModel(
            categoryID: "1301", v1CategoryID: "10021", source: .v2,
            api: Self.makeAPI(), cache: cache
        )
        model.load(country: "US")
        await waitUntil { model.hasLoaded && !model.isFetching && !model.isLoading }
        #expect(model.channels.count == 20)
        #expect(model.channels.map(\.title) == (0..<20).map { "P1-\($0)" })
        #expect(model.nextCursor == "c2")
        #expect(model.source == .v2)

        let first = Task { await model.loadMoreIfNeeded() }
        let second = Task { await model.loadMoreIfNeeded() }
        await waitUntil { Self.chartRecords().count == 2 }
        try? await Task.sleep(for: .milliseconds(60))
        let c2Records = Self.chartRecords().filter {
            $0.queryItems.first { $0.name == "cursor" }?.value == "c2"
        }
        #expect(c2Records.count == 1, "at most one next-page request is in flight")
        #expect(model.channels.count == 20)
        #expect(model.isLoadingMore)
        gate.signal()
        await first.value
        await second.value
        #expect(model.channels.count == 40)
        #expect(model.channels.map(\.title) == (0..<20).map { "P1-\($0)" }
            + (0..<20).map { "P2-\($0)" })
        #expect(model.nextCursor == "c3")
        #expect(!model.isLoadingMore)

        await model.loadMoreIfNeeded()
        #expect(model.channels.count == 43, "duplicate rows are skipped and final page may be shorter")
        #expect(model.channels.suffix(3).map(\.title) == ["P3-0", "P3-1", "P3-2"])
        #expect(Set(model.channels.compactMap(\.rssFeedUrl)).count == 43)
        #expect(model.nextCursor == nil)
        let requestsAfterEnd = Self.chartRecords().count
        #expect(requestsAfterEnd == 3)
        await model.loadMoreIfNeeded()
        #expect(Self.chartRecords().count == requestsAfterEnd, "null cursor ends paging")
        #expect(Self.chartRecords().map {
            $0.queryItems.first { $0.name == "cursor" }?.value
        } == [nil, "c2", "c3"])
        #expect(Self.chartRecords().filter { $0.queryItems.first { $0.name == "cursor" } == nil }
            .count == 1)
        #expect(Self.v1Records().isEmpty)
    }

    @Test("Later-page failure keeps V2 rows with Retry and never calls V1")
    func laterPageFailurePreservesRows() async throws {
        enum Variant {
            case http500, invalidCursor, failedPayload, cursorExpiredWrongStatus,
                degradedEmpty, emptyWithCursor, tooManyRows
        }
        for variant in [
            Variant.http500, .invalidCursor, .failedPayload, .cursorExpiredWrongStatus,
            .degradedEmpty, .emptyWithCursor, .tooManyRows,
        ] {
            let (cache, directory) = Self.makeCache()
            defer { try? FileManager.default.removeItem(at: directory) }
            FeedPoolWire.reset { record in
                if record.path == "/api/v2/discovery/charts" {
                    let cursor = record.queryItems.first { $0.name == "cursor" }?.value
                    if cursor == nil {
                        return .response(body: Self.chartData(
                            channels: Self.pageChannels(1), nextCursor: "c2"
                        ))
                    }
                    switch variant {
                    case .http500:
                        return .text(500, "page down")
                    case .invalidCursor:
                        return .response(
                            status: 400,
                            body: Data(#"{"error":"invalid_cursor"}"#.utf8)
                        )
                    case .failedPayload:
                        return .response(body: Data(
                            #"{"status":"failed","retry_after_ms":60000}"#.utf8
                        ))
                    case .cursorExpiredWrongStatus:
                        return .response(
                            status: 500,
                            body: Data(#"{"error":"cursor_expired"}"#.utf8)
                        )
                    case .degradedEmpty:
                        return .response(body: Self.chartData(
                            status: "degraded", channels: [], nextCursor: nil
                        ))
                    case .emptyWithCursor:
                        return .response(body: Self.chartData(
                            status: "ok", channels: [], nextCursor: "c3"
                        ))
                    case .tooManyRows:
                        return .response(body: Self.chartData(
                            channels: Self.pageChannels(2, count: 21), nextCursor: nil
                        ))
                    }
                }
                return .text(500, "unexpected")
            }
            let model = DiscoverCategoryPageModel(
                categoryID: "1301", v1CategoryID: "10021", source: .v2,
                api: Self.makeAPI(), cache: cache
            )
            model.load(country: "US")
            await waitUntil { model.hasLoaded && !model.isFetching && !model.isLoading }
            #expect(model.channels.count == 20)
            await model.loadMoreIfNeeded()
            #expect(model.source == .v2)
            #expect(model.channels.map(\.title) == (0..<20).map { "P1-\($0)" })
            #expect(model.channels.count == 20)
            #expect(model.updateFailed)
            #expect(!model.failed)
            #expect(model.display(skeletonDue: true) == .contentWithRetry)
            #expect(model.nextCursor == "c2")
            #expect(Self.v1Records().isEmpty)
            let recordCount = Self.chartRecords().count
            await model.loadMoreIfNeeded()
            #expect(Self.chartRecords().count == recordCount, "failed page does not auto-retry on scroll")
            #expect(Self.v1Records().isEmpty)
        }
    }

    @Test("Country change and source switch discard late responses and reset cursors")
    func countryChangeAndSourceSwitchInvalidateLateResponses() async throws {
        // Country change while a continuation request is in flight.
        do {
            let (cache, directory) = Self.makeCache()
            defer { try? FileManager.default.removeItem(at: directory) }
            let lateGate = DispatchSemaphore(value: 0)
            FeedPoolWire.reset { record in
                guard record.path == "/api/v2/discovery/charts" else {
                    return .text(500, "unexpected")
                }
                let country = record.queryItems.first { $0.name == "country" }?.value
                let cursor = record.queryItems.first { $0.name == "cursor" }?.value
                if country == "US", cursor == nil {
                    return .response(body: Self.chartData(
                        channels: Self.pageChannels(1), nextCursor: "c-us"
                    ))
                }
                if country == "US", cursor == "c-us" {
                    return .response(body: Self.chartData(
                        channels: [
                            Self.channelJSON(
                                feedUrl: "https://feeds.example.test/late-us.xml",
                                title: "US LATE"
                            ),
                        ],
                        nextCursor: nil
                    )).gated(lateGate)
                }
                if country == "DE", cursor == nil {
                    return .response(body: Self.chartData(
                        channels: [
                            Self.channelJSON(
                                feedUrl: "https://feeds.example.test/de-0.xml",
                                title: "DE-0"
                            ),
                            Self.channelJSON(
                                feedUrl: "https://feeds.example.test/de-1.xml",
                                title: "DE-1"
                            ),
                        ],
                        nextCursor: nil
                    ))
                }
                return .text(500, "unexpected")
            }
            let model = DiscoverCategoryPageModel(
                categoryID: "1301", v1CategoryID: "10021", source: .v2,
                api: Self.makeAPI(), cache: cache
            )
            model.load(country: "US")
            await waitUntil { model.hasLoaded && !model.isFetching && !model.isLoading }
            #expect(model.channels.count == 20)
            let pageTask = Task { await model.loadMoreIfNeeded() }
            await waitUntil {
                Self.chartRecords().contains {
                    $0.queryItems.first { $0.name == "cursor" }?.value == "c-us"
                }
            }
            model.load(country: "DE")
            await waitUntil {
                model.hasLoaded && !model.isFetching && !model.isLoading
                    && model.channels.count == 2
            }
            #expect(model.channels.map(\.title) == ["DE-0", "DE-1"])
            #expect(model.nextCursor == nil)
            lateGate.signal()
            await pageTask.value
            try? await Task.sleep(for: .milliseconds(60))
            #expect(model.channels.map(\.title) == ["DE-0", "DE-1"])
            #expect(model.source == .v2)
            let dePages = Self.chartRecords().filter {
                $0.queryItems.first { $0.name == "country" }?.value == "DE"
            }
            #expect(dePages.count == 1)
            #expect(dePages[0].queryItems.first { $0.name == "cursor" } == nil)
        }

        // V1 fallback is in flight when a manual reload switches back to V2.
        do {
            let (cache, directory) = Self.makeCache()
            defer { try? FileManager.default.removeItem(at: directory) }
            let v1Gate = DispatchSemaphore(value: 0)
            let v2Calls = FeedPoolLocked(0)
            FeedPoolWire.reset { record in
                if record.path == "/api/v2/discovery/charts" {
                    let count = v2Calls.get()
                    v2Calls.set(count + 1)
                    if count == 0 {
                        return .response(body: Data(
                            #"{"status":"failed","retry_after_ms":60000}"#.utf8
                        ))
                    }
                    return .response(body: Self.chartData(
                        channels: [
                            Self.channelJSON(
                                feedUrl: "https://feeds.example.test/v2-new.xml",
                                title: "V2 NEW"
                            ),
                        ],
                        nextCursor: nil
                    ))
                }
                if record.path == "/api/top-channels" {
                    return .response(body: Self.v1ListData([
                        ("https://v1.example.test/late.xml", "V1 LATE", "V1 late desc"),
                    ])).gated(v1Gate)
                }
                return .text(500, "unexpected")
            }
            let model = DiscoverCategoryPageModel(
                categoryID: "1301", v1CategoryID: "10021", source: .v2,
                api: Self.makeAPI(), cache: cache
            )
            model.load(country: "US")
            await waitUntil { FeedPoolWire.records().contains { $0.path == "/api/top-channels" } }
            #expect(model.source == .v1)
            model.load(country: "US")
            await waitUntil {
                model.hasLoaded && !model.isFetching && !model.isLoading
                    && model.channels.map(\.title) == ["V2 NEW"]
            }
            #expect(model.source == .v2)
            v1Gate.signal()
            try? await Task.sleep(for: .milliseconds(80))
            #expect(model.channels.map(\.title) == ["V2 NEW"])
            #expect(model.source == .v2)
            #expect(v2Calls.get() == 2)
            #expect(FeedPoolWire.records().filter { $0.path == "/api/top-channels" }.count == 1)
        }
    }

    @Test("cursor_expired keeps rows visible, restarts page 1 without V1, and replaces only on success")
    func cursorExpiredRecovery() async throws {
        // Successful restart replaces old rows only after page 1 answers.
        do {
            let (cache, directory) = Self.makeCache()
            defer { try? FileManager.default.removeItem(at: directory) }
            let restartGate = DispatchSemaphore(value: 0)
            let nilCursorCalls = FeedPoolLocked(0)
            FeedPoolWire.reset { record in
                guard record.path == "/api/v2/discovery/charts" else {
                    return .text(500, "unexpected")
                }
                let cursor = record.queryItems.first { $0.name == "cursor" }?.value
                if cursor == "c2" {
                    return .response(
                        status: 400,
                        body: Data(#"{"error":"cursor_expired"}"#.utf8)
                    )
                }
                let call = nilCursorCalls.get()
                nilCursorCalls.set(call + 1)
                if call == 0 {
                    return .response(body: Self.chartData(
                        channels: Self.pageChannels(1), nextCursor: "c2"
                    ))
                }
                return .response(body: Self.chartData(
                    channels: [
                        Self.channelJSON(
                            feedUrl: "https://feeds.example.test/restart-0.xml",
                            title: "Restart 0",
                            description: "Restarted description"
                        ),
                        Self.channelJSON(
                            feedUrl: "https://feeds.example.test/restart-1.xml",
                            title: "Restart 1"
                        ),
                    ],
                    nextCursor: "c-restart"
                )).gated(restartGate)
            }
            let model = DiscoverCategoryPageModel(
                categoryID: "1301", v1CategoryID: "10021", source: .v2,
                api: Self.makeAPI(), cache: cache
            )
            model.load(country: "US")
            await waitUntil { model.hasLoaded && !model.isFetching && !model.isLoading }
            #expect(model.channels.count == 20)
            #expect(model.nextCursor == "c2")
            let recoveryTask = Task { await model.loadMoreIfNeeded() }
            await waitUntil { Self.chartRecords().count == 3 }
            #expect(model.channels.map(\.title) == (0..<20).map { "P1-\($0)" },
                    "old rows stay visible while restart is in flight")
            #expect(model.source == .v2)
            #expect(!model.updateFailed)
            #expect(!model.failed)
            #expect(Self.v1Records().isEmpty)
            restartGate.signal()
            await recoveryTask.value
            #expect(model.channels.map(\.title) == ["Restart 0", "Restart 1"])
            #expect(model.channels[0].description == "Restarted description")
            #expect(model.nextCursor == "c-restart")
            #expect(model.source == .v2)
            #expect(!model.isFetching)
            #expect(!model.updateFailed)
            #expect(Self.v1Records().isEmpty)
            let requests = Self.chartRecords()
            #expect(requests.count == 3)
            #expect(requests[1].queryItems.first { $0.name == "cursor" }?.value == "c2")
            #expect(requests[2].queryItems.first { $0.name == "cursor" } == nil)
            #expect(requests.allSatisfy {
                $0.queryItems.first { $0.name == "category_id" }?.value == "1301"
            })
            Self.assertNoAuthorization(FeedPoolWire.records())
        }

        // A failed restart keeps the old rows and never calls V1.
        do {
            let (cache, directory) = Self.makeCache()
            defer { try? FileManager.default.removeItem(at: directory) }
            let nilCursorCalls = FeedPoolLocked(0)
            FeedPoolWire.reset { record in
                guard record.path == "/api/v2/discovery/charts" else {
                    return .text(500, "unexpected")
                }
                let cursor = record.queryItems.first { $0.name == "cursor" }?.value
                if cursor == "c2" {
                    return .response(
                        status: 400,
                        body: Data(#"{"error":"cursor_expired"}"#.utf8)
                    )
                }
                let call = nilCursorCalls.get()
                nilCursorCalls.set(call + 1)
                if call == 0 {
                    return .response(body: Self.chartData(
                        channels: Self.pageChannels(1), nextCursor: "c2"
                    ))
                }
                return .text(500, "restart failed")
            }
            let model = DiscoverCategoryPageModel(
                categoryID: "1301", v1CategoryID: "10021", source: .v2,
                api: Self.makeAPI(), cache: cache
            )
            model.load(country: "US")
            await waitUntil { model.hasLoaded && !model.isFetching && !model.isLoading }
            await model.loadMoreIfNeeded()
            #expect(model.channels.map(\.title) == (0..<20).map { "P1-\($0)" })
            #expect(model.source == .v2)
            #expect(model.updateFailed)
            #expect(!model.failed)
            #expect(model.display(skeletonDue: true) == .contentWithRetry)
            #expect(model.nextCursor == nil)
            #expect(Self.chartRecords().count == 3)
            #expect(Self.v1Records().isEmpty)
        }

        // A degraded-empty malformed restart keeps the old rows and never V1.
        do {
            let (cache, directory) = Self.makeCache()
            defer { try? FileManager.default.removeItem(at: directory) }
            let nilCursorCalls = FeedPoolLocked(0)
            FeedPoolWire.reset { record in
                guard record.path == "/api/v2/discovery/charts" else {
                    return .text(500, "unexpected")
                }
                let cursor = record.queryItems.first { $0.name == "cursor" }?.value
                if cursor == "c2" {
                    return .response(
                        status: 400,
                        body: Data(#"{"error":"cursor_expired"}"#.utf8)
                    )
                }
                let call = nilCursorCalls.get()
                nilCursorCalls.set(call + 1)
                if call == 0 {
                    return .response(body: Self.chartData(
                        channels: Self.pageChannels(1), nextCursor: "c2"
                    ))
                }
                return .response(body: Self.chartData(
                    status: "degraded", channels: [], nextCursor: nil
                ))
            }
            let model = DiscoverCategoryPageModel(
                categoryID: "1301", v1CategoryID: "10021", source: .v2,
                api: Self.makeAPI(), cache: cache
            )
            model.load(country: "US")
            await waitUntil { model.hasLoaded && !model.isFetching && !model.isLoading }
            await model.loadMoreIfNeeded()
            #expect(model.channels.map(\.title) == (0..<20).map { "P1-\($0)" })
            #expect(model.source == .v2)
            #expect(model.updateFailed)
            #expect(!model.failed)
            #expect(model.display(skeletonDue: true) == .contentWithRetry)
            #expect(model.nextCursor == nil)
            #expect(Self.chartRecords().count == 3)
            #expect(Self.v1Records().isEmpty)
        }
    }

    @Test("Legal empty V2 chart clears cached rows and a rebuilt model never resurrects them")
    func emptyChartClearsCache() async throws {
        let (cache, directory) = Self.makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        cache.save(
            [
                SubscriptionRow(
                    rssFeedUrl: "https://old-cache.example.test/feed.xml",
                    title: "Old Cached Row",
                    description: "Old cached description",
                    link: "https://old-cache.example.test/show"
                ),
            ],
            categoryID: "1301", country: "US", source: .v2
        )
        let gate = DispatchSemaphore(value: 0)
        let calls = FeedPoolLocked(0)
        FeedPoolWire.reset { record in
            guard record.path == "/api/v2/discovery/charts" else {
                return .text(500, "unexpected")
            }
            let call = calls.get()
            calls.set(call + 1)
            let outcome = FeedPoolWire.Outcome.response(body: Self.chartData(
                status: "ok", channels: [], nextCursor: nil
            ))
            return call == 0 ? outcome : outcome.gated(gate)
        }
        let first = DiscoverCategoryPageModel(
            categoryID: "1301", v1CategoryID: "10021", source: .v2,
            api: Self.makeAPI(), cache: cache
        )
        first.load(country: "US")
        await waitUntil { first.hasLoaded && !first.isFetching && !first.isLoading }
        #expect(first.source == .v2)
        #expect(first.channels.isEmpty)
        #expect(first.nextCursor == nil)
        #expect(cache.load(categoryID: "1301", country: "US", source: .v2)?.isEmpty == true)

        let rebuilt = DiscoverCategoryPageModel(
            categoryID: "1301", v1CategoryID: "10021", source: .v2,
            api: Self.makeAPI(), cache: cache
        )
        rebuilt.load(country: "US")
        await waitUntil { Self.chartRecords().count == 2 }
        #expect(rebuilt.channels.isEmpty, "empty cached chart must not preload old rows")
        gate.signal()
        await waitUntil { rebuilt.hasLoaded && !rebuilt.isFetching && !rebuilt.isLoading }
        #expect(rebuilt.source == .v2)
        #expect(rebuilt.channels.isEmpty)
        #expect(rebuilt.nextCursor == nil)
        #expect(Self.v1Records().isEmpty)
    }

    @Test("Cache differs compares every displayed and seed field")
    func differsCoversAllDisplayAndSeedFields() {
        let base = SubscriptionRow(
            rssFeedUrl: "https://feeds.example.test/base.xml",
            title: "Base Title",
            description: "Base Description",
            imageUrl: "https://cdn.example.test/base.jpg",
            link: "https://example.test/base",
            categories: "Arts,News",
            author: "Base Author",
            email: "base@example.test"
        )
        #expect(!DiscoverChannelCache.differs([base], [base]))
        var changed = base
        changed.description = "Changed Description"
        #expect(DiscoverChannelCache.differs([base], [changed]))
        changed = base
        changed.link = "https://example.test/changed"
        #expect(DiscoverChannelCache.differs([base], [changed]))
        changed = base
        changed.categories = "Arts"
        #expect(DiscoverChannelCache.differs([base], [changed]))
        changed = base
        changed.email = "changed@example.test"
        #expect(DiscoverChannelCache.differs([base], [changed]))
        changed = base
        changed.author = "Changed Author"
        #expect(DiscoverChannelCache.differs([base], [changed]))
        changed = base
        changed.title = "Changed Title"
        #expect(DiscoverChannelCache.differs([base], [changed]))
        changed = base
        changed.imageUrl = "https://cdn.example.test/changed.jpg"
        #expect(DiscoverChannelCache.differs([base], [changed]))
        changed = base
        changed.rssFeedUrl = "https://feeds.example.test/changed.xml"
        #expect(DiscoverChannelCache.differs([base], [changed]))
    }

    @Test("Same-URL same-order refresh updates model, visible cell and tap seed")
    func sameURLRefreshUpdatesVisibleCellAndSeed() async throws {
        let box = try await FeedPoolTestSupport.makeContext()
        let (cache, directory) = Self.makeCache()
        let feedURL = "https://feeds.example.test/same-url.xml"
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        defer {
            window.isHidden = true
            window.rootViewController = nil
            box.close()
            try? FileManager.default.removeItem(at: directory)
        }
        let calls = FeedPoolLocked(0)
        FeedPoolWire.reset { record in
            guard record.path == "/api/v2/discovery/charts" else {
                return .text(500, "unexpected")
            }
            let call = calls.get()
            calls.set(call + 1)
            if call == 0 {
                return .response(body: Self.chartData(
                    channels: [
                        Self.channelJSON(
                            feedUrl: feedURL,
                            title: "Same Show",
                            description: "Old description",
                            imageUrl: "https://cdn.example.test/same.jpg",
                            link: "https://old.example.test/show",
                            author: "Old Author"
                        ),
                    ],
                    nextCursor: nil
                ))
            }
            return .response(body: Self.chartData(
                channels: [
                    Self.channelJSON(
                        feedUrl: feedURL,
                        title: "Same Show",
                        description: "New description",
                        imageUrl: "https://cdn.example.test/same.jpg",
                        link: "https://new.example.test/show",
                        author: "New Author"
                    ),
                ],
                nextCursor: nil
            ))
        }
        let model = DiscoverCategoryPageModel(
            categoryID: "1301", v1CategoryID: "10021", source: .v2,
            api: Self.makeAPI(), cache: cache
        )
        model.load(country: "US")
        await waitUntil { model.hasLoaded && !model.isFetching && !model.isLoading }
        #expect(model.channels.first?.description == "Old description")

        let controller = DiscoverCategoryPageViewController(context: box.context, model: model)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.loadViewIfNeeded()
        controller.view.frame = window.bounds
        controller.view.layoutIfNeeded()
        window.layoutIfNeeded()
        let collectionView = try #require(
            controller.view.subviews.compactMap { $0 as? UICollectionView }.first
        )
        await waitUntil {
            collectionView.layoutIfNeeded()
            return self.visibleLabelTexts(in: collectionView).contains("Old description")
        }
        #expect(visibleLabelTexts(in: collectionView).contains("Same Show"))
        #expect(visibleLabelTexts(in: collectionView).contains("Old description"))

        model.load(country: "US")
        await waitUntil {
            model.hasLoaded && !model.isFetching && !model.isLoading
                && model.channels.first?.description == "New description"
        }
        await waitUntil {
            collectionView.layoutIfNeeded()
            let texts = self.visibleLabelTexts(in: collectionView)
            return texts.contains("New description") && !texts.contains("Old description")
        }
        let refreshed = visibleLabelTexts(in: collectionView)
        #expect(refreshed.contains("New description"))
        #expect(!refreshed.contains("Old description"))
        #expect(collectionView.visibleCells.contains { ($0 as? PodcastCardCell)?.onTap != nil })
        let staleContent = PodcastCardContent(
            rssFeedURL: feedURL,
            title: "Old Title",
            description: "Old description",
            imageURL: "https://old.example.test/image.jpg"
        )
        let seed = try #require(controller.seedForTappedCard(staleContent))
        #expect(seed.rssFeedUrl == feedURL)
        #expect(seed.description == "New description")
        #expect(seed.link == "https://new.example.test/show")
        #expect(seed.author == "New Author")
        #expect(seed.imageUrl == "https://cdn.example.test/same.jpg")
    }

    @Test("V2 chart cards show trimmed author when description is empty and keep the empty tap seed")
    func chartCardAuthorFallback() async throws {
        let box = try await FeedPoolTestSupport.makeContext(signedIn: false)
        let (cache, directory) = Self.makeCache()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        defer {
            window.isHidden = true
            window.rootViewController = nil
            box.close()
            try? FileManager.default.removeItem(at: directory)
        }
        let emptyDescriptionFeed = "https://feeds.example.test/npr.xml"
        let describedFeed = "https://feeds.example.test/described.xml"
        FeedPoolWire.reset { record in
            guard record.path == "/api/v2/discovery/charts" else {
                return .text(500, "unexpected")
            }
            return .response(body: Self.chartData(
                channels: [
                    Self.channelJSON(
                        feedUrl: emptyDescriptionFeed,
                        title: "NPR Show",
                        description: "",
                        author: "  NPR  "
                    ),
                    Self.channelJSON(
                        feedUrl: describedFeed,
                        title: "Described Show",
                        description: "Full description",
                        author: "Author Name"
                    ),
                ],
                nextCursor: nil
            ))
        }
        let model = DiscoverCategoryPageModel(
            categoryID: "1301", v1CategoryID: "10021", source: .v2,
            api: Self.makeAPI(), cache: cache
        )
        model.load(country: "US")
        await waitUntil { model.hasLoaded && !model.isFetching && !model.isLoading }
        let controller = DiscoverCategoryPageViewController(context: box.context, model: model)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.loadViewIfNeeded()
        controller.view.frame = window.bounds
        controller.view.layoutIfNeeded()
        window.layoutIfNeeded()
        let collectionView = try #require(
            controller.view.subviews.compactMap { $0 as? UICollectionView }.first
        )
        await waitUntil {
            collectionView.layoutIfNeeded()
            return self.visibleLabelTexts(in: collectionView).contains("NPR")
        }
        let texts = visibleLabelTexts(in: collectionView)
        #expect(texts.contains("NPR Show"))
        #expect(texts.contains("NPR"))
        #expect(!texts.contains("  NPR  "))
        #expect(texts.contains("Described Show"))
        #expect(texts.contains("Full description"))
        #expect(!texts.contains("Author Name"))

        let emptyContent = PodcastCardContent(
            rssFeedURL: emptyDescriptionFeed,
            title: "NPR Show",
            description: "NPR",
            imageURL: nil
        )
        let emptySeed = try #require(controller.seedForTappedCard(emptyContent))
        #expect(emptySeed.description == "")
        #expect(emptySeed.author == "  NPR  ")

        let describedContent = PodcastCardContent(
            rssFeedURL: describedFeed,
            title: "Described Show",
            description: "Full description",
            imageURL: nil
        )
        let describedSeed = try #require(controller.seedForTappedCard(describedContent))
        #expect(describedSeed.description == "Full description")
        #expect(describedSeed.author == "Author Name")
    }

    @Test("Whitespace-only chart description falls back to trimmed author and updates on author-only refresh")
    func chartCardWhitespaceDescriptionAuthorRefresh() async throws {
        let box = try await FeedPoolTestSupport.makeContext(signedIn: false)
        let (cache, directory) = Self.makeCache()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        defer {
            window.isHidden = true
            window.rootViewController = nil
            box.close()
            try? FileManager.default.removeItem(at: directory)
        }
        let feedURL = "https://feeds.example.test/whitespace-author.xml"
        let calls = FeedPoolLocked(0)
        FeedPoolWire.reset { record in
            guard record.path == "/api/v2/discovery/charts" else {
                return .text(500, "unexpected")
            }
            let call = calls.get()
            calls.set(call + 1)
            return .response(body: Self.chartData(
                channels: [Self.channelJSON(
                    feedUrl: feedURL,
                    title: "Whitespace Show",
                    description: "  \n",
                    author: call == 0 ? "  First Author  " : "  Second Author  "
                )],
                nextCursor: nil
            ))
        }
        let model = DiscoverCategoryPageModel(
            categoryID: "1301", v1CategoryID: "10021", source: .v2,
            api: Self.makeAPI(), cache: cache
        )
        model.load(country: "US")
        await waitUntil { model.hasLoaded && !model.isFetching && !model.isLoading }
        let controller = DiscoverCategoryPageViewController(context: box.context, model: model)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.loadViewIfNeeded()
        controller.view.frame = window.bounds
        controller.view.layoutIfNeeded()
        window.layoutIfNeeded()
        let collectionView = try #require(
            controller.view.subviews.compactMap { $0 as? UICollectionView }.first
        )
        await waitUntil {
            collectionView.layoutIfNeeded()
            let texts = self.visibleLabelTexts(in: collectionView)
            return texts.contains("Whitespace Show") && texts.contains("First Author")
        }
        let initialTexts = visibleLabelTexts(in: collectionView)
        #expect(initialTexts.contains("First Author"))
        #expect(!initialTexts.contains("  First Author  "))
        let initialSeed = try #require(controller.seedForTappedCard(PodcastCardContent(
            rssFeedURL: feedURL,
            title: "Whitespace Show",
            description: "First Author",
            imageURL: nil
        )))
        #expect(initialSeed.description == "  \n")

        model.load(country: "US")
        await waitUntil {
            model.channels.first?.author == "  Second Author  " && !model.isFetching && !model.isLoading
        }
        await waitUntil {
            collectionView.layoutIfNeeded()
            let texts = self.visibleLabelTexts(in: collectionView)
            return texts.contains("Second Author") && !texts.contains("First Author")
        }
        let refreshedTexts = visibleLabelTexts(in: collectionView)
        #expect(refreshedTexts.contains("Whitespace Show"))
        #expect(refreshedTexts.contains("Second Author"))
        #expect(!refreshedTexts.contains("First Author"))
    }

    @Test("Cross-source same-order refresh updates visible rows and keeps source caches separate")
    func crossSourceSameOrderRefreshUpdatesVisibleRows() async throws {
        let box = try await FeedPoolTestSupport.makeContext()
        let (cache, directory) = Self.makeCache()
        let feedURL = "https://feeds.example.test/cross-source.xml"
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        defer {
            window.isHidden = true
            window.rootViewController = nil
            box.close()
            try? FileManager.default.removeItem(at: directory)
        }
        let v2Calls = FeedPoolLocked(0)
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/discovery/charts" {
                let call = v2Calls.get()
                v2Calls.set(call + 1)
                if call == 0 {
                    return .response(body: Data(
                        #"{"status":"failed","retry_after_ms":60000}"#.utf8
                    ))
                }
                return .response(body: Self.chartData(
                    channels: [
                        Self.channelJSON(
                            feedUrl: feedURL,
                            title: "Same Show",
                            description: "V2 description",
                            link: "https://v2.example.test/show",
                            author: "V2 Author"
                        ),
                    ],
                    nextCursor: nil
                ))
            }
            if record.path == "/api/top-channels" {
                return .response(body: Self.v1ListData([
                    (feedURL, "Same Show", "V1 description"),
                ]))
            }
            return .text(500, "unexpected")
        }
        let model = DiscoverCategoryPageModel(
            categoryID: "1301", v1CategoryID: "10021", source: .v2,
            api: Self.makeAPI(), cache: cache
        )
        model.load(country: "US")
        await waitUntil { model.hasLoaded && !model.isFetching && !model.isLoading }
        #expect(model.source == .v1)
        #expect(model.channels.first?.link == "https://v1.example.test/show")

        let controller = DiscoverCategoryPageViewController(context: box.context, model: model)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.loadViewIfNeeded()
        controller.view.frame = window.bounds
        controller.view.layoutIfNeeded()
        window.layoutIfNeeded()
        let collectionView = try #require(
            controller.view.subviews.compactMap { $0 as? UICollectionView }.first
        )
        await waitUntil {
            collectionView.layoutIfNeeded()
            return self.visibleLabelTexts(in: collectionView).contains("V1 description")
        }
        model.load(country: "US")
        await waitUntil {
            model.hasLoaded && !model.isFetching && !model.isLoading && model.source == .v2
                && model.channels.first?.description == "V2 description"
        }
        await waitUntil {
            collectionView.layoutIfNeeded()
            let texts = self.visibleLabelTexts(in: collectionView)
            return texts.contains("V2 description") && !texts.contains("V1 description")
        }
        let refreshed = visibleLabelTexts(in: collectionView)
        #expect(refreshed.contains("V2 description"))
        #expect(!refreshed.contains("V1 description"))
        let staleContent = PodcastCardContent(
            rssFeedURL: feedURL,
            title: "Same Show",
            description: "V1 description",
            imageURL: nil
        )
        let seed = try #require(controller.seedForTappedCard(staleContent))
        #expect(seed.description == "V2 description")
        #expect(seed.link == "https://v2.example.test/show")
        #expect(seed.author == "V2 Author")
        #expect(cache.load(categoryID: "10021", country: "US", source: .v1)?
            .first?.description == "V1 description")
        #expect(cache.load(categoryID: "1301", country: "US", source: .v2)?
            .first?.description == "V2 description")
    }

    @Test("V1 fallback preserves cache on 503 JSON or malformed 200; only legal HTTP 200 empty clears it")
    func v1FallbackValidatesStatusAndEnvelope() async throws {
        let (cache, directory) = Self.makeCache()
        defer { try? FileManager.default.removeItem(at: directory) }
        let oldRow = SubscriptionRow(
            rssFeedUrl: "https://v1-old.example.test/feed.xml",
            title: "Old V1 Cached",
            description: "Old V1 Description",
            link: "https://v1-old.example.test/show"
        )
        cache.save([oldRow], categoryID: "10021", country: "US", source: .v1)
        let calls = FeedPoolLocked(0)
        FeedPoolWire.reset { record in
            guard record.path == "/api/top-channels" else {
                return .text(500, "unexpected")
            }
            let call = calls.get()
            calls.set(call + 1)
            switch call {
            case 0:
                return .response(
                    status: 503,
                    body: Data(#"{"error":"internal_error"}"#.utf8)
                )
            case 1:
                return .response(body: Data(#"{"error":"missing_data"}"#.utf8))
            case 2:
                return .response(body: Data(#"{"data":null}"#.utf8))
            default:
                return .response(body: Data(#"{"data":{"list":[]}}"#.utf8))
            }
        }
        let model = DiscoverCategoryPageModel(
            categoryID: "10021", v1CategoryID: "10021", source: .v1,
            api: Self.makeAPI(), cache: cache
        )
        model.load(country: "US")
        await waitUntil { model.hasLoaded && !model.isFetching && !model.isLoading }
        #expect(model.source == .v1)
        #expect(model.channels.map(\.title) == ["Old V1 Cached"])
        #expect(model.updateFailed)
        #expect(!model.failed)
        #expect(model.display(skeletonDue: true) == .contentWithRetry)
        #expect(cache.load(categoryID: "10021", country: "US", source: .v1)?
            .map(\.title) == ["Old V1 Cached"])

        // HTTP 200 JSON without a valid `data` envelope is malformed, not empty.
        model.load(country: "US")
        await waitUntil {
            !model.isFetching && !model.isLoading && calls.get() == 2
        }
        #expect(model.channels.map(\.title) == ["Old V1 Cached"])
        #expect(model.updateFailed)
        #expect(cache.load(categoryID: "10021", country: "US", source: .v1)?
            .map(\.title) == ["Old V1 Cached"])

        // Legal HTTP 200 `data: null` is an empty list and clears the cache.
        model.load(country: "US")
        await waitUntil {
            !model.isFetching && !model.isLoading && calls.get() == 3
        }
        #expect(model.channels.isEmpty)
        #expect(!model.updateFailed)
        #expect(!model.failed)
        #expect(cache.load(categoryID: "10021", country: "US", source: .v1)?.isEmpty == true)

        // Legal HTTP 200 `data.list: []` also clears a repopulated cache.
        cache.save([oldRow], categoryID: "10021", country: "US", source: .v1)
        model.load(country: "US")
        await waitUntil {
            !model.isFetching && !model.isLoading && calls.get() == 4
        }
        #expect(model.channels.isEmpty)
        #expect(!model.updateFailed)
        #expect(cache.load(categoryID: "10021", country: "US", source: .v1)?.isEmpty == true)
        #expect(FeedPoolWire.records().filter { $0.path == "/api/top-channels" }.count == 4)

        // The legacy public V1 decoding path keeps its original behavior.
        FeedPoolWire.reset { _ in
            .response(status: 503, body: Data(#"{"error":"internal_error"}"#.utf8))
        }
        let legacy = try await Self.makeAPI().listChannels(
            categoryID: "10021", country: "US"
        )
        #expect(legacy.isEmpty)
    }

    @Test("Equal-length multi-row replacement reloads cells and ignores vanished-URL taps")
    func equalLengthReplacementReloadsAndIgnoresVanishedURL() async throws {
        let box = try await FeedPoolTestSupport.makeContext()
        let (cache, directory) = Self.makeCache()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 420))
        defer {
            window.isHidden = true
            window.rootViewController = nil
            box.close()
            try? FileManager.default.removeItem(at: directory)
        }
        let oldChannels = (0..<12).map { index in
            Self.channelJSON(
                feedUrl: "https://old.example.test/\(index).xml",
                title: "Old Show \(index)",
                description: "Old description \(index)"
            )
        }
        let newChannels = (0..<12).map { index in
            Self.channelJSON(
                feedUrl: "https://new.example.test/\(index).xml",
                title: "New Show \(index)",
                description: "New description \(index)"
            )
        }
        let oldData = Self.chartData(channels: oldChannels, nextCursor: nil)
        let newData = Self.chartData(channels: newChannels, nextCursor: nil)
        let calls = FeedPoolLocked(0)
        FeedPoolWire.reset { record in
            guard record.path == "/api/v2/discovery/charts" else {
                return .text(500, "unexpected")
            }
            let call = calls.get()
            calls.set(call + 1)
            return .response(body: call == 0 ? oldData : newData)
        }
        let model = DiscoverCategoryPageModel(
            categoryID: "1301", v1CategoryID: "10021", source: .v2,
            api: Self.makeAPI(), cache: cache
        )
        model.load(country: "US")
        await waitUntil { model.hasLoaded && !model.isFetching && !model.isLoading }
        #expect(model.channels.count == 12)

        let controller = DiscoverCategoryPageViewController(context: box.context, model: model)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.loadViewIfNeeded()
        controller.view.frame = window.bounds
        controller.view.layoutIfNeeded()
        window.layoutIfNeeded()
        let collectionView = try #require(
            controller.view.subviews.compactMap { $0 as? UICollectionView }.first
        )
        await waitUntil {
            collectionView.layoutIfNeeded()
            return self.visibleLabelTexts(in: collectionView).contains("Old description 0")
        }
        let initialCell = try #require(
            collectionView.cellForItem(at: IndexPath(item: 0, section: 0)) as? PodcastCardCell
        )
        let initialOnTap = try #require(initialCell.onTap)
        let vanishedContent = PodcastCardContent(
            rssFeedURL: "https://old.example.test/0.xml",
            title: "Old Show 0",
            description: "Old description 0",
            imageURL: nil
        )

        model.load(country: "US")
        await waitUntil {
            model.hasLoaded && !model.isFetching && !model.isLoading
                && model.channels.count == 12
                && model.channels.first?.rssFeedUrl == "https://new.example.test/0.xml"
        }
        await waitUntil {
            collectionView.layoutIfNeeded()
            let texts = self.visibleLabelTexts(in: collectionView)
            return texts.contains("New description 0") && !texts.contains("Old description 0")
        }
        let topTexts = visibleLabelTexts(in: collectionView)
        #expect(topTexts.contains("New Show 0"))
        #expect(topTexts.contains("New description 0"))
        #expect(!topTexts.contains("Old Show 0"))
        #expect(!topTexts.contains("Old description 0"))
        #expect(controller.seedForTappedCard(vanishedContent) == nil)
        initialOnTap(vanishedContent)
        try? await Task.sleep(for: .milliseconds(80))
        #expect(controller.presentedViewController == nil)

        collectionView.scrollToItem(
            at: IndexPath(item: 11, section: 0), at: .bottom, animated: false
        )
        collectionView.layoutIfNeeded()
        await waitUntil {
            collectionView.layoutIfNeeded()
            return self.visibleLabelTexts(in: collectionView).contains("New description 11")
        }
        let bottomTexts = visibleLabelTexts(in: collectionView)
        #expect(bottomTexts.contains("New Show 11"))
        #expect(bottomTexts.contains("New description 11"))
        #expect(!bottomTexts.contains("Old description 11"))
        #expect(calls.get() == 2)
    }

    private func visibleLabelTexts(in collectionView: UICollectionView) -> [String] {
        collectionView.visibleCells.flatMap { cell -> [String] in
            var texts: [String] = []
            func walk(_ view: UIView) {
                if let label = view as? UILabel, let text = label.text {
                    texts.append(text)
                }
                for subview in view.subviews { walk(subview) }
            }
            walk(cell.contentView)
            return texts
        }
    }
}
