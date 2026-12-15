import AVFoundation
import Foundation
import MediaPlayer
import Observation
import Testing
@testable import AnycastKit

/// §5.1 playback state machine (docs/migration/05 §5.1): the queue
/// semantics run against a scriptable engine, the REAL GRDB repositories
/// on a temp database (SQL truth), and a recording cache — every row
/// pinned by the Dart baseline (K3/K4/K6/K11/K24/K30/K31, 08 §12.2).
@MainActor
@Suite(.serialized)
struct PlaybackStateMachineTests {

    // MARK: - Fakes

    @MainActor
    final class FakePlaybackEngine: PlaybackEngine {
        var events: (@MainActor (PlaybackEngineEvent) -> Void)?

        private(set) var loads: [(url: URL, initialPositionMilliseconds: Int64)] = []
        private(set) var playCount = 0
        private(set) var pauseCount = 0
        private(set) var seeks: [Int64] = []
        private(set) var speeds: [Float] = []
        private(set) var unloadCount = 0

        var hasItem = false
        var positionMilliseconds: Int64 = 0
        var durationMilliseconds: Int64?
        var bufferedMilliseconds: Int64 = 0
        var rate: Float = 1.0

        /// Real AVPlayer resets currentTime to zero on replaceCurrentItem
        /// and lands the initial seek only some time later. The default
        /// applies the position synchronously; load-window races flip this.
        var appliesInitialPositionSynchronously = true

        /// Real AVPlayer parks timeControlStatus at .paused via ASYNC KVO
        /// after replaceCurrentItem(nil) — i.e. the playingChanged(false)
        /// usually arrives AFTER the service's clear ran. The fake fires it
        /// synchronously by default; tests that assert the clear's OWN
        /// transport resets turn this off so the fake's event cannot mask
        /// them (and lateEvents covers the post-clear arrival).
        var emitsOnUnload = true

        func load(url: URL, initialPositionMilliseconds: Int64) {
            loads.append((url, initialPositionMilliseconds))
            hasItem = true
            positionMilliseconds =
                appliesInitialPositionSynchronously ? initialPositionMilliseconds : 0
        }

        private(set) var streams: [ProgressiveAudioHandle] = []
        func load(progressive: ProgressiveAudioHandle, initialPositionMilliseconds: Int64) {
            streams.append(progressive)
            hasItem = true
            positionMilliseconds = initialPositionMilliseconds
        }

        func playImmediately() { playCount += 1 }
        func pause() { pauseCount += 1 }
        func unload() {
            unloadCount += 1
            hasItem = false
            positionMilliseconds = 0
            if emitsOnUnload {
                events?(.playingChanged(false))
            }
        }
        func seek(toMilliseconds: Int64) {
            seeks.append(toMilliseconds)
            positionMilliseconds = toMilliseconds
        }
        func setDesiredSpeed(_ speed: Float) { speeds.append(speed) }

        func emit(_ event: PlaybackEngineEvent) { events?(event) }
    }

    actor FakeCache: EpisodeCaching {
        var files: [String: URL] = [:]
        /// URLs whose download task throws — the failure leg of the
        /// play-to-cache path.
        var failingURLs: Set<String> = []
        private(set) var downloads: [String] = []
        private(set) var removed: [String] = []

        func cachedFile(for url: String) -> URL? { files[url] }

        func startDownload(url: String, onProgress: @escaping @Sendable (Double?) -> Void) -> Task<URL, Error> {
            downloads.append(url)
            if failingURLs.contains(url) {
                return Task { throw DownloadPlaceholderError() }
            }
            return Task { URL(fileURLWithPath: "/tmp/\(url.suffix(8)).mp3") }
        }

        func remove(url: String) async {
            removed.append(url)
            files[url] = nil
        }

        func setFile(url: String, file: URL) {
            files[url] = file
        }

        func failDownloads(of urls: Set<String>) {
            failingURLs.formUnion(urls)
        }
    }

    struct DownloadPlaceholderError: Error {}

    /// Cache whose lookups PARK until the test resolves them — reproduces
    /// the load-window race where an older play's cache lookup lands after
    /// a newer play has already loaded.
    actor GatedCache: EpisodeCaching {
        private var resolved: [String: URL?] = [:]
        private var pending: [String: CheckedContinuation<URL?, Never>] = [:]

        func cachedFile(for url: String) async -> URL? {
            if let result = resolved[url] { return result }
            return await withCheckedContinuation { pending[url] = $0 }
        }

        func resolve(url: String, result: URL?) {
            resolved[url] = result
            pending[url]?.resume(returning: result)
            pending.removeValue(forKey: url)
        }

        var parkedURLs: [String] { Array(pending.keys) }

        func startDownload(url: String, onProgress: @escaping @Sendable (Double?) -> Void) -> Task<URL, Error> {
            Task { URL(fileURLWithPath: "/tmp/\(url.suffix(8)).mp3") }
        }

        func remove(url: String) async {}
    }

    final class NoArtwork: NowPlayingController.ArtworkProviding {
        func artwork(for urlString: String?) async -> UIImage? { nil }
    }

    final class FakeClock: @unchecked Sendable {
        var value: Int64 = 1_000_000
        func advance(_ ms: Int64) { value += ms }
        var now: Int64 { value }
    }

    final class SessionSpy: AudioSessionController.Backend, @unchecked Sendable {
        enum Call: Equatable { case setCategory, activate, deactivate }
        private let lock = NSLock()
        private var _calls: [Call] = []
        var calls: [Call] { lock.lock(); defer { lock.unlock() }; return _calls }
        func setCategoryPlayback() throws { lock.lock(); _calls.append(.setCategory); lock.unlock() }
        func activate() async throws { lock.withLock { _calls.append(.activate) } }
        func deactivate(notifyOthers: Bool) async throws { lock.withLock { _calls.append(.deactivate) } }
        func setInterruptionHandler(_ handler: @escaping @Sendable (AudioSessionController.Interruption) -> Void) {}
        func setRouteChangeHandler(_ handler: @escaping @Sendable (AudioSessionController.RouteChange) -> Void) {}
    }

    // MARK: - Harness

    @MainActor
    final class Harness {
        let database: AppDatabase
        let engine: FakePlaybackEngine
        let cache: FakeCache
        let sessionBackend: SessionSpy
        let service: PlaybackService
        let clock: FakeClock
        let databaseURL: URL

        init(database: AppDatabase, engine: FakePlaybackEngine, cache: FakeCache,
             sessionBackend: SessionSpy, service: PlaybackService, clock: FakeClock,
             databaseURL: URL) {
            self.database = database
            self.engine = engine
            self.cache = cache
            self.sessionBackend = sessionBackend
            self.service = service
            self.clock = clock
            self.databaseURL = databaseURL
        }
    }

