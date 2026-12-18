import AVFoundation
import CryptoKit
@testable import AnycastKit
import Testing
import UIKit
@testable import Anycast

@MainActor
struct LyricGapMarkerTests {
    @Test func gapsPreserveCanonicalLines() {
        let map = AudioTimeMap(spans: [
            .init(transcriptStartMs: 0, transcriptEndMs: 5000, localStartMs: 3000, localEndMs: 8000),
            .init(transcriptStartMs: 5000, transcriptEndMs: 9000, localStartMs: 12000, localEndMs: 16000)
        ], localDurationMs: 20000)
        let base = [LyricLine(startMilliseconds: 0, text: "first", translation: nil),
                    LyricLine(startMilliseconds: 5500, text: "", translation: nil),
                    LyricLine(startMilliseconds: 6000, text: "second", translation: nil)]
        let lines = LyricDocument.insertingUntranscribedGaps(into: base, timeMap: map)
        #expect(lines.map(\.text) == ["···", "first", "", "···", "second", "···"])
        #expect(lines.filter { !$0.isUntranscribedGap } == base)
        #expect(LyricDocument.plainText(lines: lines) == LyricDocument.plainText(lines: base))
        #expect(LyricDocument.targetLineIndex(lines: lines, targetMilliseconds: 0) == 1)
        var find = TranscriptFindState()
        find.update(lines: lines, query: "···", display: TranscriptDisplayPreferences())
        #expect(find.matches.isEmpty)
        let view = LyricsView()
        view.updateDocument(lines: lines)
        view.setProgress(mapping: .untranscribedGap(gapIndex: 1))
        #expect(view.activeIndex == 3)
        #expect(view.activeLineText == nil)
        view.setProgress(mapping: .transcript(milliseconds: 5010))
        #expect(view.activeLineText == "first")
        var tapped = false
        view.onTapLine = { _ in tapped = true }
        let collection = UICollectionView(frame: .zero, collectionViewLayout: UICollectionViewFlowLayout())
        view.collectionView(collection, didSelectItemAt: IndexPath(item: 3, section: 0))
        #expect(!tapped)
        #expect(view.selectedIndex == nil)
    }
}

extension LyricGapMarkerTests {
    @Test func equalBoundaryAndCanonicalSelection() {
        let map = AudioTimeMap(spans: [
            .init(transcriptStartMs: 0, transcriptEndMs: 5000, localStartMs: 0, localEndMs: 5000),
            .init(transcriptStartMs: 5000, transcriptEndMs: 9000, localStartMs: 9000, localEndMs: 13000)
        ], localDurationMs: 13000)
        let base = [LyricLine(startMilliseconds: 0, text: "line one", translation: nil),
                    LyricLine(startMilliseconds: 5000, text: "", translation: nil),
                    LyricLine(startMilliseconds: 5000, text: "line two", translation: nil)]
        let lines = LyricDocument.insertingUntranscribedGaps(into: base, timeMap: map)
        #expect(lines.map { $0.text } == ["line one", "", "···", "line two"])
        var find = TranscriptFindState()
        find.update(lines: base, query: "line", display: TranscriptDisplayPreferences(), preferredLineIndex: 2)
        find.update(lines: lines, query: "line", display: TranscriptDisplayPreferences())
        #expect(find.selectedLineIndex == 3)
        let view = LyricsView()
        let window = LyricsViewScrollTests.mount(view)
        defer { window.isHidden = true }
        view.updateDocument(lines: base)
        view.select(2)
        view.updateDocument(lines: lines)
        #expect(view.selectedIndex == 3)
        view.select(2)
        #expect(view.selectedIndex == 3)
        view.jump(to: .untranscribedGap(gapIndex: 0))
        view.setProgress(positionMilliseconds: 0)
        #expect(view.activeIndex == 2)
        view.updateDocument(lines: base)
        #expect(view.selectedIndex == 2)
    }

