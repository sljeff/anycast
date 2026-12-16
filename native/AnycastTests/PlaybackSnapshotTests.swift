import Foundation
import Testing
import UIKit
@testable import AnycastKit

@MainActor
@Suite(.serialized)
struct PlaybackSnapshotTests {

    @MainActor
    final class Engine: PlaybackEngine {
        var events: (@MainActor (PlaybackEngineEvent) -> Void)?
        var hasItem = false
        var rate: Float = 1
        var positionMilliseconds: Int64 = 0
        var durationMilliseconds: Int64? = 120_000
        var bufferedMilliseconds: Int64 = 120_000
        func load(url: URL, initialPositionMilliseconds: Int64) {
            hasItem = true
            positionMilliseconds = initialPositionMilliseconds
            events?(.loadingChanged(false))
        }
        func playImmediately() {}
        func pause() {}
        func unload() { hasItem = false }
        func seek(toMilliseconds: Int64) { positionMilliseconds = toMilliseconds }
        func setDesiredSpeed(_ speed: Float) { rate = speed }
        func emit(_ event: PlaybackEngineEvent) { events?(event) }
    }

    actor Cache: EpisodeCaching {
        func cachedFile(for url: String) async -> URL? { nil }
        func startDownload(
            url: String, onProgress: @escaping @Sendable (Double?) -> Void
        ) async -> Task<URL, Error> {
            Task { throw URLError(.unsupportedURL) }
        }
        func remove(url: String) async {}
    }

    final class Artwork: NowPlayingController.ArtworkProviding {
        func artwork(for urlString: String?) async -> UIImage? { nil }
    }

    nonisolated final class Session: AudioSessionController.Backend, @unchecked Sendable {
        func setCategoryPlayback() throws {}
        func activate() async throws {}
        func deactivate(notifyOthers: Bool) async throws {}
        func setInterruptionHandler(_ handler: @escaping @Sendable (AudioSessionController.Interruption) -> Void) {}
        func setRouteChangeHandler(_ handler: @escaping @Sendable (AudioSessionController.RouteChange) -> Void) {}
    }

    @Test("Snapshots are ordered and episodeChanged fires synchronously before currentEpisode is mutated")
    func orderedSnapshotsBeforeMutation() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("playback-snapshot-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try await AppDatabase.openAt(
            directory.appendingPathComponent("anycast.db"), localeIdentifier: "en_US"
        )
        defer {
            try? database.queue.close()
            try? FileManager.default.removeItem(at: directory)
        }
        let ep1 = PlaylistEpisodeRow(
            id: 1, title: "Ep 1", duration: 120_000,
            enclosureUrl: "https://example.test/ep1.mp3", channelTitle: "Show",
            rssFeedUrl: "https://example.test/feed.xml", playlistId: 1, position: 1
        )
        let ep2 = PlaylistEpisodeRow(
            id: 2, title: "Ep 2", duration: 120_000,
            enclosureUrl: "https://example.test/ep2.mp3", channelTitle: "Show",
            rssFeedUrl: "https://example.test/feed.xml", playlistId: 1, position: 2
        )
        try await database.playlistRepository().insertOrUpdateByIndex(ep1, playlistId: 1, index: 0)
        try await database.playlistRepository().insertOrUpdateByIndex(ep2, playlistId: 1, index: 1)

        let engine = Engine()
        let clock = LockedMonotonic()
        let service = PlaybackService(
            engine: engine,
            cache: Cache(),
            store: DatabasePlaybackStore(database: database),
            settings: .defaults(localeIdentifier: "en_US"),
            session: AudioSessionController(backend: Session()),
            nowPlaying: NowPlayingController(artworkProvider: Artwork()),
            nowMonotonic: { clock.value }
        )

        var snapshots: [PlaybackSnapshot] = []
        var currentEpisodeSeenDuringEpisodeChange: [String?] = []
        service.addSnapshotObserver { [weak service] snapshot in
            snapshots.append(snapshot)
            if snapshot.reason == .episodeChanged {
                currentEpisodeSeenDuringEpisodeChange.append(service?.currentEpisode?.enclosureUrl)
            }
        }