    private func makeHarness(
        settings: AppSettings = .defaults(localeIdentifier: "en_US"),
        seed: Bool = true,
        cacheOverride: (any EpisodeCaching)? = nil,
        bufferingGrace: Duration = .milliseconds(400)
    ) async throws -> Harness {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("playback-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let databaseURL = directory.appendingPathComponent("anycast.db")
        let database = try await AppDatabase.openAt(databaseURL)
        if seed {
            try await seedQueue(database)
        }

        let clock = FakeClock()
        let backend = SessionSpy()
        let engine = FakePlaybackEngine()
        let cache = FakeCache()
        let service = PlaybackService(
            engine: engine,
            cache: cacheOverride ?? cache,
            store: DatabasePlaybackStore(database: database),
            settings: settings,
            session: AudioSessionController(backend: backend),
            nowPlaying: NowPlayingController(artworkProvider: NoArtwork()),
            nowMilliseconds: { clock.now },
            bufferingGrace: bufferingGrace
        )
        return Harness(database: database, engine: engine, cache: cache,
                       sessionBackend: backend, service: service, clock: clock,
                       databaseURL: databaseURL)
    }

    /// Two queued episodes; subtitle + translation rows ride on the head.
    private func seedQueue(_ database: AppDatabase) async throws {
        let repository = database.playlistRepository()
        let episodes = [
            PlaylistEpisodeRow(id: nil, title: "Ep 1", description: nil, duration: 600_000,
                               enclosureUrl: "https://x.example/ep1.mp3", pubDate: 1_000,
                               imageUrl: "https://x.example/cover1.jpg", channelTitle: "Channel",
                               rssFeedUrl: "https://x.example/feed.xml",
                               playlistId: 1, position: nil, playedDuration: 120_000),
            PlaylistEpisodeRow(id: nil, title: "Ep 2", description: nil, duration: 600_000,
                               enclosureUrl: "https://x.example/ep2.mp3", pubDate: 2_000,
                               imageUrl: "https://x.example/cover2.jpg", channelTitle: "Channel",
                               rssFeedUrl: "https://x.example/feed.xml",
                               playlistId: 1, position: nil, playedDuration: 0),
        ]
        for (index, episode) in episodes.enumerated() {
            try await repository.insertOrUpdateByIndex(episode, playlistId: 1, index: index)
        }
        try await database.subtitleRepository().insert(SubtitleRow(
            enclosureUrl: "https://x.example/ep1.mp3", status: "succeeded",
            subtitle: SubtitleSegment.encode([SubtitleSegment(start: 0, end: 4, text: "hi")]),
            language: "en"
        ))
        try await database.translationRepository().insert(TranslationRow(
            enclosureUrl: "https://x.example/ep1.mp3", status: "succeeded",
            translation: SubtitleSegment.encode([SubtitleSegment(start: 0, end: 4, text: "你好")]),
            language: "zh"
        ))
    }

    /// Restore the pointer so the service has a queue (as the startup DAG
    /// does after settings load).
    private func restore(_ harness: Harness,
                         settings: AppSettings = .defaults(localeIdentifier: "en_US")) async {
        await harness.service.restore(pointer: PlayerPointer(currentPlaylistId: 1),
                                      settings: settings)
    }

    private func waitUntil(_ condition: @MainActor () async -> Bool) async {
        for _ in 0..<2_000 {
            if await condition() { return }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    // MARK: - §5.1 cache-hit / cache-miss loading

    @Test("cache hit: local file loads at playedDuration; no download starts")
    func cacheHitLoad() async throws {
        let harness = try await makeHarness()
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness)
        let local = harness.databaseURL.deletingLastPathComponent().appending(path: "ep1.mp3")
        try Data([1, 2]).write(to: local)
        await harness.cache.setFile(url: "https://x.example/ep1.mp3", file: local)

        await harness.service.playByEpisode(harness.service.queue.first!)

        #expect(harness.engine.loads.count == 1)
        #expect(harness.engine.loads[0].url == local)
        #expect(harness.engine.loads[0].initialPositionMilliseconds == 120_000,
                "resume from playedDuration")
        #expect(await harness.cache.downloads.isEmpty, "cache hit never re-downloads")
    }

    @Test("a stale cache lookup never loads over a newer play (load-window race)")
    func staleLookupNeverLoads() async throws {
        let gated = GatedCache()
        let harness = try await makeHarness(cacheOverride: gated)
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness)
        let a = harness.service.queue[0]
        let b = harness.service.queue[1]
        let aURL = a.enclosureUrl!
        let bURL = b.enclosureUrl!

        // The older play parks inside its cache lookup…
        async let stalePlay: Void = harness.service.playByEpisode(a)
        await waitUntil { await gated.parkedURLs == [aURL] }

        // …the newer play fully loads and starts…
        await gated.resolve(url: bURL, result: nil)
        await harness.service.playByEpisode(b)
        #expect(harness.engine.loads.map(\.url.absoluteString) == [bURL])

        // …and only then does the older lookup land with a miss. The stale
        // source must be dropped, not loaded over the newer item.
        await gated.resolve(url: aURL, result: nil)
        _ = await stalePlay
        #expect(harness.engine.loads.map(\.url.absoluteString) == [bURL],
                "an older play's late lookup must not replace the newer item")
        #expect(harness.service.currentEpisode?.enclosureUrl == bURL)
    }

    @Test("mediaItem publishes at load INITIATION — before loading finishes (08 §12.2)")
    func mediaItemTiming() async throws {
        let harness = try await makeHarness()
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness)
        await harness.service.playByEpisode(harness.service.queue.first!)

        // The fake engine never "finishes" loading — yet the metadata is
        // already published.
        #expect(harness.engine.loads.count == 1)
        #expect(harness.service.nowPlaying.currentInfo[MPMediaItemPropertyTitle] as? String == "Ep 1")
        #expect(harness.service.nowPlaying.currentInfo[MPMediaItemPropertyAlbumTitle] as? String == "Channel")
    }

    // MARK: - §5.1 completion chain (K3)

    @Test("completion removes the head (rows + cache) and plays the next episode")
    func completionAdvances() async throws {
        let harness = try await makeHarness()
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness)
        let removedByHook = L2ContractTests.Locked<[String]>([])
        harness.service.onEpisodeRemoved = { url in removedByHook.with { $0.append(url) } }

        await harness.service.playByEpisode(harness.service.queue.first!)
        harness.engine.emit(.playingChanged(true))
        harness.engine.emit(.completed)

        await waitUntil { harness.service.currentEpisode?.enclosureUrl == "https://x.example/ep2.mp3" }

        // The finished episode is gone from every store: queue rows…
        let remaining = try await harness.database.playlistRepository().listEpisodes(playlistId: 1)
        #expect(remaining.map(\.enclosureUrl) == ["https://x.example/ep2.mp3"])
        // …but its paid subtitle and translation rows stay (deliberately
        // not the Dart K3 cascade: transcripts cost the user quota)…
        #expect(try await harness.database.subtitleRepository().get(byEnclosureURL: "https://x.example/ep1.mp3") != nil)
        #expect(try await harness.database.translationRepository().get(byEnclosureURL: "https://x.example/ep1.mp3", language: "zh") != nil)
        // …and its cache file.
        #expect(await harness.cache.removed == ["https://x.example/ep1.mp3"])
        #expect(removedByHook.with { $0 } == ["https://x.example/ep1.mp3"])

        // The next head plays automatically.
        #expect(harness.engine.loads.map(\.url.absoluteString).last == "https://x.example/ep2.mp3")
        #expect(harness.engine.loads.last?.initialPositionMilliseconds == 0)
        await harness.service.flushStoreWrites()
        let history = try await harness.database.historyRepository().listAll()
        #expect(history.contains { $0.enclosureUrl == "https://x.example/ep2.mp3" })
    }

    @Test("completion for an episode that is not the queue head leaves queue, rows and cache untouched")
    func completionOfNonHeadIsIgnored() async throws {
        let harness = try await makeHarness()
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness)
        let removedByHook = L2ContractTests.Locked<[String]>([])
        harness.service.onEpisodeRemoved = { url in removedByHook.with { $0.append(url) } }

        // The playing episode is NOT the queue head (e.g. a stray end-of-item
        // notification from some other player item).
        await harness.service.playByEpisode(harness.service.queue[1])
        let loadsBefore = harness.engine.loads.count
        harness.engine.emit(.completed)
        try? await Task.sleep(for: .milliseconds(100))
        await harness.service.flushStoreWrites()

        let remaining = try await harness.database.playlistRepository().listEpisodes(playlistId: 1)
        #expect(remaining.map(\.enclosureUrl) == ["https://x.example/ep1.mp3", "https://x.example/ep2.mp3"])
        #expect(harness.service.queue.count == 2)
        #expect(harness.service.currentEpisode?.enclosureUrl == "https://x.example/ep2.mp3")
        #expect(harness.engine.loads.count == loadsBefore)
        #expect(await harness.cache.removed.isEmpty)
        #expect(removedByHook.with { $0 }.isEmpty)
        #expect(try await harness.database.subtitleRepository().get(byEnclosureURL: "https://x.example/ep1.mp3") != nil)
    }

    // MARK: - AVPlayerEngine notification filtering

    @Test("AVPlayerEngine ignores end/failure notifications from foreign items, honours its own")
    func engineIgnoresForeignItems() async throws {
        let engine = AVPlayerEngine()
        let events = L2ContractTests.Locked<[String]>([])
        engine.events = { event in
            switch event {
            case .completed: events.with { $0.append("completed") }
            case .failed: events.with { $0.append("failed") }
            default: break
            }
        }
        // Local file URLs keep this deterministic: a network URL races the
        // assertions — its genuine DNS/load failure lands inside the same
        // 150 ms window and pollutes the filtering expectations.
        engine.load(url: URL(fileURLWithPath: "/nonexistent/anycast-engine-own.mp3"),
                    initialPositionMilliseconds: 0)
        let own = try #require(engine.currentItemForTesting)
        let foreign = AVPlayerItem(url: URL(fileURLWithPath: "/nonexistent/anycast-engine-foreign.mp3"))

        // Settle the own item's (immediate, offline) load failure and drain
        // it — the assertions below must observe ONLY notification filtering.
        try await Task.sleep(for: .milliseconds(300))
        _ = events.with { $0.removeAll() }

        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: foreign)
        NotificationCenter.default.post(name: .AVPlayerItemFailedToPlayToEndTime, object: foreign)
        try await Task.sleep(for: .milliseconds(150))
        #expect(events.with { $0 }.isEmpty, "a foreign item must not complete or fail the engine")

        NotificationCenter.default.post(name: AVPlayerItem.didPlayToEndTimeNotification, object: own)
        try await Task.sleep(for: .milliseconds(150))
        #expect(events.with { $0 } == ["completed"])
    }

    @Test("continuousPlaying off: after completion the service pauses and resets the progress display")
    func completionStopsWithoutContinuous() async throws {
        var settings = AppSettings.defaults(localeIdentifier: "en_US")
        settings.continuousPlaying = false
        let harness = try await makeHarness(settings: settings)
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness, settings: settings)

        await harness.service.playByEpisode(harness.service.queue.first!)
        harness.engine.emit(.playingChanged(true))
        harness.engine.emit(.completed)

        await waitUntil { harness.service.currentEpisode?.enclosureUrl == "https://x.example/ep2.mp3" }
        await waitUntil { harness.service.isPlaying == false }

        // The next episode LOADED (queue-head semantics) but paused, with
        // the progress display reset to its saved position.
        #expect(harness.engine.loads.count == 2)
        #expect(harness.engine.pauseCount >= 1)
        #expect(harness.service.positionData.positionMilliseconds == 0,
                "initProgress shows the new head's playedDuration")
    }

    @Test("sleep timer End of episode: with continuous play on, the next head loads paused once")
    func completionStopsAtEpisodeEnd() async throws {
        let harness = try await makeHarness()
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness)
        let sleepTimer = SleepTimerController()
        sleepTimer.setStopAtEpisodeEnd()
        harness.service.shouldStopAtEpisodeEnd = { sleepTimer.consumeEpisodeEnd() }

        await harness.service.playByEpisode(harness.service.queue.first!)
        harness.engine.emit(.playingChanged(true))
        harness.engine.emit(.completed)

        await waitUntil { harness.service.currentEpisode?.enclosureUrl == "https://x.example/ep2.mp3" }
        await waitUntil { harness.service.isPlaying == false }
        #expect(harness.engine.pauseCount >= 1)
        #expect(sleepTimer.stopsAtEpisodeEnd == false, "one-shot: the mode switches off as it fires")
    }

    @Test("continuousPlaying off: the transition pause never persists the pre-seek ~0 over the new head")
    func completionPauseKeepsHeadProgress() async throws {
        var settings = AppSettings.defaults(localeIdentifier: "en_US")
        settings.continuousPlaying = false
        let harness = try await makeHarness(settings: settings)
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        // The new head carries half-listened progress…
        try await harness.database.playlistRepository()
            .updatePlayedDuration(40_000, byEnclosureURL: "https://x.example/ep2.mp3")
        await restore(harness, settings: settings)

        // …and the engine behaves like real AVPlayer across the transition
        // load: position reads zero until the pending initial seek lands.
        harness.engine.appliesInitialPositionSynchronously = false
        await harness.service.playByEpisode(harness.service.queue.first!)
        harness.engine.emit(.playingChanged(true))
        harness.engine.emit(.completed)
        await waitUntil { harness.engine.pauseCount >= 1 }

        await harness.service.flushStoreWrites()
        let row = try await harness.database.playlistRepository()
            .episode(byEnclosureURL: "https://x.example/ep2.mp3")
        #expect(row?.playedDuration == 40_000,
                "the head keeps its saved progress (Dart's pause persists nothing)")
        #expect(harness.service.queue.first?.playedDuration == 40_000)
        #expect(harness.service.positionData.positionMilliseconds == 40_000,
                "initProgress shows the saved position, not the engine's pre-seek zero")
    }

    @Test("drained queue: pause + clear — the player pointer row is deleted (K31 stays recoverable)")
    func drainedQueueClears() async throws {
        // Single-episode queue: complete it and the queue drains.
        let harness = try await makeHarness(seed: false)
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        let repository = harness.database.playlistRepository()
        try await repository.insertOrUpdateByIndex(
            PlaylistEpisodeRow(title: "Ep only", duration: 600_000,
                               enclosureUrl: "https://x.example/only.mp3",
                               channelTitle: "Channel", rssFeedUrl: "https://x.example/feed.xml",
                               playlistId: 1, playedDuration: 0),
            playlistId: 1, index: 0
        )
        await restore(harness)

        await harness.service.playByEpisode(harness.service.queue.first!)
        harness.engine.emit(.playingChanged(true))
        harness.engine.emit(.completed)

        await waitUntil { harness.service.currentPlaylistId == nil }
        #expect(harness.engine.pauseCount >= 1)
        await harness.service.flushStoreWrites()

        // Pointer row gone: K31 — reopening re-creates defaults and reads
        // "no playback state" without an error.
        let pointer = try await harness.database.playerRepository().loadPointer()
        #expect(pointer?.currentPlaylistId == nil)

        let reopened = try await AppDatabase.openAt(harness.databaseURL)
        let restored = try await reopened.playerRepository().loadPointer()
        #expect(restored?.currentPlaylistId == nil)

        // Queue drained → the session deactivates politely (K18).
        #expect(harness.sessionBackend.calls.contains(.deactivate))
        // …the engine keeps no playable item and the system card is gone
        // (the old app left a zombie lock-screen entry).
        #expect(harness.engine.hasItem == false)
        #expect(harness.engine.unloadCount == 1)
        #expect(harness.service.nowPlaying.isPublishing == false)
    }

    // MARK: - Manual clear (remove of the playing head)

    @Test("manual clear (remove of the playing head): full teardown, remaining rows survive")
    func manualClearTearsDownWithoutZombie() async throws {
        let harness = try await makeHarness()
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness)

        await harness.service.playByEpisode(harness.service.queue.first!)
        harness.engine.emit(.playingChanged(true))
        // A mid-playback failure leaves stale error state the clear below
        // must sweep (the player retry row dies with the player). Re-raise
        // the transport flags afterwards so the clear's OWN resets are
        // what the assertions observe — not leftovers of the failure path.
        harness.engine.emit(.failed("stale failure"))
        harness.engine.emit(.playingChanged(true))
        harness.engine.emit(.loadingChanged(true))
        harness.engine.emitsOnUnload = false
        await waitUntil { harness.service.isLoading }  // past the loading grace
        #expect(harness.service.isPlaying == true)
        #expect(harness.service.isLoading == true)
        await harness.service.flushStoreWrites()
        #expect(harness.service.nowPlaying.currentInfo[MPMediaItemPropertyTitle] as? String == "Ep 1")

        // The binder's remove-of-head sequence: cascade the row away
        // FIRST, then clear the player (playlists.dart:185-188).
        try await harness.database.playlistRepository()
            .removeEpisode(byEnclosureURL: "https://x.example/ep1.mp3")
        await harness.service.clear()

        // No zombie: episode, queue, pointer, engine item, Now Playing all
        // gone; the session hands audio focus back; the stale failure
        // state dies with the player (the retry row must not survive).
        #expect(harness.service.currentEpisode == nil)
        #expect(harness.service.queue.isEmpty)
        #expect(harness.service.currentPlaylistId == nil)
        #expect(harness.service.positionData == .zero)
        #expect(harness.service.playbackError == nil)
        #expect(harness.service.isPlaying == false)
        #expect(harness.service.isLoading == false)
        #expect(harness.engine.hasItem == false)
        #expect(harness.service.nowPlaying.isPublishing == false)
        #expect(harness.sessionBackend.calls.contains(.deactivate))
        await harness.service.flushStoreWrites()
        let pointer = try await harness.database.playerRepository().loadPointer()
        #expect(pointer?.currentPlaylistId == nil)

        // The non-head row stays in the database — the playlist screen's
        // reload re-reads it; only the player forgot the queue.
        let remaining = try await harness.database.playlistRepository().listEpisodes(playlistId: 1)
        #expect(remaining.map(\.enclosureUrl) == ["https://x.example/ep2.mp3"])

        // A cleared player ignores the lock-screen transport: resuming
        // replays nothing instead of resurrecting the removed episode.
        await harness.service.play()
        #expect(harness.engine.playCount == 1, "play() on no current episode never reaches the engine again")
    }

    @Test("removing the playing head loads the next episode PAUSED; Undo restores the head paused at its progress")
    func removePlayingLoadsNextPausedAndUndoRestores() async throws {
        let harness = try await makeHarness()
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness)
        let repository = harness.database.playlistRepository()
        let head = "https://x.example/ep1.mp3"
        let next = "https://x.example/ep2.mp3"

        await harness.service.playByEpisode(harness.service.queue.first!)
        harness.engine.emit(.playingChanged(true))
        let playsBefore = harness.engine.playCount
        let removedRow = try #require(try await repository.episode(byEnclosureURL: head))

        try await repository.removeEpisode(byEnclosureURL: head)
        await harness.service.replaceCurrentWithNext()

        // The next episode is current and loaded, but nothing plays.
        #expect(harness.service.currentEpisode?.enclosureUrl == next)
        #expect(harness.service.queue.first?.enclosureUrl == next)
        #expect(harness.service.queue.map(\.enclosureUrl) == [next])
        #expect(harness.service.currentPlaylistId == 1)
        #expect(harness.service.isPlaying == false)
        #expect(harness.engine.playCount == playsBefore, "no auto-play")
        #expect(harness.engine.pauseCount >= 1)
        #expect(harness.engine.loads.last?.url.absoluteString == next)
        #expect(harness.engine.hasItem)
        #expect(harness.service.nowPlaying.currentInfo[MPMediaItemPropertyTitle] as? String == "Ep 2")
        await harness.service.flushStoreWrites()
        #expect(try await harness.database.playerRepository().loadPointer()?.currentPlaylistId == 1)

        // Undo: re-insert at the head with its progress, make it current again.
        try await repository.insertOrUpdateByIndex(removedRow, playlistId: 1, index: 0)
        await harness.service.restoreCurrentPaused(enclosureURL: head, playlistId: 1)
        #expect(harness.service.currentEpisode?.enclosureUrl == head)
        #expect(harness.service.queue.map(\.enclosureUrl) == [head, next])
        #expect(harness.service.queue.first?.enclosureUrl == harness.service.currentEpisode?.enclosureUrl)
        #expect(harness.service.positionData.positionMilliseconds == 120_000)
        #expect(harness.engine.loads.last?.url.absoluteString == head)
        #expect(harness.engine.loads.last?.initialPositionMilliseconds == 120_000)
        #expect(harness.service.isPlaying == false)
        #expect(harness.engine.playCount == playsBefore, "Undo never starts playback")
    }

    @Test("removing the playing episode with no next episode clears the player like clear()")
    func removePlayingWithoutNextClears() async throws {
        let harness = try await makeHarness(seed: false)
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        let repository = harness.database.playlistRepository()
        try await repository.insertOrUpdateByIndex(
            PlaylistEpisodeRow(title: "Ep only", duration: 600_000,
                               enclosureUrl: "https://x.example/only.mp3",
                               channelTitle: "Channel", rssFeedUrl: "https://x.example/feed.xml",
                               playlistId: 1, playedDuration: 0),
            playlistId: 1, index: 0
        )
        await restore(harness)
        await harness.service.playByEpisode(harness.service.queue.first!)

        try await repository.removeEpisode(byEnclosureURL: "https://x.example/only.mp3")
        await harness.service.replaceCurrentWithNext()

        #expect(harness.service.currentEpisode == nil)
        #expect(harness.service.currentPlaylistId == nil)
        #expect(harness.service.queue.isEmpty)
        #expect(harness.engine.hasItem == false)
        #expect(harness.service.nowPlaying.isPublishing == false)
    }

    @Test("late engine events after clear do not resurrect the Now Playing card")
    func lateEventsDoNotResurrectCard() async throws {
        let harness = try await makeHarness()
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness)
        await harness.service.playByEpisode(harness.service.queue.first!)
        #expect(harness.service.nowPlaying.currentInfo.isEmpty == false)

        await harness.service.clear()
        #expect(harness.service.nowPlaying.isPublishing == false)

        // Production ordering: the async KVO of replaceCurrentItem(nil), a
        // trailing periodic tick, and a speed change can all land AFTER the
        // clear — the publish gate must keep the card gone.
        harness.engine.emit(.playingChanged(false))
        harness.engine.emit(.positionTick(
            positionMilliseconds: 42_000, bufferedMilliseconds: 60_000,
            durationMilliseconds: 600_000
        ))
        harness.service.setSpeed(1.5)
        #expect(harness.service.nowPlaying.isPublishing == false,
                "a late event republished the cleared card")

        // A new episode reopens the gate and republishes normally (the
        // in-memory queue emptied with the clear — take the row the
        // playlist screen would re-read from the database).
        let ep2 = try await harness.database.playlistRepository()
            .episode(byEnclosureURL: "https://x.example/ep2.mp3")
        await harness.service.playByEpisode(try #require(ep2))
        #expect(harness.service.nowPlaying.currentInfo[MPMediaItemPropertyTitle] as? String == "Ep 2")
    }

    @Test("zombie completion after a head removal must not cascade the next episode away")
    func removedHeadCompletionSparesTheNextEpisode() async throws {
        let harness = try await makeHarness()
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness)
        await harness.service.playByEpisode(harness.service.queue.first!)
        harness.engine.emit(.playingChanged(true))

        // Remove the playing head (binder sequence — including its own
        // cache eviction), then the zombie item plays to its end on a real
        // device (or any late completed event arrives) — historically
        // handleCompleted took queue.first (= the NEXT episode) and
        // cascade-deleted its rows, subtitle, translation and cache.
        try await harness.database.playlistRepository()
            .removeEpisode(byEnclosureURL: "https://x.example/ep1.mp3")
        await harness.cache.remove(url: "https://x.example/ep1.mp3")
        await harness.service.clear()
        // The screen resync after a removal reloads the queue: a no-op on
        // the fixed clear (no current playlist), but the exact step that
        // re-armed [ep2] in the pre-fix sequence.
        await harness.service.reloadQueue()
        harness.engine.emit(.completed)
        // The completion is fire-and-forget in production; flushStoreWrites
        // tracks it, so the assertions below cannot beat it.
        await harness.service.flushStoreWrites()

        // Ep 2 — never removed by the user — survives entirely.
        let remaining = try await harness.database.playlistRepository().listEpisodes(playlistId: 1)
        #expect(remaining.map(\.enclosureUrl) == ["https://x.example/ep2.mp3"],
                "the zombie completion cascade-deleted the next episode")
        let cacheRemovals = await harness.cache.removed
        #expect(cacheRemovals == ["https://x.example/ep1.mp3"],
                "the zombie completion evicted the next episode's cache")
    }

    @Test("cleared player: a trailing tick writes no progress anywhere")
    func clearedTickWritesNothing() async throws {
        let harness = try await makeHarness()
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness)
        await harness.service.playByEpisode(harness.service.queue.first!)
        harness.engine.emit(.playingChanged(true))

        try await harness.database.playlistRepository()
            .removeEpisode(byEnclosureURL: "https://x.example/ep1.mp3")
        await harness.service.clear()

        harness.clock.advance(3_000)
        harness.engine.emit(.positionTick(
            positionMilliseconds: 90_000, bufferedMilliseconds: 120_000,
            durationMilliseconds: 600_000
        ))
        await harness.service.flushStoreWrites()

        // K11: the progress UI must not move on a cleared player and no
        // episode may come back for a later write to act on.
        #expect(harness.service.positionData == .zero)
        #expect(harness.service.currentEpisode == nil)
    }

    @Test("clear during an in-flight play does not re-activate audio or load a stale source")
    func clearDuringInFlightPlay() async throws {
        let gate = GatedCache()
        let harness = try await makeHarness(cacheOverride: gate)
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness)

        // Park the play inside its cache lookup…
        let playTask = Task { await harness.service.playByEpisode(harness.service.queue.first!) }
        await waitUntil { await gate.parkedURLs.contains("https://x.example/ep1.mp3") }
        // …clear the player while it is suspended, then let the lookup land.
        await harness.service.clear()
        await gate.resolve(url: "https://x.example/ep1.mp3", result: nil)
        await playTask.value

        #expect(harness.engine.loads.isEmpty, "the stale play loaded a source after the clear")
        #expect(harness.engine.playCount == 0)
        // The clear releases the session only when it held it; either way
        // the stale play must not (re)claim audio focus afterwards.
        #expect(!harness.sessionBackend.calls.contains(.activate),
                "the stale play re-activated the audio session after the clear")
        #expect(harness.service.currentEpisode == nil)
    }

    // MARK: - §5.1 seek paths

    @Test("seekByRelative clamps to [0, duration]; nil duration no longer crashes (K4)")
    func relativeSeekClamps() async throws {
        let harness = try await makeHarness()
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness)
        await harness.service.playByEpisode(harness.service.queue.first!)

        harness.engine.positionMilliseconds = 5_000
        harness.engine.durationMilliseconds = 100_000
        harness.service.seekByRelative(10_000)
        #expect(harness.engine.seeks.last == 15_000)

        harness.service.seekByRelative(1_000_000)
        #expect(harness.engine.seeks.last == 100_000, "upper clamp to duration")

        harness.service.seekByRelative(-1_000_000)
        #expect(harness.engine.seeks.last == 0, "lower clamp to zero")

        // Unknown duration: no crash, no upper clamp (K4 fix — the Dart
        // `_player.duration!` crash family).
        harness.engine.durationMilliseconds = nil
        harness.service.seekByRelative(1_000_000)
        #expect(harness.engine.seeks.last == 1_000_000)
    }

    @Test("seekByRelative is a no-op without a current episode (zombie lock-screen guard)")
    func relativeSeekRequiresEpisode() async throws {
        let harness = try await makeHarness(seed: false)
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        // No restore → currentEpisode == nil, as on a fresh install.
        harness.service.seekByRelative(10_000)
        #expect(harness.engine.seeks.isEmpty)

        // And after a real clear mid-playback.
        try await harness.database.playlistRepository().insertOrUpdateByIndex(
            PlaylistEpisodeRow(title: "Ep only", duration: 600_000,
                               enclosureUrl: "https://x.example/only.mp3",
                               channelTitle: "Channel", rssFeedUrl: "https://x.example/feed.xml",
                               playlistId: 1, playedDuration: 0),
            playlistId: 1, index: 0
        )
        await restore(harness)
        await harness.service.playByEpisode(harness.service.queue.first!)
        harness.service.seekByRelative(10_000)
        #expect(harness.engine.seeks == [10_000])
        await harness.service.clear()
        harness.service.seekByRelative(10_000)
        #expect(harness.engine.seeks == [10_000], "no further seek once cleared")
    }

    @Test("seek on the loaded episode updates positionData immediately (incl. 0), avoids pausing while playing, and resumes if paused")
    func seekSameEpisode() async throws {
        let harness = try await makeHarness()
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness)
        await harness.service.playByEpisode(harness.service.queue.first!)

        #expect(try await harness.database.historyRepository().listAll().count == 1,
                "playByEpisode inserts history once")

        let pausesBefore = harness.engine.pauseCount
        let playsBefore = harness.engine.playCount
        await harness.service.seek(50_000)
        #expect(harness.engine.pauseCount == pausesBefore, "already-playing seek does not pause/restart playback")
        #expect(harness.engine.playCount == playsBefore)
        #expect(harness.engine.seeks == [50_000])
        #expect(harness.service.positionData.positionMilliseconds == 50_000)

        await harness.service.seek(0)
        #expect(harness.engine.seeks == [50_000, 0])
        #expect(harness.service.positionData.positionMilliseconds == 0,
                "seeking to 0:00 commits immediately without waiting for a non-zero tick")

        harness.service.pause()
        let playsWhilePaused = harness.engine.playCount
        await harness.service.seek(12_000)
        #expect(harness.service.positionData.positionMilliseconds == 12_000)
        #expect(harness.engine.playCount == playsWhilePaused + 1, "seeking while paused resumes playback")
        #expect(try await harness.database.historyRepository().listAll().count == 1,
                "same-episode seek never re-inserts history")
    }

    @Test("seek before anything is loaded reloads the episode at the target (mini-player +30 s path)")
    func seekWithoutLoadedItem() async throws {
        let harness = try await makeHarness()
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness)
        #expect(harness.engine.loads.isEmpty, "cold restore preloads nothing")

        await harness.service.seek(150_000)
        #expect(harness.engine.loads.count == 1)
        #expect(harness.engine.loads[0].initialPositionMilliseconds == 150_000,
                "reload carries the seek target as the initial position")

        // Dart's seek path is handler-level on a different/unloaded episode:
        // no history insert, no pointer write (unlike a controller-level
        // playByEpisode).
        await harness.service.flushStoreWrites()
        #expect(try await harness.database.historyRepository().listAll().isEmpty,
                "the cold-seek reload never inserts history")
        let pointer = try await harness.database.playerRepository().loadPointer()
        #expect(pointer?.currentPlaylistId == nil, "and never writes the pointer")
    }

    // MARK: - §5.1 progress persistence (K24) + event filter (K11)

    @Test("progress persists every 2 s while playing, and on pause / background")
    func progressPersistence() async throws {
        let harness = try await makeHarness()
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness)
        await harness.service.playByEpisode(harness.service.queue.first!)
        harness.engine.emit(.playingChanged(true))

        func playedDurationInDB() async throws -> Int64 {
            await harness.service.flushStoreWrites()
            let row = try await harness.database.playlistRepository()
                .episode(byEnclosureURL: "https://x.example/ep1.mp3")
            return row?.playedDuration ?? -1
        }

        // Ticks every 500 ms of fake time; only the 2 s boundary persists.
        for step in 1...5 {
            harness.clock.advance(500)
            harness.engine.positionMilliseconds = Int64(step) * 500
            harness.engine.emit(.positionTick(
                positionMilliseconds: harness.engine.positionMilliseconds,
                bufferedMilliseconds: 600_000,
                durationMilliseconds: 600_000
            ))
        }
        #expect(try await playedDurationInDB() == 2_000)

        harness.clock.advance(2_000)
        harness.engine.positionMilliseconds = 4_500
        harness.engine.emit(.positionTick(positionMilliseconds: 4_500,
                                          bufferedMilliseconds: 600_000,
                                          durationMilliseconds: 600_000))
        #expect(try await playedDurationInDB() == 4_500)

        // Pause saves immediately (K24).
        harness.engine.positionMilliseconds = 5_200
        harness.service.pause()
        #expect(try await playedDurationInDB() == 5_200)

        // Background entry saves again (K24).
        harness.engine.positionMilliseconds = 5_400
        harness.service.applicationDidEnterBackground()
        #expect(try await playedDurationInDB() == 5_400)
    }

    @Test("K11: paused / loading / zero-position / zero-buffered ticks never move the progress UI")
    func progressEventFilter() async throws {
        let harness = try await makeHarness()
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness)
        await harness.service.playByEpisode(harness.service.queue.first!)
        harness.engine.emit(.playingChanged(true))
        harness.engine.emit(.positionTick(positionMilliseconds: 8_000,
                                          bufferedMilliseconds: 600_000,
                                          durationMilliseconds: 600_000))
        #expect(harness.service.positionData.positionMilliseconds == 8_000)

        // Not playing → frozen.
        harness.engine.emit(.playingChanged(false))
        harness.engine.emit(.positionTick(positionMilliseconds: 9_000,
                                          bufferedMilliseconds: 600_000,
                                          durationMilliseconds: 600_000))
        #expect(harness.service.positionData.positionMilliseconds == 8_000)

        // Loading → frozen.
        harness.engine.emit(.playingChanged(true))
        harness.engine.emit(.loadingChanged(true))
        harness.engine.emit(.positionTick(positionMilliseconds: 10_000,
                                          bufferedMilliseconds: 600_000,
                                          durationMilliseconds: 600_000))
        #expect(harness.service.positionData.positionMilliseconds == 8_000)

        // position == 0 or buffered == 0 → frozen.
        harness.engine.emit(.loadingChanged(false))
        harness.engine.emit(.positionTick(positionMilliseconds: 0,
                                          bufferedMilliseconds: 600_000,
                                          durationMilliseconds: 600_000))
        #expect(harness.service.positionData.positionMilliseconds == 8_000)
        harness.engine.emit(.positionTick(positionMilliseconds: 11_000,
                                          bufferedMilliseconds: 0,
                                          durationMilliseconds: 600_000))
        #expect(harness.service.positionData.positionMilliseconds == 8_000)

        // Healthy tick moves it again.
        harness.engine.emit(.positionTick(positionMilliseconds: 12_000,
                                          bufferedMilliseconds: 600_000,
                                          durationMilliseconds: 600_000))
        #expect(harness.service.positionData.positionMilliseconds == 12_000)
    }

    // MARK: - Cold-start restore

    @Test("cold restore shows the saved position, preloads NOTHING, and re-applies the persisted speed")
    func coldRestore() async throws {
        var settings = AppSettings.defaults(localeIdentifier: "en_US")
        settings.speed = 1.5
        let harness = try await makeHarness(settings: settings)
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness, settings: settings)

        #expect(harness.engine.loads.isEmpty, "no source preloaded before the user plays")
        #expect(harness.service.currentEpisode?.enclosureUrl == "https://x.example/ep1.mp3")
        #expect(harness.service.positionData.positionMilliseconds == 120_000,
                "UI progress = playedDuration")
        #expect(harness.service.positionData.durationMilliseconds == 600_000,
                "UI duration = RSS duration")
        #expect(harness.engine.speeds.last == 1.5,
                "the persisted speed reaches the engine at restore (§5.6)")

        // First play loads at the saved position and activates the session.
        await harness.service.play()
        #expect(harness.engine.loads.count == 1)
        #expect(harness.engine.loads[0].initialPositionMilliseconds == 120_000)
        #expect(harness.sessionBackend.calls.contains(.activate))
    }

    // MARK: - K30 history semantics

    @Test("every resume re-inserts history; id and ordering position stay unchanged (K30)")
    func historyResumeSemantics() async throws {
        let harness = try await makeHarness()
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness)
        await harness.service.playByEpisode(harness.service.queue.first!)

        let first = try await harness.database.historyRepository().listAll()
        #expect(first.count == 1)

        // Pause → resume: the delete+INSERT(REPLACE) keeps the same id.
        harness.service.pause()
        await harness.service.play()
        // The resume's insert runs after the play call (fire-and-forget).
        await harness.service.flushStoreWrites()
        let second = try await harness.database.historyRepository().listAll()
        #expect(second.count == 1)
        #expect(second.first?.id == first.first?.id, "id unchanged — no reordering")
    }

    // MARK: - K6 failure + retry

    @Test("engine failure surfaces as an error; retry reloads at the last position (K6)")
    func failureAndRetry() async throws {
        let harness = try await makeHarness()
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness)
        await harness.service.playByEpisode(harness.service.queue.first!)
        harness.engine.emit(.playingChanged(true))
        harness.engine.positionMilliseconds = 130_000

        harness.engine.emit(.failed("network gone"))
        #expect(harness.service.playbackError == "network gone")

        await harness.service.retry()
        #expect(harness.service.playbackError == nil)
        #expect(harness.engine.loads.count == 2)
        #expect(harness.engine.loads.last?.initialPositionMilliseconds == 130_000,
                "retry resumes from the last known position")
        #expect(harness.engine.playCount >= 2)
    }

    @Test("engine failure ends the loading state — the lottie and controls must not spin forever")
    func failureClearsLoading() async throws {
        let harness = try await makeHarness()
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness)
        await harness.service.playByEpisode(harness.service.queue.first!)

        // AVPlayer can park at .waitingToPlayAtSpecifiedRate when the item
        // fails, so the engine's loading leg never lands on its own.
        // Loading shows once the load outlasts the grace window.
        harness.engine.emit(.loadingChanged(true))
        await waitUntil { harness.service.isLoading }
        #expect(harness.service.isLoading)

        harness.engine.emit(.failed("unreachable host"))
        #expect(!harness.service.isLoading, "a failed load is no longer loading")
        #expect(!harness.service.isPlaying)
        #expect(harness.service.playbackError == "unreachable host")
    }

    // MARK: - speed (§5.6)

    @Test("speed applies to the engine and persists; the 7 slider values stay exact (G9)")
    func speedSetting() async throws {
        let harness = try await makeHarness()
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness)
        await harness.service.playByEpisode(harness.service.queue.first!)

        harness.service.setSpeed(1.5)
        #expect(harness.engine.speeds.last == 1.5)
        await harness.service.flushStoreWrites()
        let settings = try await harness.database.settingsRepository().load()
        #expect(settings.speed == 1.5)

        #expect(SettingsCodec.speedSteps == [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0])
    }

    // MARK: - Re-render hygiene (screens observe only what they show)

    /// Whether `read`'s observed properties are written during `body`.
    private func notifies(_ read: @escaping @MainActor () -> Void,
                          during body: @MainActor () async -> Void) async -> Bool {
        final class Flag: @unchecked Sendable { var fired = false }
        let flag = Flag()
        withObservationTracking { read() } onChange: { flag.fired = true }
        await body()
        return flag.fired
    }

    @Test("progress saves never touch the identity properties screens observe")
    func progressSaveKeepsIdentityQuiet() async throws {
        let harness = try await makeHarness()
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness)
        await harness.service.playByEpisode(harness.service.queue.first!)
        harness.engine.emit(.playingChanged(true))
        let service = harness.service

        let identityNotified = await notifies({
            _ = service.currentEpisodeContent
            _ = service.queueEnclosureURLs
        }) {
            // A 2 s save while playing, then the pause save.
            harness.clock.advance(2_500)
            harness.engine.positionMilliseconds = 4_000
            harness.engine.emit(.positionTick(positionMilliseconds: 4_000,
                                              bufferedMilliseconds: 600_000,
                                              durationMilliseconds: 600_000))
            harness.engine.positionMilliseconds = 5_200
            harness.service.pause()
        }
        #expect(!identityNotified, "a progress save must not re-render episode/queue observers")
        #expect(service.currentEpisode?.playedDuration == 5_200, "the save itself still lands")
        #expect(service.queue.first?.playedDuration == 5_200)

        // A real change of track still notifies.
        let switchNotified = await notifies({ _ = service.currentEpisodeContent }) {
            await service.playByEpisode(service.queue[1])
        }
        #expect(switchNotified)
        #expect(service.currentEpisodeContent?.enclosureUrl == "https://x.example/ep2.mp3")
    }

    @Test("a short buffering wait never shows loading; a long one does")
    func bufferingGrace() async throws {
        let harness = try await makeHarness(bufferingGrace: .milliseconds(150))
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness)
        await harness.service.playByEpisode(harness.service.queue.first!)
        harness.engine.emit(.loadingChanged(false))
        harness.engine.emit(.playingChanged(true))
        let service = harness.service

        // Resume-style blip: waiting, then playing, inside the grace.
        let loadingNotified = await notifies({ _ = service.isLoading }) {
            harness.engine.emit(.bufferingChanged(true))
            harness.engine.emit(.bufferingChanged(false))
            try? await Task.sleep(for: .milliseconds(300))
        }
        #expect(!loadingNotified, "a buffering blip must not flash the loading state")
        #expect(service.isPlaying, "the play intent holds through the wait")

        // A stall that outlasts the grace reads as loading, and ends cleanly.
        harness.engine.emit(.bufferingChanged(true))
        #expect(!service.isLoading)
        await waitUntil { service.isLoading }
        #expect(service.isLoading)
        harness.engine.emit(.bufferingChanged(false))
        #expect(!service.isLoading)
    }

    @Test("first play of a quickly-ready item never shows loading; a slow load does")
    func itemLoadGrace() async throws {
        let harness = try await makeHarness(bufferingGrace: .milliseconds(150))
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness)
        let service = harness.service

        // Cold start → play: the engine attaches the item (cached file,
        // ready in a frame), then waits briefly and plays.
        let loadingNotified = await notifies({ _ = service.isLoading }) {
            await service.play()
            harness.engine.emit(.loadingChanged(true))
            harness.engine.emit(.bufferingChanged(true))
            harness.engine.emit(.loadingChanged(false))
            harness.engine.emit(.bufferingChanged(false))
            try? await Task.sleep(for: .milliseconds(300))
        }
        #expect(harness.engine.loads.count == 1)
        #expect(!loadingNotified, "a load that is ready inside the grace must not flash loading")
        #expect(service.isPlaying, "the glyph shows pause from the tap on")

        // Switching episodes over a slow stream: loading appears after the
        // grace, stays while the item load hands over to buffering, and
        // clears when both end.
        await service.playByEpisode(service.queue[1])
        harness.engine.emit(.loadingChanged(true))
        #expect(!service.isLoading)
        await waitUntil { service.isLoading }
        #expect(service.isLoading)
        harness.engine.emit(.bufferingChanged(true))
        harness.engine.emit(.loadingChanged(false))
        #expect(service.isLoading, "still waiting: buffering after the item is ready")
        harness.engine.emit(.bufferingChanged(false))
        #expect(!service.isLoading)
    }

    @Test("while buffering, ticks neither move the progress UI nor persist (pre-seek ~0 guard)")
    func bufferingTicksStayInert() async throws {
        let harness = try await makeHarness()
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness)
        await harness.service.playByEpisode(harness.service.queue.first!)
        harness.engine.emit(.loadingChanged(false))
        harness.engine.emit(.playingChanged(true))
        harness.engine.emit(.bufferingChanged(true))

        harness.clock.advance(3_000)
        harness.engine.emit(.positionTick(positionMilliseconds: 40,
                                          bufferedMilliseconds: 600_000,
                                          durationMilliseconds: 600_000))
        #expect(harness.service.positionData.positionMilliseconds == 120_000)
        await harness.service.flushStoreWrites()
        let row = try await harness.database.playlistRepository()
            .episode(byEnclosureURL: "https://x.example/ep1.mp3")
        #expect(row?.playedDuration == 120_000, "a waiting item never overwrites the saved position")
    }

    @Test("pause and resume flip the play state at once; history is written after play")
    func optimisticToggle() async throws {
        let harness = try await makeHarness()
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness)
        await harness.service.playByEpisode(harness.service.queue.first!)
        harness.engine.emit(.playingChanged(true))

        harness.service.pause()
        #expect(!harness.service.isPlaying, "no wait for the engine's status hop")
        await harness.service.play()
        #expect(harness.service.isPlaying)
        #expect(harness.engine.playCount == 2)

        await harness.service.flushStoreWrites()
        #expect(try await harness.database.historyRepository().listAll().count == 1)
    }

    @Test("writes that change nothing notify nobody")
    func unchangedWritesQuiet() async throws {
        let harness = try await makeHarness()
        defer { SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(),
                                     closing: [harness.database.queue]) }
        await restore(harness)
        await harness.service.playByEpisode(harness.service.queue.first!)
        harness.engine.emit(.loadingChanged(false))
        harness.engine.emit(.playingChanged(true))
        let service = harness.service

        let notified = await notifies({
            _ = service.isPlaying
            _ = service.isLoading
            _ = service.playbackError
        }) {
            // The engine echoes the optimistic state; resume clears an
            // error that is already nil.
            harness.engine.emit(.playingChanged(true))
            harness.engine.emit(.bufferingChanged(false))
            await service.play()
        }
        #expect(!notified)
    }
}

