import Foundation
import Testing
@testable import AnycastKit

@Suite(.serialized)
struct CacheDownloadLifecycleTests {
    actor DeliveryGate {
        var count = 0
        var waiters: [(Int, CheckedContinuation<Void, Never>)] = []
        func arrive() {
            count += 1
            let ready = waiters.filter { $0.0 <= count }
            waiters.removeAll { $0.0 <= count }
            for waiter in ready { waiter.1.resume() }
        }
        func wait(count: Int) async {
            guard self.count < count else { return }
            await withCheckedContinuation { waiters.append((count, $0)) }
        }
    }

    final class DownloadProtocol: URLProtocol, @unchecked Sendable {
        static let gate = DeliveryGate()
        static let deliveries = L2ContractTests.Locked<[@Sendable () -> Void]>([])
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Self.deliveries.with { deliveries in
                deliveries.append { [self] in
                    let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
                                                   headerFields: ["Content-Type": "audio/mpeg"])!
                    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    client?.urlProtocol(self, didLoad: Data(repeating: 6, count: 1000))
                    client?.urlProtocolDidFinishLoading(self)
                }
            }
            Task { await Self.gate.arrive() }
        }
        override func stopLoading() {}
    }

    func waitForDelivery(count: Int) async {
        await DownloadProtocol.gate.wait(count: count)
    }

    @Test("Late cancelled completion cannot publish over a new download or release its deduplication slot")
    func cancelledDownloadGeneration() async throws {
        DownloadProtocol.deliveries.with { $0.removeAll() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let meta = try await CacheMetaDatabase.openWritable(at: directory.appendingPathComponent("cache.db"))
        defer { SandboxCleanup.remove(directory, closing: [meta.queue]) }
        let cache = EpisodeCacheStore(meta: meta, directory: directory.appendingPathComponent("audio"),
                                     maxObjects: { 10 }, protocolClasses: [DownloadProtocol.self])
        let url = "https://example.test/download.mp3"
        let first = await cache.startDownload(url: url)
        await waitForDelivery(count: 1)
        await cache.remove(url: url)
        let second = await cache.startDownload(url: url)
        await waitForDelivery(count: 2)
        let deliveries = DownloadProtocol.deliveries.with { $0 }
        deliveries[0]()
        await #expect(throws: (any Error).self) { try await first.value }
        #expect(await cache.cachedAudioFile(for: url) == nil)
        let joined = await cache.startDownload(url: url)
        #expect(DownloadProtocol.deliveries.with { $0.count } == 2)
        deliveries[1]()
        let completed = try await second.value
        #expect(try await joined.value == completed)
        #expect(await cache.cachedAudioFile(for: url)?.url == completed)
        #expect(await meta.allRows().count == 1)
        await cache.selectPlayback(url: url)
        #expect(await cache.clearCached(keeping: []) == 0)
        #expect(await cache.cachedAudioFile(for: url)?.url == completed)
        await cache.selectPlayback(url: nil)
        await cache.remove(url: url)
        #expect(await cache.cachedAudioFile(for: url) == nil)

        let next = "https://example.test/next.mp3"
        await cache.selectPlayback(url: url)
        let automatic = await cache.automaticDownload(url: url) { _ in }
        await waitForDelivery(count: 3)
        await cache.selectPlayback(url: next)
        let replacement = await cache.automaticDownload(url: next) { _ in }
        await waitForDelivery(count: 4)
        #expect(automatic.isCancelled)
        await #expect(throws: (any Error).self) { try await automatic.value }
        let manual = await cache.startDownload(url: next)
        await cache.selectPlayback(url: url)
        #expect(!replacement.isCancelled)
        let stale = await cache.automaticDownload(url: next) { _ in }
        await #expect(throws: (any Error).self) { try await stale.value }
        let pending = DownloadProtocol.deliveries.with { $0 }
        #expect(pending.count == 4)
        pending[3]()
        let file = try await manual.value
        #expect(try await replacement.value == file)
        #expect(await cache.cachedAudioFile(for: next)?.url == file)
        let manualFirst = await cache.startDownload(url: url)
        await waitForDelivery(count: 5)
        let joinedAutomatic = await cache.automaticDownload(url: url) { _ in }
        let last = DownloadProtocol.deliveries.with { $0 }
        #expect(last.count == 5)
        last[4]()
        let manualFile = try await manualFirst.value
        #expect(try await joinedAutomatic.value == manualFile)
    }
}

extension CacheDownloadLifecycleTests {
    @Test func relocatedContainerPreservesIdentity() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appending(path: "first"), next = root.appending(path: "next")
        try FileManager.default.createDirectory(at: first, withIntermediateDirectories: true)
        let url = first.appending(path: "episode.mp3")
        try Data([1, 2]).write(to: url)
        let original = try #require(CachedAudioFile(url: url))
        try FileManager.default.moveItem(at: first, to: next)
        let relocated = try #require(CachedAudioFile(url: next.appending(path: "episode.mp3")))
        #expect(original.identity == relocated.identity)
        #expect(!original.isCurrent && relocated.isCurrent)
        try Data([3, 4]).write(to: relocated.url, options: .atomic)
        #expect(!relocated.isCurrent)
    }
}
