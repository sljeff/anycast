import Foundation
import Testing
@testable import AnycastKit

/// §5.5 download & cache semantics (docs/migration/05 §5.5, 01 §4.1):
/// fork-LRU by object count (default 10) — not bytes — with the 1-day
/// touch grace, the 30-day stale period (or the origin's max-age), the
/// 10 s cleanup spacing, the 100-row round cap, cascade deletion, and the
/// UUIDv1 + mime-extension naming that a rolled-back Flutter build must
/// still recognize.
@Suite(.serialized)
struct CacheStoreTests {

    // MARK: - Header-capable URLProtocol

    final class ServingProtocol: URLProtocol {
        struct Stub {
            var status = 200
            var headers: [String: String] = [:]
            var body: Data
        }

        static let lock = NSLock()
        nonisolated(unsafe) static var routes: [String: Stub] = [:]
        nonisolated(unsafe) static var recorded: [URLRequest] = []

        static func reset(_ routes: [String: Stub]) {
            lock.lock()
            self.routes = routes
            recorded = []
            lock.unlock()
        }

        static func requests() -> [URLRequest] {
            lock.lock(); defer { lock.unlock() }
            return recorded
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            Self.lock.lock()
            Self.recorded.append(request)
            let stub = Self.routes[request.url?.absoluteString ?? ""] ?? Stub(body: Data("x".utf8))
            Self.lock.unlock()

            let response = HTTPURLResponse(
                url: request.url!, statusCode: stub.status,
                httpVersion: "HTTP/1.1", headerFields: stub.headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: stub.body)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    // MARK: - Helpers

    final class FakeClock: @unchecked Sendable {
        var value: Int64 = 1_700_000_000_000
        func advance(_ ms: Int64) { value += ms }
        var now: Int64 { value }
    }

    private func makeStore(
        capacity: Int = 10,
        clock: FakeClock = FakeClock(),
        directory: URL? = nil
    ) async -> (EpisodeCacheStore, URL, CacheMetaDatabase, FakeClock) {
        let directory = directory ?? FileManager.default.temporaryDirectory
            .appendingPathComponent("cache-tests-\(UUID().uuidString)", isDirectory: true)
        let metaURL = directory.appendingPathComponent("anycast_episode.db")
        let meta = try! await CacheMetaDatabase.openWritable(at: metaURL)
        let store = EpisodeCacheStore(
            meta: meta,
            directory: directory.appendingPathComponent("anycast_episode", isDirectory: true),
            maxObjects: { capacity },
            nowMilliseconds: { clock.now },
            protocolClasses: [ServingProtocol.self]
        )
        return (store, directory, meta, clock)
    }

    private let mp3Bytes = Data(repeating: 0xFF, count: 2_048)

    private func stubAudio(contentType: String, cacheControl: String? = nil,
                           etag: String? = nil) -> ServingProtocol.Stub {
        var headers = ["Content-Type": contentType]
        if let cacheControl { headers["Cache-Control"] = cacheControl }
        if let etag { headers["ETag"] = etag }
        headers["Date"] = "Wed, 23 Sep 2026 00:00:00 GMT"
        return ServingProtocol.Stub(headers: headers, body: mp3Bytes)
    }

    @Test("A new download has a distinct immutable file identity, while 304 preserves it")
    func redownloadIdentity() async throws {
        let (store, directory, meta, _) = await makeStore()
        defer { SandboxCleanup.remove(directory, closing: [meta.queue]) }
        let url = "https://cdn.example.com/identity.mp3"
        ServingProtocol.reset([url: stubAudio(contentType: "audio/mpeg", etag: "old")])
        let original = try await store.startDownload(url: url).value
        let identity = try #require(await store.cachedAudioFile(for: url))
        ServingProtocol.reset([url: stubAudio(contentType: "audio/mpeg", etag: "new")])
        let replacement = try await store.startDownload(url: url).value
        #expect(original != replacement)
        #expect(await store.cachedAudioFile(for: url) != identity)
        #expect(identity.isCurrent == false)
        #expect(FileManager.default.fileExists(atPath: original.path) == false)
        let replacementIdentity = await store.cachedAudioFile(for: url)
        var unchanged = stubAudio(contentType: "audio/mpeg")
        unchanged.status = 304
        ServingProtocol.reset([url: unchanged])
        #expect(try await store.startDownload(url: url).value == replacement)
        #expect(await store.cachedAudioFile(for: url) == replacementIdentity)
        await store.selectPlayback(url: url)
        #expect(try await store.startDownload(url: url).value == replacement)
        await store.remove(url: url)
        #expect(await store.cachedAudioFile(for: url) == nil)
    }

    @Test("Partial, empty and mismatched replacements preserve the existing complete download")
    func incompleteDownloadsPreserveCache() async throws {
        let (store, directory, meta, _) = await makeStore()
        defer { SandboxCleanup.remove(directory, closing: [meta.queue]) }
        let url = "https://cdn.example.com/complete.mp3"
        ServingProtocol.reset([url: stubAudio(contentType: "audio/mpeg", etag: "complete")])
        let original = try await store.startDownload(url: url).value
        let originalIdentity = try #require(await store.cachedAudioFile(for: url))
        let originalRow = await meta.entry(forURL: url)
        var partial = stubAudio(contentType: "audio/mpeg")
        partial.status = 206
        partial.headers["Content-Range"] = "bytes 0-2047/10000"
        var rangeOnSuccess = stubAudio(contentType: "audio/mpeg")
        rangeOnSuccess.headers["Content-Range"] = "bytes 0-2047/10000"
        var rangeOnRevalidation = rangeOnSuccess
        rangeOnRevalidation.status = 304
        var tooLong = stubAudio(contentType: "audio/mpeg")
        tooLong.headers["Content-Length"] = "10000"
        var tooShort = stubAudio(contentType: "audio/mpeg")
        tooShort.headers["Content-Length"] = "2"
        var empty = stubAudio(contentType: "audio/mpeg")
        empty.body = Data()
        var noContent = empty
        noContent.status = 204
        for invalid in [partial, rangeOnSuccess, rangeOnRevalidation, tooLong, tooShort, empty, noContent] {
            ServingProtocol.reset([url: invalid])
            await #expect(throws: (any Error).self) { try await store.startDownload(url: url).value }
            #expect(await store.cachedAudioFile(for: url) == originalIdentity)
            #expect(try Data(contentsOf: original) == mp3Bytes)
            #expect(await meta.entry(forURL: url)?.relativePath == originalRow?.relativePath)
        }
    }

    @Test("304 cannot revive truncated or empty files, while legacy unknown-length files remain readable")
    func cachedLengthValidation() async throws {
        let (store, directory, meta, _) = await makeStore()
        defer { SandboxCleanup.remove(directory, closing: [meta.queue]) }
        let url = "https://cdn.example.com/revalidate.mp3"
        ServingProtocol.reset([url: stubAudio(contentType: "audio/mpeg", etag: "complete")])
        let original = try await store.startDownload(url: url).value
        let validRow = try #require(await meta.entry(forURL: url))
        for replacement in [Data(), Data(repeating: 7, count: 1000)] {
            try replacement.write(to: original)
            #expect(await store.cachedFile(for: url) == nil)
            #expect(await store.cachedAudioFile(for: url) == nil)
            #expect(await store.cachedURLs().contains(url) == false)
            var notModified = stubAudio(contentType: "audio/mpeg")
            notModified.status = 304
            ServingProtocol.reset([url: notModified])
            await #expect(throws: (any Error).self) { try await store.startDownload(url: url).value }
            #expect(ServingProtocol.requests().last?.value(forHTTPHeaderField: "If-None-Match") == nil)
            #expect(await meta.entry(forURL: url)?.length == validRow.length)
        }
        try mp3Bytes.write(to: original)
        var unknownRow = validRow
        unknownRow.length = nil
        await meta.upsert(row: unknownRow)
        #expect(await store.cachedAudioFile(for: url)?.url == original)
    }

    @Test("Complete response validation rejects partial/mismatched lengths but tolerates gzip-encoded CDNs")
    func responseLengthValidation() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("body")
        try mp3Bytes.write(to: file)
        let url = URL(string: "https://example.test/audio.mp3")!
        let partial = try #require(HTTPURLResponse(url: url, statusCode: 206, httpVersion: "HTTP/1.1", headerFields: nil))
        #expect(throws: EpisodeCacheStore.DownloadError.httpStatus(206)) {
            try EpisodeCacheStore.validateDownload(response: partial, file: file)
        }
        let ranged = try #require(HTTPURLResponse(url: url, statusCode: 304, httpVersion: "HTTP/1.1",
                                                  headerFields: ["Content-Range": "bytes 0-2047/10000"]))
        #expect(throws: EpisodeCacheStore.DownloadError.storageFailure) {
            try EpisodeCacheStore.validateDownload(response: ranged, file: file)
        }
        for value in ["0", "-1", "2048, 2048", "invalid", "999999999999999999999999"] {
            let response = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                                       headerFields: ["Content-Length": value]))
            #expect(throws: (any Error).self) { try EpisodeCacheStore.validateDownload(response: response, file: file) }
        }
        let encoded = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                                   headerFields: ["Content-Encoding": "gzip", "Content-Length": "512"]))
        #expect(try EpisodeCacheStore.validateDownload(response: encoded, file: file) == 2048)
        let complete = try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                                   headerFields: ["Content-Length": "2048"]))
        #expect(try EpisodeCacheStore.validateDownload(response: complete, file: file) == 2048)
    }

    // MARK: - Naming / row semantics

    @Test("download stores a UUIDv1-named file with the mime extension and indexes it (key = url)")
    func downloadStoresRow() async throws {
        let (store, directory, meta, clock) = await makeStore()
        defer { SandboxCleanup.remove(directory, closing: [meta.queue]) }
        let url = "https://cdn.example.com/episode.m4a"
        ServingProtocol.reset([url: stubAudio(contentType: "audio/mpeg", cacheControl: "max-age=604800")])

        let progresses = L2ContractTests.Locked<[Double?]>([])
        let task = await store.startDownload(url: url) { progress in
            progresses.with { $0.append(progress) }
        }
        let file = try await task.value

        // UUIDv1 shape: version nibble 1, RFC variant — plus the observed
        // audio/mpeg → .mp3 mapping.
        let name = file.lastPathComponent
        #expect(name.hasSuffix(".mp3"))
        let hex = name.dropLast(4).replacingOccurrences(of: "-", with: "")
        #expect(hex.count == 32)
        #expect(String(hex.dropFirst(12).prefix(1)) == "1", "UUID version 1")
        #expect(["8", "9", "a", "b"].contains(String(hex.dropFirst(16).prefix(1))), "RFC 4122 variant")
        #expect(FileManager.default.fileExists(atPath: file.path))

        let row = await meta.entry(forURL: url)
        #expect(row?.relativePath == name)
        #expect(row?.key == url, "the key column holds the resource URL (real-device semantics)")
        #expect(row?.length == Int64(mp3Bytes.count))
        #expect(row?.touched == clock.now)

        // validTill follows the origin's max-age: the stub's Date header
        // (Wed, 23 Sep 2026 00:00:00 GMT = epoch 1_790_121_600) + 604800 s,
        // in MILLISECONDS.
        let dateMs: Int64 = 1_790_121_600 * 1000
        #expect(row?.validTill == dateMs + 604_800 * 1000)

        #expect(progresses.with { $0.last } == 1, "progress completes at 1")
    }

    @Test("validTill falls back to the 30-day stale period without cache headers")
    func validTillDefault() async throws {
        let (store, directory, meta, clock) = await makeStore()
        defer { SandboxCleanup.remove(directory, closing: [meta.queue]) }
        let url = "https://cdn.example.com/noheaders.mp3"
        ServingProtocol.reset([url: stubAudio(contentType: "audio/mpeg")])

        let task = await store.startDownload(url: url)
        _ = try await task.value

        let row = await meta.entry(forURL: url)
        #expect(row?.validTill == clock.now + 30 * 86_400_000)
    }

    @Test("short DAI max-age headers never shorten cache lifetime below the 30-day stale period")
    func shortMaxAgeFlooredToStalePeriod() async throws {
        let clock = FakeClock()
        clock.value = 1_790_121_600 * 1000 // matches stub Date header (Wed, 23 Sep 2026 00:00:00 GMT)
        let (store, directory, meta, _) = await makeStore(clock: clock)
        defer { SandboxCleanup.remove(directory, closing: [meta.queue]) }
        let url = "https://cdn.example.com/dai-episode.mp3"
        ServingProtocol.reset([url: stubAudio(contentType: "audio/mpeg", cacheControl: "max-age=3600")])

        let file = try await store.startDownload(url: url).value
        let row = await meta.entry(forURL: url)
        #expect(row?.validTill == clock.now + 30 * 86_400_000)

        // Two hours later (past max-age=3600) cleanup must keep the cached file intact.
        clock.advance(2 * 3_600_000)
        await store.cleanupOnce()
        #expect(await store.cachedFile(for: url) == file)
        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test("cache hit refreshes touched and returns the file; missing file is a plain miss")
    func cacheHitTouches() async throws {
        let (store, directory, meta, clock) = await makeStore()
        defer { SandboxCleanup.remove(directory, closing: [meta.queue]) }
        let url = "https://cdn.example.com/ep.mp3"
        ServingProtocol.reset([url: stubAudio(contentType: "audio/mpeg")])
        _ = try await(await store.startDownload(url: url)).value

        clock.advance(60_000)
        let hit = await store.cachedFile(for: url)
        #expect(hit != nil)
        let row = await meta.entry(forURL: url)
        #expect(row?.touched == clock.now, "the LRU heartbeat updates on access")

        // Row present but file deleted (system cleaned the directory) →
        // tolerated miss, never an error (05 §2.1).
        try FileManager.default.removeItem(at: hit!)
        #expect(await store.cachedFile(for: url) == nil)
        #expect(await store.cachedFile(for: "https://cdn.example.com/never.mp3") == nil)
    }

    @Test("304 revalidation keeps the file and extends its life")
    func revalidation304() async throws {
        let (store, directory, meta, clock) = await makeStore()
        defer { SandboxCleanup.remove(directory, closing: [meta.queue]) }
        let url = "https://cdn.example.com/ep.mp3"
        ServingProtocol.reset([url: stubAudio(contentType: "audio/mpeg", etag: "\"v1\"")])
        let first = try await(await store.startDownload(url: url)).value
        let originalName = first.lastPathComponent

        clock.advance(86_400_000)
        var stub = stubAudio(contentType: "audio/mpeg", etag: "\"v1\"")
        stub.status = 304
        stub.body = Data()
        ServingProtocol.reset([url: stub])
        let second = try await(await store.startDownload(url: url)).value

        #expect(second.lastPathComponent == originalName, "304 reuses the indexed file")
        #expect(second == first)
        let row = await meta.entry(forURL: url)
        #expect(row?.touched == clock.now)

        // The If-None-Match carried the stored ETag.
        let request = ServingProtocol.requests().last
        #expect(request?.value(forHTTPHeaderField: "If-None-Match") == "\"v1\"")
    }

    // MARK: - LRU (fork cache_store semantics)

    @Test("over capacity: oldest-touched beyond the limit die, but only after a full untouched day")
    func lruOverCapacity() async throws {
        let clock = FakeClock()
        let (store, directory, meta, _) = await makeStore(capacity: 3, clock: clock)
        defer { SandboxCleanup.remove(directory, closing: [meta.queue]) }

        // Five downloads, one "day" apart: capacities 3 → rows 1,2 are
        // beyond the limit and untouched >1 day.
        var urls: [String] = []
        for index in 0..<5 {
            let url = "https://cdn.example.com/lru\(index).mp3"
            urls.append(url)
            ServingProtocol.reset([url: stubAudio(contentType: "audio/mpeg")])
            _ = try await(await store.startDownload(url: url)).value
            clock.advance(86_400_000) // a day passes between downloads
        }

        await store.cleanupOnce()

        // Newest 3 survive; the two oldest were untouched for days → gone.
        for (index, url) in urls.enumerated() {
            let row = await meta.entry(forURL: url)
            if index < 2 {
                #expect(row == nil, "oldest beyond capacity evicted (lru\(index))")
            } else {
                #expect(row != nil, "recent within capacity kept (lru\(index))")
            }
        }
    }

    @Test("over capacity but recently touched: kept until the grace day passes")
    func lruGrace() async throws {
        let clock = FakeClock()
        let (store, directory, meta, _) = await makeStore(capacity: 2, clock: clock)
        defer { SandboxCleanup.remove(directory, closing: [meta.queue]) }

        // Three downloads minutes apart: g0 is beyond capacity but only
        // minutes untouched → survives this round (the 1-day grace).
        for index in 0..<3 {
            let url = "https://cdn.example.com/g\(index).mp3"
            ServingProtocol.reset([url: stubAudio(contentType: "audio/mpeg")])
            _ = try await(await store.startDownload(url: url)).value
            clock.advance(60_000)
        }

        await store.cleanupOnce()
        #expect(await meta.entry(forURL: "https://cdn.example.com/g0.mp3") != nil,
                "not yet untouched for a day — the fork keeps it")

        clock.advance(86_400_000)
        await store.cleanupOnce()
        #expect(await meta.entry(forURL: "https://cdn.example.com/g0.mp3") == nil,
                "after the grace day it goes")
    }

    @Test("stale rows (past validTill) are removed regardless of capacity")
    func staleCleanup() async throws {
        let clock = FakeClock()
        let (store, directory, meta, _) = await makeStore(capacity: 10, clock: clock)
        defer { SandboxCleanup.remove(directory, closing: [meta.queue]) }
        let url = "https://cdn.example.com/stale.mp3"
        ServingProtocol.reset([url: stubAudio(contentType: "audio/mpeg")])
        _ = try await(await store.startDownload(url: url)).value

        // 31 days later the row is past its 30-day validity.
        clock.advance(31 * 86_400_000)
        await store.cleanupOnce()
        #expect(await meta.entry(forURL: url) == nil)
    }

    @Test("remove deletes file + row (the K3 cascade's cache half)")
    func removeCascade() async throws {
        let (store, directory, meta, _) = await makeStore()
        defer { SandboxCleanup.remove(directory, closing: [meta.queue]) }
        let url = "https://cdn.example.com/gone.mp3"
        ServingProtocol.reset([url: stubAudio(contentType: "audio/mpeg")])
        let file = try await(await store.startDownload(url: url)).value

        await store.remove(url: url)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(await meta.entry(forURL: url) == nil)
        #expect(await store.cachedFile(for: url) == nil)
    }

    // MARK: - Settings: space used and clearing

    @Test("cachedBytes sums the files on disk; clearCached keeps the named URL and removes the rest")
    func usageAndClear() async throws {
        let (store, directory, meta, _) = await makeStore()
        defer { SandboxCleanup.remove(directory, closing: [meta.queue]) }
        let playing = "https://cdn.example.com/playing.mp3"
        let other = "https://cdn.example.com/other.mp3"
        ServingProtocol.reset([
            playing: stubAudio(contentType: "audio/mpeg"),
            other: stubAudio(contentType: "audio/mpeg"),
        ])
        #expect(await store.cachedBytes() == 0)
        let playingFile = try await(await store.startDownload(url: playing)).value
        let otherFile = try await(await store.startDownload(url: other)).value
        #expect(await store.cachedBytes() == Int64(mp3Bytes.count) * 2)

        let removed = await store.clearCached(keeping: [playing])

        #expect(removed == 1)
        #expect(FileManager.default.fileExists(atPath: playingFile.path), "the episode playing now stays")
        #expect(!FileManager.default.fileExists(atPath: otherFile.path))
        #expect(await meta.entry(forURL: other) == nil)
        #expect(await meta.entry(forURL: playing) != nil)
        #expect(await store.cachedBytes() == Int64(mp3Bytes.count))

        #expect(await store.clearCached(keeping: []) == 1)
        #expect(await store.cachedBytes() == 0)
    }

    // MARK: - Real-device fixture (db_device)

    @Test("real device meta DB maps URLs to Library/Caches files (write-back caliber)")
    func realDeviceMapping() async throws {
        let fixture = try RepoAssets.sandboxedCopy(ofFixtureDirectory: "db/db_device")
        let metaURL = fixture.appendingPathComponent("Library/Application Support/anycast_episode.db")
        let meta = await CacheMetaDatabase.open(at: metaURL)
        defer { SandboxCleanup.remove(fixture, closing: [meta.queue]) }
        #expect(meta.isAvailable)

        let rows = await meta.allRows()
        #expect(!rows.isEmpty)
        for row in rows {
            #expect(row.key == row.url, "every real row carries the URL as its key")
        }
        guard let row = rows.first, let url = row.url, let name = row.relativePath else {
            Issue.record("fixture lost its cache rows")
            return
        }
        let file = fixture.appendingPathComponent("Library/Caches/anycast_episode/\(name)")
        #expect(FileManager.default.fileExists(atPath: file.path),
                "the real cache files live under Library/Caches/anycast_episode (01 §4.1 correction)")
        #expect(await meta.entry(forURL: url)?.relativePath == name)
    }

    @Test("extension table: audio/mp4 → .mp4 even for .m4a URLs (observed on device)")
    func mimeTable() {
        #expect(EpisodeCacheStore.fileExtension(forContentType: "audio/mpeg") == ".mp3")
        #expect(EpisodeCacheStore.fileExtension(forContentType: "audio/mp4; charset=binary") == ".mp4")
        #expect(EpisodeCacheStore.fileExtension(forContentType: "application/octet-stream") == ".bin")
        #expect(EpisodeCacheStore.fileExtension(forContentType: "audio/x-weird") == ".x-weird")
        #expect(EpisodeCacheStore.fileExtension(forContentType: nil) == ".bin")
    }
}

extension CacheStoreTests {
    @Test func enclosureAliasesAndDisguisedHTML() async throws {
        let (store, directory, meta, _) = await makeStore()
        defer { SandboxCleanup.remove(directory, closing: [meta.queue]) }
        let url = "https://cdn.example.org/podcast.m4a"
        for mime in ["video/mp4", "application/mp4", "binary/octet-stream"] {
            let body = Data([0, 0, 0, 20]) + Data("ftypiso2abcdefgh".utf8)
            ServingProtocol.reset([url: .init(headers: ["Content-Type": mime, "Content-Length": String(body.count)], body: body)])
            let file = try await store.startDownload(url: url).value
            #expect(["mp4", "m4a"].contains(file.pathExtension))
            #expect(try Data(contentsOf: file) == body)
            await store.remove(url: url)
        }
        let html = Data([0xef, 0xbb, 0xbf]) + Data(repeating: 32, count: 4096) + Data("\t\r\n<!doctype html>".utf8)
        ServingProtocol.reset([url: .init(headers: ["Content-Type": "audio/mpeg", "Content-Length": String(html.count)], body: html)])
        await #expect(throws: (any Error).self) { try await store.startDownload(url: url).value }
        #expect(await store.cachedFile(for: url) == nil)
    }
}
