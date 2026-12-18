import Foundation
import Testing
import UIKit
@testable import AnycastKit
@testable import Anycast

/// Guarded audio-alignment replay for kept moments.
@MainActor
struct MomentPlaybackTests {

    nonisolated private static func waitForSignal(_ semaphore: DispatchSemaphore) -> Bool {
        semaphore.wait(timeout: .now() + 3) == .success
    }

    @MainActor
    private final class Engine: PlaybackEngine {
        var events: (@MainActor (PlaybackEngineEvent) -> Void)?
        var hasItem = false
        var rate: Float = 1
        var positionMilliseconds: Int64 = 0
        var durationMilliseconds: Int64? = 41_000
        var bufferedMilliseconds: Int64 = 41_000
        func load(url: URL, initialPositionMilliseconds: Int64) {
            hasItem = true
            positionMilliseconds = initialPositionMilliseconds
            events?(.loadingChanged(false))
        }
        func playImmediately() { events?(.playingChanged(true)) }
        func pause() { events?(.playingChanged(false)) }
        func unload() { hasItem = false }
        func seek(toMilliseconds: Int64) { positionMilliseconds = toMilliseconds }
        func setDesiredSpeed(_ speed: Float) { rate = speed }
    }

    private actor Cache: EpisodeCaching {
        let local: URL?
        init(local: URL?) { self.local = local }
        func cachedFile(for url: String) async -> URL? { local }
        func startDownload(url: String, onProgress: @escaping @Sendable (Double?) -> Void) async -> Task<URL, Error> {
            Task { throw URLError(.unsupportedURL) }
        }
        func remove(url: String) async {}
    }

    private actor DelayedCache: EpisodeCaching {
        let local: URL?
        private var delayEnabled = false
        private var waiters: [CheckedContinuation<Void, Never>] = []
        private let startedContinuation: AsyncStream<Void>.Continuation
        nonisolated let started: AsyncStream<Void>

        init(local: URL?) {
            self.local = local
            let (stream, continuation) = AsyncStream<Void>.makeStream()
            self.started = stream
            self.startedContinuation = continuation
        }

        func setDelayed(_ enabled: Bool) { delayEnabled = enabled }

        func releaseGate() {
            let pending = waiters
            waiters.removeAll()
            for waiter in pending { waiter.resume() }
        }

        func cachedFile(for url: String) async -> URL? {
            if delayEnabled {
                startedContinuation.yield(())
                await withCheckedContinuation { continuation in
                    waiters.append(continuation)
                }
            }
            return local
        }

        func startDownload(url: String, onProgress: @escaping @Sendable (Double?) -> Void) async -> Task<URL, Error> {
            Task { throw URLError(.unsupportedURL) }
        }
        func remove(url: String) async {}
    }

    private nonisolated final class SilentSession: AudioSessionController.Backend, @unchecked Sendable {
        func setCategoryPlayback() throws {}
        func activate() async throws {}
        func deactivate(notifyOthers: Bool) async throws {}
        func setInterruptionHandler(_ handler: @escaping @Sendable (AudioSessionController.Interruption) -> Void) {}
        func setRouteChangeHandler(_ handler: @escaping @Sendable (AudioSessionController.RouteChange) -> Void) {}
    }

    private struct Fixture {
        let context: UIContext
        let database: AppDatabase
        let directory: URL
        let engine: Engine
        let enclosure: String
        let delayedCache: DelayedCache?