private final class DelayedAudio: URLProtocol, @unchecked Sendable {
    static let requests = L2ContractTests.Locked<[DelayedAudio]>([])
    static let mp3 = L2ContractTests.Locked<Data?>(nil)
    static let body = Data((0..<400_000).map { UInt8(truncatingIfNeeded: $0 * 37) })
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let mp3 = Self.mp3.with { $0 }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "audio/mpeg",
                           "Content-Length": String((mp3 ?? Self.body).count)])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: mp3?.prefix(650_000) ?? Self.body.prefix(150_000))
        Self.requests.with { $0.append(self) }
    }
    override func stopLoading() {}
    func finish(truncate: Bool = false) {
        if !truncate { client?.urlProtocol(self, didLoad: Self.mp3.with { $0?.dropFirst(650_000) } ?? Self.body.dropFirst(150_000)) }
        client?.urlProtocolDidFinishLoading(self)
    }
}

private final class ByteProbe: @unchecked Sendable {
    let result = L2ContractTests.Locked((bytes: Data(), finished: 0, failed: false))
    func start(_ loader: ProgressiveResourceLoader, at offset: Int64, count: Int? = nil) {
        loader.queue.sync {
            loader.enqueue(.init(info: { uti, length, _ in
                #expect(uti == "public.mp3")
                #expect(length == 400_000)
            }, offset: offset, length: count, current: { self.result.with { offset + Int64($0.bytes.count) } },
            respond: { chunk in self.result.with { $0.bytes.append(chunk) } },
            finish: { error in self.result.with { $0.finished += 1; $0.failed = error != nil } }), id: ObjectIdentifier(self))
        }
    }
}