        await service.restore(
            pointer: PlayerPointer(currentPlaylistId: 1),
            settings: .defaults(localeIdentifier: "en_US")
        )
        #expect(snapshots.map(\.reason) == [.episodeChanged])

        await service.setByEpisode(ep2)
        // During the synchronous episodeChanged emit, currentEpisode was still ep1.
        #expect(currentEpisodeSeenDuringEpisodeChange == [nil, ep1.enclosureUrl])
        #expect(snapshots.last?.reason == .episodeChanged)
        #expect(snapshots.last?.previousEpisode?.enclosureURL == ep1.enclosureUrl)
        #expect(snapshots.last?.currentEpisode?.enclosureURL == ep2.enclosureUrl)
        #expect(service.currentEpisode?.enclosureUrl == ep2.enclosureUrl)

        await service.play()
        engine.emit(.bufferingChanged(true))
        clock.advance(1)
        engine.emit(.bufferingChanged(false))
        service.setSpeed(2.0)
        service.applicationDidEnterBackground()
        service.pause()
        #expect(snapshots.map(\.reason) == [
            .episodeChanged, .episodeChanged, .audibleBegan,
            .buffering, .audibleBegan, .speedChanged, .backgrounded, .paused,
        ])
        #expect(snapshots.allSatisfy { $0.sequence > 0 })
        #expect(zip(snapshots, snapshots.dropFirst()).allSatisfy { $0.sequence < $1.sequence })
        #expect(snapshots.first(where: { $0.reason == .speedChanged })?.speed == 2.0)
        #expect(snapshots.last?.isAudible == false)
    }

    @Test("Completed is emitted synchronously before the async queue-head removal")
    func completedSnapshotBeforeQueueRemoval() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("playback-completed-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try await AppDatabase.openAt(
            directory.appendingPathComponent("anycast.db"), localeIdentifier: "en_US"
        )
        defer {
            try? database.queue.close()
            try? FileManager.default.removeItem(at: directory)
        }
        let episode = PlaylistEpisodeRow(
            id: 1, title: "Only", duration: 60_000,
            enclosureUrl: "https://example.test/only.mp3", channelTitle: "Show",
            playlistId: 1, position: 1
        )
        try await database.playlistRepository().insertOrUpdateByIndex(episode, playlistId: 1, index: 0)
        let engine = Engine()
        let service = PlaybackService(
            engine: engine,
            cache: Cache(),
            store: DatabasePlaybackStore(database: database),
            settings: .defaults(localeIdentifier: "en_US"),
            session: AudioSessionController(backend: Session()),
            nowPlaying: NowPlayingController(artworkProvider: Artwork()),
            nowMonotonic: { 10 }
        )
        var completedQueueCount: Int?
        var reasons: [PlaybackSnapshot.Reason] = []
        service.addSnapshotObserver { [weak service] snapshot in
            reasons.append(snapshot.reason)
            if snapshot.reason == .completed {
                completedQueueCount = service?.queue.count
            }
        }
        await service.restore(
            pointer: PlayerPointer(currentPlaylistId: 1),
            settings: .defaults(localeIdentifier: "en_US")
        )
        await service.playByEpisode(episode)
        engine.emit(.playingChanged(true))
        engine.emit(.completed)
        #expect(reasons.contains(.completed))
        #expect(completedQueueCount == 1, "queue head removal has not run yet when completed emits")
        await service.flushStoreWrites()
        #expect(service.currentPlaylistId == nil)
    }

    nonisolated final class LockedMonotonic: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: TimeInterval = 100
        var value: TimeInterval {
            lock.lock(); defer { lock.unlock() }; return stored
        }
        func advance(_ seconds: TimeInterval) {
            lock.lock(); stored += seconds; lock.unlock()
        }
    }
}