        func cleanUp() {
            try? database.queue.close()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func makeFixture(
        cached: Bool,
        useDelayedCache: Bool = false,
        apiOverride: APIClient? = nil
    ) async throws -> Fixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("moment-playback-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try await AppDatabase.openAt(
            directory.appendingPathComponent("anycast.db"), localeIdentifier: "en_US"
        )
        let localURL = directory.appendingPathComponent("cached-audio.mp3")
        if cached {
            try Data(repeating: 7, count: 4_096).write(to: localURL)
        }
        let paths = ApplicationPaths(
            documents: directory, applicationSupport: directory,
            temporary: directory, caches: directory
        )
        let settings = AppSettings.defaults(localeIdentifier: "en_US")
        let engine = Engine()
        let delayedCache = useDelayedCache ? DelayedCache(local: cached ? localURL : nil) : nil
        let playback = PlaybackService(
            engine: engine,
            cache: delayedCache ?? Cache(local: cached ? localURL : nil),
            store: DatabasePlaybackStore(database: database),
            settings: settings,
            session: AudioSessionController(backend: SilentSession()),
            nowPlaying: NowPlayingController(artworkProvider: NowPlayingArtworkProvider(
                coverMeta: CacheMetaDatabase(queue: nil),
                coverDirectory: directory,
                fetchImage: { _ in nil }
            ))
        )
        let api = apiOverride ?? APIClient(client: HTTPClient(), tokenProvider: { nil })
        let wordStore = TranscriptWordStore(directory: paths.transcriptWordDirectory)
        let subtitleRepository = database.subtitleRepository(wordStore: wordStore)
        let subtitles = SubtitlePollController(api: api, subtitles: subtitleRepository)
        let translations = TranslationPollController(
            api: api, translations: database.translationRepository(), subtitles: subtitleRepository,
            targetLanguage: { "en" }, subtitleStatuses: { [:] }
        )
        let context = UIContext(
            database: database,
            api: api,
            paths: paths,
            playback: playback,
            cacheStore: EpisodeCacheStore(
                meta: CacheMetaDatabase(queue: nil), directory: directory, maxObjects: { 10 }
            ),
            sleepTimer: SleepTimerController(),
            subtitles: subtitles,
            translations: translations,
            settingsBox: SettingsBox(settings),
            auth: AuthController(),
            purchases: RevenueCatController()
        )
        let enclosure = "https://example.test/moment-episode.mp3"
        return Fixture(
            context: context, database: database, directory: directory,
            engine: engine, enclosure: enclosure, delayedCache: delayedCache
        )
    }

    @Test("Moment replay maps transcript start once when cached audio and alignment match")
    func mappedReplay() async throws {
        let fixture = try await makeFixture(cached: true)
        defer { fixture.cleanUp() }
        let revision = String(repeating: "a", count: 64)
        let descriptor = V2AudioAlignmentDescriptor(
            version: 1,
            algorithm: SubbandFingerprint.algorithm,
            transcriptRevision: revision,
            sha256: String(repeating: "b", count: 64),
            byteLength: 1_024
        )
        let payload = V2TranscriptPayload(
            detectedLanguage: "en",
            duration: 31,
            segments: [V2TranscriptSegment(start: 12, end: 17, text: "kept line")],
            transcriptRevision: revision,
            audioAlignment: descriptor
        )
        let subtitleRepository = fixture.database.subtitleRepository(
            wordStore: fixture.context.wordStore
        )
        try await subtitleRepository.saveV2Payload(payload, forEnclosureURL: fixture.enclosure)

        let localURL = fixture.directory.appendingPathComponent("cached-audio.mp3")
        let file = try #require(CachedAudioFile(url: localURL))
        let session = PlaybackService.MediaSession(
            id: UUID(),
            enclosureURL: fixture.enclosure,
            source: localURL,
            file: file,
            durationMilliseconds: 41_000
        )
        let request = try #require(AudioAlignmentStore.Request(
            enclosure: fixture.enclosure, payload: payload, session: session
        ))
        let map = AudioTimeMap(spans: [
            .init(transcriptStartMs: 0, transcriptEndMs: 10_000, localStartMs: 5_000, localEndMs: 15_000),
            .init(transcriptStartMs: 10_000, transcriptEndMs: 30_000, localStartMs: 17_000, localEndMs: 37_000),
        ], localDurationMs: 41_000)
        #expect(map.transcriptToLocal(12_000) == 19_000)
        await AudioAlignmentStore.shared.store(map, for: request)