extension PlaybackStateMachineTests {
    @Test(arguments: ["play", "manualFirst", "manualAfter", "truncated", "fallback", "switch"])
    func sharedStream(_ scenario: String) async throws {
        DelayedAudio.requests.with { $0.removeAll() }
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let meta = try await CacheMetaDatabase.openWritable(at: dir.appending(path: "cache.db"))
        let cache = EpisodeCacheStore(meta: meta, directory: dir.appending(path: "audio"), maxObjects: { 10 },
                                      protocolClasses: [DelayedAudio.self])
        let harness = try await makeHarness(cacheOverride: cache)
        defer {
            SandboxCleanup.remove(dir, closing: [meta.queue])
            SandboxCleanup.remove(harness.databaseURL.deletingLastPathComponent(), closing: [harness.database.queue])
            DelayedAudio.requests.with { $0.removeAll() }
        }
        await restore(harness)
        let service = harness.service, engine = harness.engine
        let first = try #require(service.queue.first)
        let second = try #require(service.queue.dropFirst().first)
        let url = try #require(first.enclosureUrl)
        var manual: Task<URL, Error>?
        if scenario == "manualFirst" { manual = await cache.startDownload(url: url) }
        await service.playByEpisode(first)
        let session = try #require(service.mediaSession)
        let handle = try #require(engine.streams.first)
        #expect(session.sourceKind == .progressive(producerID: handle.id))
        #expect(session.file == nil)
        engine.emit(.loadingChanged(false))
        engine.emit(.positionTick(positionMilliseconds: 124_567, bufferedMilliseconds: 0, durationMilliseconds: 300_000))
        #expect(service.positionData.positionMilliseconds == 124_567)
        await waitUntil { (service.cacheStates[url] ?? 0) > 0 }
        #expect(service.cacheStates[url] == 0.375)
        let transfer = try #require(DelayedAudio.requests.with { $0.first })
        #expect(transfer.request.httpMethod == "GET")
        #expect(transfer.request.value(forHTTPHeaderField: "Range") == nil)
        #expect(transfer.request.value(forHTTPHeaderField: "Accept-Encoding") == "identity")
        let loader = ProgressiveResourceLoader(handle: handle) { _ in }
        let future = ByteProbe(), probe = ByteProbe(), rest = ByteProbe(), cancelled = ByteProbe()
        future.start(loader, at: 327_777, count: 512)
        cancelled.start(loader, at: 280_000)
        loader.queue.sync { loader.cancel(id: ObjectIdentifier(cancelled)) }
        rest.start(loader, at: 777)
        probe.start(loader, at: 0, count: 2)
        await waitUntil { probe.result.with { $0.finished == 1 } }
        #expect(probe.result.with { $0.bytes } == DelayedAudio.body.prefix(2))
        #expect(rest.result.with { $0.bytes == DelayedAudio.body[777..<150_000] && $0.finished == 0 })
        #expect(future.result.with { $0.finished == 0 && $0.bytes.isEmpty })
        let plays = engine.playCount, pauses = engine.pauseCount
        if scenario == "manualAfter" || scenario == "fallback" {
            let replay = L2ContractTests.Locked<Double?>(nil)
            manual = await cache.startDownload(url: url) { value in replay.with { $0 = value } }
            await waitUntil { replay.with { $0 != nil } }
            #expect(replay.with { $0 } == 0.375)
            if scenario == "fallback" {
                service.pause()
                engine.emit(.failed("decoder"))
                await waitUntil { service.mediaSession?.sourceKind == .remote }
                #expect(engine.playCount == plays)
            } else { await service.setByEpisode(second) }
        }
        if scenario == "switch" {
            await service.setByEpisode(second)
            await service.setByEpisode(first)
            #expect(service.mediaSession?.id != session.id)
            await #expect(throws: (any Error).self) { try await handle.awaitCommit() }
            #expect(service.mediaSession?.file == nil)
            await cache.selectPlayback(url: nil)
            return
        }
        transfer.finish(truncate: scenario == "truncated")
        await waitUntil { future.result.with { $0.finished == 1 } }
        #expect(DelayedAudio.requests.with { $0.filter { $0.request.url?.absoluteString == url }.count } == 1)
        #expect(cancelled.result.with { $0.finished == 0 && $0.bytes.isEmpty })
        if scenario == "truncated" {
            await #expect(throws: (any Error).self) { try await handle.awaitCommit() }
            let late = ByteProbe()
            late.start(loader, at: 0, count: 2)
            await waitUntil { late.result.with { $0.finished == 1 } }
            #expect(late.result.with { $0.failed })
            #expect(future.result.with { $0.failed })
            #expect(rest.result.with { $0.failed })
            await waitUntil { service.cacheStates[url] == nil }
            #expect(service.cacheStates[url] == nil)
            #expect(await cache.cachedFile(for: url) == nil)
            return
        }
        let file = try await handle.awaitCommit()
        if let manual { #expect(try await manual.value == file.url) }
        #expect(future.result.with { $0.bytes == DelayedAudio.body[327_777..<328_289] })
        await waitUntil { rest.result.with { $0.finished == 1 } }
        #expect(rest.result.with { $0.bytes == DelayedAudio.body.dropFirst(777) && $0.finished == 1 })
        #expect(try Data(contentsOf: file.url) == DelayedAudio.body)
        await waitUntil { service.cacheStates[url] == 1 }
        if scenario == "manualAfter" || scenario == "fallback" {
            #expect(service.mediaSession?.file == nil)
            await cache.selectPlayback(url: nil)
        } else {
            #expect(service.mediaSession?.id == session.id)
            #expect(service.mediaSession?.file == file)
            #expect(engine.streams.count == 1 && engine.loads.isEmpty)
            #expect(engine.playCount == plays && engine.pauseCount == pauses)
            engine.emit(.failed("decoder"))
            await waitUntil { service.mediaSession?.sourceKind == .remote }
            #expect(service.mediaSession?.sourceKind == .remote)
            #expect(service.mediaSession?.file == nil)
            engine.emit(.failed("remote"))
            await service.flushStoreWrites()
            #expect(engine.loads.count == 1 && engine.streams.count == 1)
            #expect(await cache.cachedAudioFile(for: url) == file)
        }
        await cache.remove(url: url)
        let backwards = ByteProbe()
        backwards.start(loader, at: 99, count: 1234)
        await waitUntil { backwards.result.with { $0.finished == 1 } }
        #expect(backwards.result.with { $0.bytes == DelayedAudio.body[99..<1333] && $0.finished == 1 })
    }
}

extension PlaybackStateMachineTests {
    @Test func playerAdvancesBeforeEOF() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let meta = try await CacheMetaDatabase.openWritable(at: dir.appending(path: "cache.db"))
        let cache = EpisodeCacheStore(meta: meta, directory: dir.appending(path: "audio"), maxObjects: { 10 },
                                      protocolClasses: [DelayedAudio.self])
        let engine = AVPlayerEngine()
        defer {
            engine.unload()
            DelayedAudio.mp3.with { $0 = nil }
            DelayedAudio.requests.with { $0.removeAll() }
            SandboxCleanup.remove(dir, closing: [meta.queue])
        }
        // MPEG-1 Layer III, 128 kbps at 44.1 kHz, silent granules.
        let frame = Data([0xff, 0xfb, 0x90, 0x00]) + Data(repeating: 0, count: 413)
        var body = Data()
        for _ in 0..<8000 { body.append(frame) }
        DelayedAudio.mp3.with { $0 = body }
        let url = "https://stream.invalid/audio.mp3"
        await cache.selectPlayback(url: url)
        guard case let .progressive(handle) = await cache.playbackSource(for: url) else {
            Issue.record("Expected streaming playback")
            return
        }
        var failure: String?
        engine.events = { if case .failed(let message) = $0 { failure = message } }
        engine.load(progressive: handle, initialPositionMilliseconds: 0)
        engine.playImmediately()
        await waitUntil { engine.positionMilliseconds > 50 || failure != nil }
        #expect(failure == nil)
        #expect(engine.positionMilliseconds > 50)
        #expect(await cache.cachedFile(for: url) == nil)
        let transfer = try #require(DelayedAudio.requests.with { $0.first })
        transfer.finish()
        let committed = try await handle.awaitCommit()
        #expect(try Data(contentsOf: committed.url) == body)
        let item = try #require(engine.currentItemForTesting)
        engine.seek(toMilliseconds: 150_000)
        await waitUntil { item.currentTime().seconds >= 149.5 && engine.positionMilliseconds > 150_050 }
        #expect((149.5...155).contains(item.currentTime().seconds))
        #expect(engine.currentItemForTesting === item && failure == nil)
        #expect(DelayedAudio.requests.with { $0.count } == 1)
    }
}