    @Test func serverOnlyAdsAreHiddenWhileKeepingBoundarySpeechAndSelection() {
        let map = AudioTimeMap(spans: [
            .init(transcriptStartMs: 30_250, transcriptEndMs: 100_000, localStartMs: 59_750, localEndMs: 129_500),
            .init(transcriptStartMs: 101_500, transcriptEndMs: 150_000, localStartMs: 160_000, localEndMs: 208_500),
            .init(transcriptStartMs: 185_000, transcriptEndMs: 240_000, localStartMs: 209_000, localEndMs: 264_000),
        ], localDurationMs: 264_000)
        let base = [
            LyricLine(startMilliseconds: 100, endMilliseconds: 4_200, text: "Server preroll ad", translation: nil),
            LyricLine(startMilliseconds: 4_200, text: "", translation: nil),
            LyricLine(startMilliseconds: 29_100, endMilliseconds: 29_600, text: "See terms.", translation: nil),
            LyricLine(startMilliseconds: 30_100, endMilliseconds: 31_600, text: "Show intro line", translation: nil),
            LyricLine(startMilliseconds: 100_500, endMilliseconds: 101_200, text: "Short seam kept", translation: nil),
            LyricLine(startMilliseconds: 110_000, endMilliseconds: 115_000, text: "Main topic line", translation: nil),
            LyricLine(startMilliseconds: 155_000, endMilliseconds: 180_000, text: "Server midroll ad", translation: nil),
            LyricLine(startMilliseconds: 185_200, endMilliseconds: 190_000, text: "Closing topic line", translation: nil),
            LyricLine(startMilliseconds: 245_000, endMilliseconds: 270_000, text: "Server postroll ad", translation: nil),
        ]
        let lines = LyricDocument.insertingUntranscribedGaps(into: base, timeMap: map)
        #expect(lines.map(\.text) == [
            "···",
            "Show intro line",
            "···",
            "Short seam kept",
            "Main topic line",
            "Closing topic line",
        ])

        var find = TranscriptFindState()
        find.update(lines: base, query: "line", display: TranscriptDisplayPreferences(), preferredLineIndex: 5)
        #expect(find.selectedLineIndex == 5)
        find.update(lines: lines, query: "line", display: TranscriptDisplayPreferences())
        #expect(find.selectedLineIndex == 4)

        let view = LyricsView()
        let window = LyricsViewScrollTests.mount(view)
        defer { window.isHidden = true }
        view.updateDocument(lines: base)
        view.select(5)
        view.updateDocument(lines: lines)
        #expect(view.selectedIndex == 4)
    }
}

#if DEBUG
extension LyricGapMarkerTests {
    nonisolated private final class AlignmentHTTP: URLProtocol, @unchecked Sendable {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var waiting: [AlignmentHTTP] = []
        static var pending: Int { lock.withLock { waiting.count } }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            guard request.url?.query?.contains("fields=alignment") == true else {
                client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
                return
            }
            Self.lock.withLock { Self.waiting.append(self) }
        }
        override func stopLoading() {
            Self.lock.withLock { Self.waiting.removeAll { $0 === self } }
        }
        static func respond(_ body: Data) {
            let requests = lock.withLock {
                defer { waiting.removeAll() }
                return waiting
            }
            for item in requests {
                let response = HTTPURLResponse(url: item.request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                item.client?.urlProtocol(item, didReceive: response, cacheStoragePolicy: .notAllowed)
                item.client?.urlProtocol(item, didLoad: body)
                item.client?.urlProtocolDidFinishLoading(item)
            }
        }
    }

    private func waitFor(sourceLocation: SourceLocation = #_sourceLocation, _ condition: () -> Bool) async throws {
        // Allow headroom for `.utility`-priority PCM subband extraction on loaded CI runners.
        let deadline = ContinuousClock.now + .seconds(20)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        try #require(condition(), sourceLocation: sourceLocation)
    }

    private func undoButton(_ view: UIView) -> UIButton? {
        if let button = view as? UIButton, button.accessibilityLabel == "Undo" { return button }
        for child in view.subviews {
            if let button = undoButton(child) { return button }
        }
        return nil
    }