        let kept = Moment(
            enclosureURL: fixture.enclosure,
            episodeTitle: "Episode",
            showTitle: "Show",
            startMilliseconds: 12_000,
            endMilliseconds: 17_000,
            text: "kept line"
        )
        let moments = fixture.database.momentRepository()
        try await moments.add(kept, ownerScope: "")
        await MomentPlayback.play(kept, context: fixture.context)

        #expect(fixture.engine.positionMilliseconds == 19_000,
                "transcript start mapped to the local audio timeline")
        #expect(fixture.engine.positionMilliseconds != 12_000)
        #expect(kept.startMilliseconds == 12_000, "canonical transcript start is untouched")
        let stored = try #require(try await moments.fetch(ownerScope: "", id: kept.canonicalID))
        #expect(stored.startMilliseconds == 12_000)
        #expect(stored.endMilliseconds == 17_000)
        await fixture.context.playback.flushStoreWrites()
    }

    @Test("Moment replay falls back to the raw transcript start without a cached audio file")
    func rawFallback() async throws {
        let fixture = try await makeFixture(cached: false)
        defer { fixture.cleanUp() }
        let revision = String(repeating: "c", count: 64)
        let descriptor = V2AudioAlignmentDescriptor(
            version: 1,
            algorithm: SubbandFingerprint.algorithm,
            transcriptRevision: revision,
            sha256: String(repeating: "d", count: 64),
            byteLength: 1_024
        )
        let payload = V2TranscriptPayload(
            detectedLanguage: "en",
            duration: 31,
            segments: [V2TranscriptSegment(start: 12, end: 17, text: "kept line")],
            transcriptRevision: revision,
            audioAlignment: descriptor
        )
        try await fixture.database.subtitleRepository(wordStore: fixture.context.wordStore)
            .saveV2Payload(payload, forEnclosureURL: fixture.enclosure)

        let kept = Moment(
            enclosureURL: fixture.enclosure,
            episodeTitle: "Episode",
            showTitle: "Show",
            startMilliseconds: 12_000,
            text: "kept line"
        )
        await MomentPlayback.play(kept, context: fixture.context)
        #expect(fixture.engine.positionMilliseconds == 12_000,
                "no cached file means no alignment mapping")
        await fixture.context.playback.flushStoreWrites()
    }

    private func mappedSetup(
        fixture: Fixture,
        map: AudioTimeMap
    ) async throws -> Moment {
        let revision = String(repeating: "a", count: 64)
        let descriptor = V2AudioAlignmentDescriptor(
            version: 1, algorithm: SubbandFingerprint.algorithm,
            transcriptRevision: revision, sha256: String(repeating: "b", count: 64),
            byteLength: 1_024
        )
        let payload = V2TranscriptPayload(
            detectedLanguage: "en", duration: 31,
            segments: [V2TranscriptSegment(start: 12, end: 17, text: "kept line")],
            transcriptRevision: revision, audioAlignment: descriptor
        )
        let subtitleRepository = fixture.database.subtitleRepository(
            wordStore: fixture.context.wordStore
        )
        try await subtitleRepository.saveV2Payload(payload, forEnclosureURL: fixture.enclosure)
        let localURL = fixture.directory.appendingPathComponent("cached-audio.mp3")
        let file = try #require(CachedAudioFile(url: localURL))
        let session = PlaybackService.MediaSession(
            id: UUID(), enclosureURL: fixture.enclosure, source: localURL,
            file: file, durationMilliseconds: 41_000
        )
        let request = try #require(AudioAlignmentStore.Request(
            enclosure: fixture.enclosure, payload: payload, session: session
        ))
        await AudioAlignmentStore.shared.store(map, for: request)
        return Moment(
            enclosureURL: fixture.enclosure, episodeTitle: "Episode", showTitle: "Show",
            startMilliseconds: 12_000, endMilliseconds: 17_000, text: "kept line"
        )
    }

    private func mappedTimeMap() -> AudioTimeMap {
        AudioTimeMap(spans: [
            .init(transcriptStartMs: 0, transcriptEndMs: 10_000, localStartMs: 5_000, localEndMs: 15_000),
            .init(transcriptStartMs: 10_000, transcriptEndMs: 30_000, localStartMs: 17_000, localEndMs: 37_000),
        ], localDurationMs: 41_000)
    }

    @Test("Manual seek during a delayed alignment await cancels the mapped refinement")
    func manualSeekDuringDelayedAlignmentFetch() async throws {
        let fixture = try await makeFixture(cached: true)
        defer { fixture.cleanUp() }
        let kept = try await mappedSetup(fixture: fixture, map: mappedTimeMap())
        // Start with the moment episode active so the current-episode replay
        // path runs the raw seek and enters the blocked transcript fetch.
        var episode = PlaylistEpisodeRow(
            title: "Episode", enclosureUrl: fixture.enclosure, playlistId: 1
        )
        episode.playedDuration = 12_000
        await fixture.context.playback.setByEpisode(episode)
        await fixture.context.playback.flushStoreWrites()
        await fixture.context.playback.seek(1)
        #expect(fixture.engine.positionMilliseconds == 1)

        let writeStarted = DispatchSemaphore(value: 0)
        let releaseWrite = DispatchSemaphore(value: 0)
        let blocker = Task.detached { [database = fixture.database] in
            try? await database.queue.write { _ in
                writeStarted.signal()
                _ = MomentPlaybackTests.waitForSignal(releaseWrite)
            }
        }
        let started = await Task.detached {
            MomentPlaybackTests.waitForSignal(writeStarted)
        }.value
        #expect(started)

        let playTask = Task { await MomentPlayback.play(kept, context: fixture.context) }
        // Wait until the raw seek (12000) has landed and the refinement is
        // queued on the blocked database read.
        var sawRawSeek = false
        for _ in 0..<100 {
            if fixture.engine.positionMilliseconds == 12_000 {
                sawRawSeek = true
                break
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(sawRawSeek)
        await fixture.context.playback.seek(50_000)
        #expect(fixture.engine.positionMilliseconds == 50_000)
        releaseWrite.signal()
        await blocker.value
        await playTask.value

        #expect(fixture.engine.positionMilliseconds == 50_000,
                "manual seek during await cancels mapped refinement")
        await fixture.context.playback.flushStoreWrites()
    }

    @Test("Manual seek during delayed playByEpisode cache lookup cancels alignment refinement")
    func manualSeekDuringDelayedPlayLookup() async throws {
        let fixture = try await makeFixture(cached: true, useDelayedCache: true)
        defer { fixture.cleanUp() }
        let delayed = try #require(fixture.delayedCache)
        let kept = try await mappedSetup(fixture: fixture, map: mappedTimeMap())

        // Establish a current episode/engine item first with delay disabled.
        let initial = PlaylistEpisodeRow(
            title: "Initial", enclosureUrl: "https://example.test/initial.mp3", playlistId: 1
        )
        await fixture.context.playback.setByEpisode(initial)
        #expect(fixture.engine.hasItem)
        await delayed.setDelayed(true)

        var iterator = delayed.started.makeAsyncIterator()
        let playTask = Task { await MomentPlayback.play(kept, context: fixture.context) }
        _ = await iterator.next()
        let manualSeek = Task { await fixture.context.playback.seek(50_000) }
        try await Task.sleep(for: .milliseconds(40))
        await delayed.releaseGate()
        await manualSeek.value
        await playTask.value

        #expect(fixture.engine.positionMilliseconds == 50_000,
                "manual seek during playByEpisode lookup cancels mapped refinement")
        #expect(fixture.engine.positionMilliseconds != 19_000)
        await fixture.context.playback.flushStoreWrites()
    }
}
