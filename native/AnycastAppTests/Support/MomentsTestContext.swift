import Foundation
import UIKit
import AnycastKit
@testable import Anycast

/// Fully isolated `UIContext` for Moments/screen tests: its own temporary
/// database, auth controller, resolved import gate, and shared app queue.
@MainActor
struct MomentsTestContextFixture {
    let context: UIContext
    let database: AppDatabase
    let auth: AuthController
    let gate: MomentsImportGate
    let directory: URL
    let api: APIClient

    var repository: MomentRepository { context.momentRepository }
    var writeQueue: MomentsWriteQueue { context.momentsWriteQueue }

    static func make(
        uid: String? = nil,
        momentsSync: MomentsSyncController? = nil,
        apiProvider: ((AuthController) -> APIClient)? = nil,
        listeningSyncFactory: ((AppDatabase, APIClient, AuthController) -> ListeningSyncController)? = nil
    ) async throws -> MomentsTestContextFixture {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("moments-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try await AppDatabase.openAt(
            directory.appendingPathComponent("anycast.db"), localeIdentifier: "en_US"
        )
        let paths = ApplicationPaths(
            documents: directory, applicationSupport: directory,
            temporary: directory, caches: directory
        )
        let settings = AppSettings.defaults(localeIdentifier: "en_US")
        let engine = TestPlaybackEngine()
        let playback = PlaybackService(
            engine: engine,
            cache: TestEpisodeCache(),
            store: DatabasePlaybackStore(database: database),
            settings: settings,
            session: AudioSessionController(backend: TestAudioSessionBackend()),
            nowPlaying: NowPlayingController(artworkProvider: NowPlayingArtworkProvider(
                coverMeta: CacheMetaDatabase(queue: nil),
                coverDirectory: directory,
                fetchImage: { _ in nil }
            ))
        )
        let cacheStore = EpisodeCacheStore(
            meta: CacheMetaDatabase(queue: nil), directory: directory, maxObjects: { 10 }
        )
        let defaultAPI = APIClient(client: HTTPClient(), tokenProvider: { nil })
        let wordStore = TranscriptWordStore(directory: paths.transcriptWordDirectory)
        let subtitleRepository = database.subtitleRepository(wordStore: wordStore)
        let subtitles = SubtitlePollController(api: defaultAPI, subtitles: subtitleRepository)
        let translations = TranslationPollController(
            api: defaultAPI,
            translations: database.translationRepository(),
            subtitles: subtitleRepository,
            targetLanguage: { "en" },
            subtitleStatuses: { [:] }
        )
        let auth = AuthController()
        auth.setCurrentUID(uid)
        let api = apiProvider?(auth) ?? defaultAPI
        let gate = MomentsImportGate.resolved()
        let listeningSync = listeningSyncFactory?(database, api, auth)
        let context = UIContext(
            database: database,
            api: api,
            paths: paths,
            playback: playback,
            cacheStore: cacheStore,
            sleepTimer: SleepTimerController(),
            subtitles: subtitles,
            translations: translations,
            settingsBox: SettingsBox(settings),
            auth: auth,
            purchases: RevenueCatController(),
            momentsSync: momentsSync,
            momentsImportGate: gate,
            listeningSync: listeningSync
        )
        return MomentsTestContextFixture(
            context: context, database: database, auth: auth, gate: gate,
            directory: directory, api: api
        )
    }

    func cleanUp() {
        try? database.queue.close()
        try? FileManager.default.removeItem(at: directory)
    }
}

@MainActor
private final class TestPlaybackEngine: PlaybackEngine {
    var events: (@MainActor (PlaybackEngineEvent) -> Void)?
    var hasItem = false
    var rate: Float = 1
    var positionMilliseconds: Int64 = 0
    var durationMilliseconds: Int64? = 60_000
    var bufferedMilliseconds: Int64 = 60_000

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

private actor TestEpisodeCache: EpisodeCaching {
    func cachedFile(for url: String) async -> URL? { nil }

    func startDownload(
        url: String,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async -> Task<URL, Error> {
        Task { throw URLError(.unsupportedURL) }
    }

    func remove(url: String) async {}
}

private nonisolated final class TestAudioSessionBackend: AudioSessionController.Backend, @unchecked Sendable {
    func setCategoryPlayback() throws {}
    func activate() async throws {}
    func deactivate(notifyOthers: Bool) async throws {}
    func setInterruptionHandler(_ handler: @escaping @Sendable (AudioSessionController.Interruption) -> Void) {}
    func setRouteChangeHandler(_ handler: @escaping @Sendable (AudioSessionController.RouteChange) -> Void) {}
}