    @Test func alignedPageSeeksKeepsAndSwitchesEpisodes() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 41000 * 16))
        buffer.frameLength = buffer.frameCapacity
        let samples = try #require(buffer.floatChannelData?[0])
        var state: UInt32 = 17
        for index in 0..<Int(buffer.frameLength) {
            state = state &* 1664525 &+ 1013904223
            samples[index] = Float(state) / Float(UInt32.max) - 0.5
        }
        let local = directory.appending(path: "playback.wav")
        try AVAudioFile(forWriting: local, settings: format.settings).write(from: buffer)
        let words = try AudioSubbandExtractor.extractSlice(fileURL: local, startSeconds: 10, durationSeconds: 31).words
        let revision = String(repeating: "c", count: 64)
        let sidecar = V2AudioAlignmentPayload(version: 1, algorithm: "pcm-subband-32-v1", transcriptRevision: revision,
            sampleRate: 16000, windowSamples: 16384, hopSamples: 4000, frameCount: words.count,
            framesBase64: words.withUnsafeBytes { Data($0).base64EncodedString() })
        let body = try JSONEncoder().encode(sidecar)
        let descriptor = V2AudioAlignmentDescriptor(version: 1, algorithm: sidecar.algorithm, transcriptRevision: revision,
            sha256: SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined(), byteLength: body.count)
        let engine = Engine()
        let memoryURL = try #require(URL(string: "file::memory:"))
        #expect(memoryURL.path == ":memory:")
        let database = try await AppDatabase.openAt(memoryURL, localeIdentifier: "en_US")
        let paths = ApplicationPaths(documents: directory, applicationSupport: directory,
                                     temporary: directory, caches: directory)
        let settings = AppSettings.defaults(localeIdentifier: "en_US")
        let api = APIClient(client: HTTPClient(protocolClasses: [AlignmentHTTP.self]), tokenProvider: { "listener" })
        let cache = EpisodeCacheStore(meta: CacheMetaDatabase(queue: nil), directory: directory, maxObjects: { 10 })
        let playback = PlaybackService(
            engine: engine, cache: CachedAudio(local: local), store: DatabasePlaybackStore(database: database),
            settings: settings, session: AudioSessionController(backend: SilentSession()),
            nowPlaying: NowPlayingController(artworkProvider: NowPlayingArtworkProvider(
                coverMeta: CacheMetaDatabase(queue: nil), coverDirectory: directory, fetchImage: { _ in nil }
            ))
        )
        let subtitles = SubtitlePollController(api: api, subtitles: database.subtitleRepository())
        let context = UIContext(
            database: database, api: api, paths: paths, playback: playback, cacheStore: cache,
            sleepTimer: SleepTimerController(), subtitles: subtitles,
            translations: TranslationPollController(
                api: api, translations: database.translationRepository(), subtitles: database.subtitleRepository(),
                targetLanguage: { "en" }, subtitleStatuses: { [:] }
            ),
            settingsBox: SettingsBox(settings), auth: AuthController(), purchases: RevenueCatController()
        )
        let repository = database.subtitleRepository(wordStore: context.wordStore)
        let enclosure = "https://example.invalid/" + UUID().uuidString
        func episode(_ suffix: String) -> PlaylistEpisodeRow {
            PlaylistEpisodeRow(title: suffix, duration: 41000, enclosureUrl: enclosure + suffix,
                               playlistId: 1, playedDuration: 18000)
        }
        for suffix in ["first", "pending", "other"] {
            let payload = V2TranscriptPayload(detectedLanguage: "en", duration: 31,
                segments: [V2TranscriptSegment(start: 12, end: 17, text: suffix)],
                transcriptRevision: revision, audioAlignment: descriptor)
            try await repository.saveV2Payload(payload, forEnclosureURL: enclosure + suffix)
        }
        await subtitles.start()
        await playback.setByEpisode(episode("first"))
        let momentsRepository = database.momentRepository()
        let controller = SubtitlesPageViewController(
            context: context,
            momentRepository: momentsRepository,
            momentWriteQueue: MomentsWriteQueue(
                repository: momentsRepository,
                auth: context.auth,
                importGate: context.momentsImportGate
            )
        )
        let ownerScope = context.auth.currentUID ?? ""
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            AlignmentHTTP.respond(body)
        }
        try await waitFor { AlignmentHTTP.pending == 1 }
        AlignmentHTTP.respond(body)
        try await waitFor { controller.demoLines.contains { $0.isUntranscribedGap } }
        let target = try #require(controller.demoLines.firstIndex { $0.text == "first" })
        controller.demoTapLine(target)
        try await waitFor { abs(engine.positionMilliseconds - 22000) <= 500 }
        controller.toggleMoment(at: target)
        for _ in 0..<100 {
            if try await database.momentRepository().contains(
                ownerScope: ownerScope, enclosureURL: enclosure + "first", startMilliseconds: 12000
            ) { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(try await database.momentRepository().contains(
            ownerScope: ownerScope, enclosureURL: enclosure + "first", startMilliseconds: 12000
        ))
        #expect(!(try await database.momentRepository().contains(
            ownerScope: ownerScope, enclosureURL: enclosure + "first",
            startMilliseconds: Int(engine.positionMilliseconds)
        )))
        let undo = try #require(undoButton(controller.view))
        undo.sendActions(for: .touchUpInside)
        try await waitFor { engine.positionMilliseconds == 18000 }
        await playback.setByEpisode(episode("pending"))
        try await waitFor { AlignmentHTTP.pending == 1 && controller.demoLines.contains { $0.text == "pending" } }
        window.rootViewController = UIViewController()
        // Disappearing cancels the in-flight request for the same episode before any episode switch.
        try await waitFor { AlignmentHTTP.pending == 0 }
        await playback.setByEpisode(episode("other"))
        try await waitFor { controller.demoLines.contains { $0.text == "other" } }
        #expect(AlignmentHTTP.pending == 0)
        window.rootViewController = controller
        try await waitFor { AlignmentHTTP.pending == 1 }
        #expect(!controller.demoLines.contains { $0.isUntranscribedGap })
        AlignmentHTTP.respond(body)
        try await waitFor { controller.demoLines.contains { $0.isUntranscribedGap } }
        await playback.flushStoreWrites()
    }

    @MainActor
    private final class Engine: PlaybackEngine {
        var events: (@MainActor (PlaybackEngineEvent) -> Void)?
        var hasItem = false
        var rate: Float = 1
        var positionMilliseconds: Int64 = 0
        var durationMilliseconds: Int64? = 41000
        var bufferedMilliseconds: Int64 = 41000
        func load(url: URL, initialPositionMilliseconds: Int64) { hasItem = true; events?(.loadingChanged(false)) }
        func playImmediately() { events?(.playingChanged(true)) }
        func pause() { events?(.playingChanged(false)) }
        func unload() { hasItem = false }
        func seek(toMilliseconds: Int64) { positionMilliseconds = toMilliseconds }
        func setDesiredSpeed(_ speed: Float) { rate = speed }
    }

    private actor CachedAudio: EpisodeCaching {
        let local: URL
        init(local: URL) { self.local = local }
        func cachedFile(for url: String) async -> URL? { local }
        func startDownload(url: String, onProgress: @escaping @Sendable (Double?) -> Void) async -> Task<URL, Error> {
            Task { throw URLError(.unsupportedURL) }
        }
        func remove(url: String) async {}
    }

    nonisolated private final class SilentSession: AudioSessionController.Backend, @unchecked Sendable {
        func setCategoryPlayback() throws {}
        func activate() async throws {}
        func deactivate(notifyOthers: Bool) async throws {}
        func setInterruptionHandler(_ handler: @escaping @Sendable (AudioSessionController.Interruption) -> Void) {}
        func setRouteChangeHandler(_ handler: @escaping @Sendable (AudioSessionController.RouteChange) -> Void) {}
    }
}

#endif