extension PlaybackStateMachineTests {
    @Test func commitBetweenMissAndReservation() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let meta = try await CacheMetaDatabase.openWritable(at: dir.appending(path: "cache.db"))
        let cache = EpisodeCacheStore(meta: meta, directory: dir.appending(path: "audio"), maxObjects: { 10 },
                                      protocolClasses: [DelayedAudio.self])
        defer {
            DelayedAudio.requests.with { $0.removeAll() }
            SandboxCleanup.remove(dir, closing: [meta.queue])
        }
        let url = "https://stream.invalid/race.mp3"
        await cache.selectPlayback(url: url)
        let transfer = await cache.startDownload(url: url)
        await waitUntil { DelayedAudio.requests.with { !$0.isEmpty } }
        #expect(await cache.cachedAudioFile(for: url) == nil)
        let response = try #require(DelayedAudio.requests.with { $0.first })
        response.finish()
        let file = try await transfer.value
        // Resume the lookup only after the old generation has committed and released its slot.
        let remote = try #require(URL(string: url))
        guard case let .progressive(handle) = await cache.reservePlaybackAfterMiss(url: url, remote: remote) else {
            Issue.record("Missing playback handle")
            return
        }
        #expect(try await handle.awaitCommit().url == file)
        let loader = ProgressiveResourceLoader(handle: handle) { _ in Issue.record("Failed to adopt file") }
        let late = ByteProbe()
        late.start(loader, at: 0)
        await waitUntil { late.result.with { $0.finished == 1 } }
        #expect(late.result.with { !$0.failed && $0.finished == 1 && $0.bytes == DelayedAudio.body })
        #expect(DelayedAudio.requests.with { $0.count } == 1)
    }

    @Test func largeSeekYieldsToCancellation() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appending(path: "long.mp3")
        let body = Data(repeating: 42, count: 8 * 1024 * 1024)
        try body.write(to: file)
        let handle = ProgressiveAudioHandle(url: file, directory: dir)
        try handle.adopt(file, expectedLength: Int64(body.count))
        let loader = ProgressiveResourceLoader(handle: handle) { _ in Issue.record("Unexpected failure") }
        let large = ByteProbe(), small = ByteProbe()
        loader.queue.sync {
            loader.enqueue(.init(info: { _, _, _ in }, offset: 0, length: nil,
                current: { large.result.with { Int64($0.bytes.count) } }, respond: { bytes in
                    let first = large.result.with { state in
                        state.bytes.append(bytes)
                        return state.bytes.count == bytes.count
                    }
                    if first { loader.queue.async { loader.cancel(id: ObjectIdentifier(large)) } }
                }, finish: { _ in large.result.with { $0.finished += 1 } }), id: ObjectIdentifier(large))
            loader.enqueue(.init(info: { _, _, _ in }, offset: 0, length: 2,
                current: { small.result.with { Int64($0.bytes.count) } },
                respond: { bytes in small.result.with { $0.bytes.append(bytes) } },
                finish: { _ in small.result.with { $0.finished += 1 } }), id: ObjectIdentifier(small))
        }
        await waitUntil { small.result.with { $0.finished == 1 } && large.result.with { !$0.bytes.isEmpty } }
        loader.queue.sync {}
        #expect(small.result.with { $0.bytes == body.prefix(2) && $0.finished == 1 })
        #expect(large.result.with { (1...524_288).contains($0.bytes.count) && $0.finished == 0 })
    }
}
