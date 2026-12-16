import Foundation
import Observation

/// The application-layer playback queue — the merged port of Dart's
/// `PlayerController` + `MyAudioHandler` (states/player.dart,
/// utils/audio_handler.dart). One engine, one item; the QUEUE is the
/// `playlistEpisode` table, and **episodes[0] is always the current track**
/// (K3, docs/migration/04 §1.2).
///
/// Behavior pinned by 05 §5.1 (unit-tested against a scriptable engine):
/// - cache hits load locally. Misses share a single stream with the cache.
/// - a completed track is REMOVED from the queue (with its subtitle,
///   translation and cache file), then the new head plays; an emptied queue
///   pauses and clears the player pointer;
/// - progress persists every 2 s while playing, plus on pause and on
///   entering the background (K24), throttled at the periodic-observer
///   (08 §4.3);
/// - UI progress events are filtered exactly like the old four-condition
///   gate (K11): not playing / loading / position==0 / buffered==0 never
///   move the progress UI;
/// - every play/resume re-inserts the history row carrying the playlist
///   row's id (K30 — id and ordering position unchanged);
/// - Now Playing metadata updates the moment a load is INITIATED, before
///   it finishes (08 §12.2);
/// - load/playback failures surface as `playbackError` with `retry()`
///   (K6 — the old app buffered silently forever).
@MainActor
@Observable
public final class PlaybackService {

    public struct PositionData: Equatable, Sendable {
        public var positionMilliseconds: Int64
        public var bufferedMilliseconds: Int64
        public var durationMilliseconds: Int64
        public static let zero = PositionData(positionMilliseconds: 0, bufferedMilliseconds: 0, durationMilliseconds: 0)
    }

    // MARK: - UI state

    /// The play intent (just_audio `playing`): true while playing AND while
    /// a resumed item buffers, so the play/pause glyph does not flip back
    /// to "play" for the instant AVPlayer spends waiting.
    public private(set) var isPlaying = false
    /// An item load, or buffering that outlasted `bufferingGrace`.
    public private(set) var isLoading = false
    public private(set) var positionData = PositionData.zero
    /// The current track (`playlistEpisode.value`). Its `playedDuration`
    /// is rewritten by every progress save (2 s while playing, each pause):
    /// screens observe `currentEpisodeContent` instead.
    public private(set) var currentEpisode: PlaylistEpisodeRow? {
        didSet {
            let content = currentEpisode.map(Self.withoutProgress)
            if content != currentEpisodeContent { currentEpisodeContent = content }
        }
    }
    /// The current playlist's rows, position ASC; index 0 == current. Its
    /// head's `playedDuration` changes with every progress save: screens
    /// that only care about membership observe `queueEnclosureURLs`.
    public private(set) var queue: [PlaylistEpisodeRow] = [] {
        didSet {
            let urls = queue.compactMap(\.enclosureUrl)
            if urls != queueEnclosureURLs { queueEnclosureURLs = urls }
        }
    }
    /// `currentEpisode` without its progress field, written only when
    /// something else about the current track changes. Observation tracks
    /// whole properties, so reading `currentEpisode?.enclosureUrl` would
    /// still re-render on every progress save.
    public private(set) var currentEpisodeContent: PlaylistEpisodeRow?
    /// The queue's enclosure URLs in order, written only when membership or
    /// order changes.
    public private(set) var queueEnclosureURLs: [String] = []
    /// `player.currentPlaylistId`; nil = no playback state.
    public private(set) var currentPlaylistId: Int64?
    /// K6: last load/playback failure, cleared on retry/play.
    public private(set) var playbackError: String?
    /// Download progress per enclosure URL (1 = complete); the card state
    /// map of the old `CacheController.key2FileResponse`.
    public private(set) var cacheStates: [String: Double] = [:]
    public private(set) var speed: Float = 1.0

    // MARK: - Collaborators

    public let session: AudioSessionController
    public let nowPlaying: NowPlayingController
    private let engine: any PlaybackEngine
    private let cache: any EpisodeCaching
    private let store: any PlaybackStore
    private let nowMilliseconds: @Sendable () -> Int64
    private var settings: AppSettings

    public var onEpisodeRemoved: ((String) -> Void)?
    /// Asked once per completed episode; true holds the next episode paused
    /// even with continuous play on (the sleep timer's "End of episode").
    public var shouldStopAtEpisodeEnd: (() -> Bool)?

    public struct MediaSession: Equatable, Sendable {
        public let id: UUID
        public let enclosureURL: String
        public let source: URL
        public enum SourceKind: Equatable, Sendable {
            case file, progressive(producerID: UUID), remote
        }
        public fileprivate(set) var sourceKind: SourceKind = .file
        public fileprivate(set) var file: CachedAudioFile?
        public fileprivate(set) var durationMilliseconds: Int64?
    }

    public private(set) var mediaSession: MediaSession?
    /// Monotonic counter bumped by every new item selection and explicit
    /// seek, so async position refinements can tell that the user moved on.
    public private(set) var seekGeneration: UInt64 = 0
    private var playbackGeneration = UUID()
    private var engineItemID: UUID?
    private var attemptedRecovery = false
    private var wantsPlayback = false
    private var trustedPosition: Int64 = 0
    private var downloadRequests: [String: UUID] = [:]

    private var lastProgressPersistAt: Int64 = 0

    /// The engine is attaching an item (until ready or failed).
    @ObservationIgnored private var isItemLoading = false
    /// AVPlayer is waiting to play (resume, seek, stall).
    @ObservationIgnored private var isBuffering = false
    /// Either wait is shown as `isLoading` only once it outlasts
    /// `bufferingGrace`: a cached file that is ready in a frame or two, or
    /// a resume that buffers for a moment, never dims the transport or
    /// swaps in the loading glyph.
    @ObservationIgnored private var loadingGraceTask: Task<Void, Never>?
    private let bufferingGrace: Duration

    /// Audio is actually advancing — the gate for progress display and
    /// persistence, which the intent-level `isPlaying` and the delayed
    /// `isLoading` must not open while a fresh item still sits at 0 before
    /// its initial seek lands.
    private var isAudible: Bool { isPlaying && !isBuffering && !isItemLoading }

    private static func withoutProgress(_ episode: PlaylistEpisodeRow) -> PlaylistEpisodeRow {
        var copy = episode
        copy.playedDuration = nil
        return copy
    }

    /// Fire-and-forget store writes, tracked so tests (and a future
    /// graceful-quit path) can await them.
    private var storeWrites: [Task<Void, Never>] = []

    public init(
        engine: any PlaybackEngine,
        cache: any EpisodeCaching,
        store: any PlaybackStore,
        settings: AppSettings,
        session: AudioSessionController,
        nowPlaying: NowPlayingController,
        nowMilliseconds: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        bufferingGrace: Duration = .milliseconds(400)
    ) {
        self.bufferingGrace = bufferingGrace
        self.engine = engine
        self.cache = cache
        self.store = store
        self.settings = settings
        self.session = session
        self.nowPlaying = nowPlaying
        self.nowMilliseconds = nowMilliseconds
        self.speed = Float(settings.speed)
    }

    public func flushStoreWrites() async {
        while let task = storeWrites.popLast() {
            await task.value
        }
        storeWrites.removeAll()
    }

    private func beginPlaybackSelection() {
        playbackGeneration = UUID()
        engineItemID = nil
        engine.events = nil
        mediaSession = nil
        attemptedRecovery = false
        wantsPlayback = false
        resetLoading()
    }

    public func restore(pointer: PlayerPointer?, settings: AppSettings) async {
        self.settings = settings
        self.speed = Float(settings.speed)
        engine.setDesiredSpeed(speed)

        guard let playlistId = pointer?.currentPlaylistId else { return }
        currentPlaylistId = playlistId
        queue = (try? await store.episodes(playlistId: playlistId)) ?? []
        if let head = queue.first {
            currentEpisode = head
            initProgress()
        }
    }

    // MARK: - Transport

    /// Play a specific episode (queue head, inbox play, search play): the
    /// full path — pointer, history, load, activate, play.
    public func playByEpisode(_ episode: PlaylistEpisodeRow) async {
        guard let playlistId = episode.playlistId else { return }
        seekGeneration &+= 1
        beginPlaybackSelection()
        wantsPlayback = true
        let generation = playbackGeneration
        currentPlaylistId = playlistId
        currentEpisode = episode
        initProgress()
        if queue.first?.enclosureUrl != episode.enclosureUrl {
            let rows = (try? await store.episodes(playlistId: playlistId)) ?? []
            guard generation == playbackGeneration else { return }
            queue = rows
        }

        try? await store.insertHistory(episode: episode)
        guard generation == playbackGeneration else { return }
        trackStoreWrite { try await self.store.savePointer(playlistId: playlistId) }

        await setByEpisodeInner(episode)
        // A clear() while the cache lookup inside setByEpisodeInner was
        // suspended already emptied the player; the load was dropped by the
        // identity guard there. Do not re-activate the audio session for an
        // episode that is no longer current.
        guard generation == playbackGeneration else { return }
        await resumeLoadedItem()
    }

    private func resumeLoadedItem() async {
        guard let identifier = mediaSession?.id, wantsPlayback else { return }
        await session.activateForPlayback()
        guard mediaSession?.id == identifier, wantsPlayback else { return }
        clearPlaybackError()
        engine.playImmediately()
        // As in play(): the tapped card's glyph flips without waiting for
        // the engine's status hop.
        setPlaying(true)
    }

    public func setByEpisode(_ episode: PlaylistEpisodeRow) async {
        guard let playlistId = episode.playlistId else { return }
        seekGeneration &+= 1
        beginPlaybackSelection()
        currentPlaylistId = playlistId
        currentEpisode = episode
        initProgress()
        trackStoreWrite { try await self.store.savePointer(playlistId: playlistId) }
        await setByEpisodeInner(episode)
    }

    private func setByEpisodeInner(_ episode: PlaylistEpisodeRow) async {
        guard let urlString = episode.enclosureUrl else { return }
        let initialPosition = episode.playedDuration ?? 0
        trustedPosition = initialPosition
        lastProgressPersistAt = nowMilliseconds()
        clearPlaybackError()

        nowPlaying.update(
            metadata: NowPlayingController.Metadata(
                title: episode.title ?? "",
                channelTitle: episode.channelTitle,
                durationMilliseconds: episode.duration,
                artworkURL: episode.imageUrl
            ),
            speed: speed,
            positionMilliseconds: initialPosition,
            playing: false
        )

        let generation = playbackGeneration
        await cache.selectPlayback(url: urlString)
        guard generation == playbackGeneration else { return }
        let source = await cache.playbackSource(for: urlString)
        guard generation == playbackGeneration, currentEpisode?.enclosureUrl == urlString else { return }
        load(source, for: urlString)
    }

    private func load(_ source: PlaybackAudioSource, for enclosure: String) {
        let identifier = UUID()
        let url: URL
        let kind: MediaSession.SourceKind
        var cached: CachedAudioFile?
        switch source {
        case .file(let file):
            url = file.url
            cached = file
            kind = .file
        case .progressive(let handle):
            url = handle.originalURL
            kind = .progressive(producerID: handle.id)
        case .direct(let remote):
            url = remote
            kind = .remote
        case .invalid:
            playbackError = "Invalid audio URL"
            return
        }
        engineItemID = identifier
        mediaSession = MediaSession(id: identifier, enclosureURL: enclosure, source: url, sourceKind: kind, file: cached)
        engine.events = { [weak self] event in
            guard let self, self.engineItemID == identifier else { return }
            if self.mediaSession == nil {
                switch event {
                case .playingChanged, .loadingChanged: break
                default: return
                }
            }
            self.handle(event)
        }
        clearPlaybackError()
        if case .progressive(let handle) = source {
            observe(handle, enclosure: enclosure, identifier: identifier)
            engine.load(progressive: handle, initialPositionMilliseconds: trustedPosition)
        } else {
            engine.load(url: url, initialPositionMilliseconds: trustedPosition)
        }
    }

    private func recover(from failure: MediaSession) async {
        let generation = playbackGeneration
        let enclosure = failure.enclosureURL
        let source: PlaybackAudioSource
        switch failure.sourceKind {
        case .file, .progressive:
            if failure.sourceKind == .file, let file = failure.file {
                await cache.discard(url: enclosure, file: file)
                if generation == playbackGeneration { cacheStates[enclosure] = nil }
            } else if case .progressive(let producerID) = failure.sourceKind {
                await cache.cancelAutomatic(url: enclosure, producerID: producerID)
            }
            guard let remote = URL(string: enclosure) else { return }
            source = .direct(remote)
        case .remote:
            guard let cached = await cache.cachedAudioFile(for: enclosure), cached.isCurrent else { return }
            source = .file(cached)
        }
        guard generation == playbackGeneration, mediaSession == nil else { return }
        resetLoading()
        load(source, for: enclosure)
        await resumeLoadedItem()
    }

    private func observe(_ handle: ProgressiveAudioHandle, enclosure: String, identifier: UUID) {
        let generation = playbackGeneration
        downloadRequests[enclosure] = identifier
        cacheStates[enclosure] = 0
        handle.onProgress { [weak self] value in
            guard let value, value < 1 else { return }
            Task { @MainActor [weak self] in
                guard let self, self.downloadRequests[enclosure] == identifier,
                      DownloadProgressStep.isVisibleChange(from: self.cacheStates[enclosure], to: value) else { return }
                self.cacheStates[enclosure] = value
            }
        }
        Task { [weak self] in
            let file = try? await handle.awaitCommit()
            guard let self, self.downloadRequests[enclosure] == identifier else { return }
            self.downloadRequests[enclosure] = nil
            guard let file, file.isCurrent else {
                self.cacheStates[enclosure] = nil
                return
            }
            self.cacheStates[enclosure] = 1
            guard generation == self.playbackGeneration, self.mediaSession?.id == identifier,
                  self.mediaSession?.sourceKind == .progressive(producerID: handle.id),
                  self.mediaSession?.enclosureURL == enclosure else { return }
            self.mediaSession?.file = file
        }
    }

    /// After the audio cache was cleared: finished downloads no longer read
    /// as downloaded on the cards. `keeping` stays as it is (the episode
    /// still playing), and so do downloads that have not finished.
    public func forgetCachedDownloads(keeping urls: Set<String>) {
        for (url, state) in cacheStates where state >= 1 && !urls.contains(url) {
            cacheStates.removeValue(forKey: url)
        }
    }

    /// Resume/pause entry (mini player, lock screen toggle, lyrics tap).
    public func play() async {
        wantsPlayback = true
        guard engine.hasItem, mediaSession != nil else {
            if playbackError != nil { await retry(); return }
            guard let episode = currentEpisode else { return }
            await playByEpisode(episode)
            return
        }
        await resumeLoadedItem()
        if let episode = currentEpisode {
            // K30: every resume re-inserts the history row (same id — the
            // delete+INSERT(REPLACE) preserves it). After the play call so
            // the DB write never delays the audio or the glyph.
            trackStoreWrite { try await self.store.insertHistory(episode: episode) }
        }
    }

    public func pause() {
        wantsPlayback = false
        engine.pause()
        saveProgressNow()
        setPlaying(false)
    }

    /// The new head's initial seek may not have landed yet, so
    /// reading the engine position now would persist ~0 over the head's
    /// saved playedDuration.
    private func pauseEngineOnly() {
        wantsPlayback = false
        engine.pause()
        setPlaying(false)
    }

    public func togglePlay() async {
        guard currentEpisode != nil else { return }
        if isPlaying {
            pause()
        } else {
            await play()
        }
    }

    public func seek(_ positionMilliseconds: Int64) async {
        guard let episode = currentEpisode else { return }
        seekGeneration &+= 1
        let target = max(0, positionMilliseconds)
        wantsPlayback = true
        if engine.hasItem, mediaSession?.enclosureURL == episode.enclosureUrl {
            trustedPosition = target
            applyOptimisticSeekPosition(target)
            engine.seek(toMilliseconds: target)
            if !isPlaying {
                await resumeLoadedItem()
            }
        } else {
            engine.pause()
            beginPlaybackSelection()
            wantsPlayback = true
            let generation = playbackGeneration
            var updated = episode
            updated.playedDuration = target
            currentEpisode = updated
            applyOptimisticSeekPosition(target)
            await setByEpisodeInner(updated)
            guard generation == playbackGeneration else { return }
            await resumeLoadedItem()
        }
    }

    public func seekByRelative(_ deltaMilliseconds: Int64) {
        guard mediaSession != nil else { return }
        seekGeneration &+= 1
        var target = engine.positionMilliseconds + deltaMilliseconds
        if target < 0 { target = 0 }
        if let duration = engine.durationMilliseconds, target > duration {
            target = duration
        }
        trustedPosition = target
        applyOptimisticSeekPosition(target)
        engine.seek(toMilliseconds: target)
    }

    private func applyOptimisticSeekPosition(_ positionMilliseconds: Int64) {
        let next = PositionData(
            positionMilliseconds: positionMilliseconds,
            bufferedMilliseconds: positionData.bufferedMilliseconds,
            durationMilliseconds: mediaSession?.durationMilliseconds ?? positionData.durationMilliseconds
        )
        if next != positionData { positionData = next }
        nowPlaying.updatePlaybackState(positionMilliseconds: positionMilliseconds, speed: speed, playing: isPlaying)
    }

    /// K6: manual retry after a failure — reload at the last known position.
    public func retry() async {
        guard let episode = currentEpisode else { return }
        await seek(playbackError == nil ? episode.playedDuration ?? 0 : trustedPosition)
    }

    public func applicationDidEnterBackground() {
        saveProgressNow()
    }

    /// Refresh the in-memory queue after external mutations (M3 reorder /
    /// add / remove).
    public func reloadQueue() async {
        guard let playlistId = currentPlaylistId else { return }
        queue = (try? await store.episodes(playlistId: playlistId)) ?? []
    }

    public func isPlayingEpisode(_ enclosureURL: String) -> Bool {
        guard isPlaying else { return false }
        return currentEpisode?.enclosureUrl == enclosureURL
    }

    public func setSpeed(_ value: Float) {
        speed = value
        settings.speed = Double(value)
        engine.setDesiredSpeed(value)
        nowPlaying.updateSpeed(value)
        trackStoreWrite { try await self.store.persistSpeed(Double(value)) }
    }

    /// Whether the next episode starts by itself after one completes.
    public var continuousPlaying: Bool { settings.continuousPlaying }

    public func setContinuousPlaying(_ value: Bool) {
        settings.continuousPlaying = value
        trackStoreWrite { try await self.store.persistContinuousPlaying(value) }
    }

    // MARK: - Engine events

    private func handle(_ event: PlaybackEngineEvent) {
        switch event {
        case let .playingChanged(playing):
            setPlaying(playing)
            nowPlaying.updatePlaybackState(
                positionMilliseconds: engine.positionMilliseconds > 0 ? engine.positionMilliseconds : trustedPosition,
                speed: speed,
                playing: playing
            )
        case let .loadingChanged(loading):
            if !loading { updateDuration(engine.durationMilliseconds) }
            isItemLoading = loading
            updateLoading()
        case let .bufferingChanged(buffering):
            isBuffering = buffering
            updateLoading()
        case let .positionTick(position, buffered, duration):
            handleTick(position: position, buffered: buffered, duration: duration)
        case .completed:
            // Tracked like a store write so `flushStoreWrites` (tests,
            // graceful quit) can await the fire-and-forget completion.
            let identifier = mediaSession?.id
            trackStoreWrite {
                guard self.mediaSession?.id == identifier else { return }
                await self.handleCompleted()
            }
        case let .failed(message):
            guard let failed = mediaSession else { return }
            capturePosition()
            mediaSession = nil
            resetLoading()
            setPlaying(false)
            playbackError = message
            nowPlaying.updatePlaybackState(positionMilliseconds: trustedPosition, speed: speed, playing: false)
            if !attemptedRecovery {
                attemptedRecovery = true
                let generation = playbackGeneration
                trackStoreWrite {
                    guard self.playbackGeneration == generation else { return }
                    await self.recover(from: failed)
                }
            } else if failed.sourceKind == .file, let file = failed.file {
                trackStoreWrite { await self.cache.discard(url: failed.enclosureURL, file: file) }
            }
        }
    }

    private func capturePosition() {
        guard !isItemLoading, !isBuffering, engine.positionMilliseconds > 0 else { return }
        trustedPosition = engine.positionMilliseconds
    }

    private func updateDuration(_ duration: Int64?) {
        if let duration, duration > 0, duration != mediaSession?.durationMilliseconds {
            mediaSession?.durationMilliseconds = duration
        }
    }

    private func setPlaying(_ playing: Bool) {
        if isPlaying != playing { isPlaying = playing }
    }

    private func setLoading(_ loading: Bool) {
        if isLoading != loading { isLoading = loading }
    }

    private func clearPlaybackError() {
        if playbackError != nil { playbackError = nil }
    }

    /// Loading clears the moment both waits end; it appears only once a
    /// wait (item load or buffering, back to back) has lasted
    /// `bufferingGrace`.
    private func updateLoading() {
        guard isItemLoading || isBuffering else {
            loadingGraceTask?.cancel()
            loadingGraceTask = nil
            setLoading(false)
            return
        }
        guard !isLoading, loadingGraceTask == nil else { return }
        let grace = bufferingGrace
        loadingGraceTask = Task { [weak self] in
            try? await Task.sleep(for: grace)
            guard !Task.isCancelled, let self else { return }
            self.loadingGraceTask = nil
            if self.isItemLoading || self.isBuffering { self.setLoading(true) }
        }
    }

    private func resetLoading() {
        isItemLoading = false
        isBuffering = false
        updateLoading()
    }

    /// K11 four-condition gate + K24 2 s persistence in the same place
    /// (08 §4.3).
    private func handleTick(position: Int64, buffered: Int64, duration: Int64?) {
        guard canPersistProgress else { return }
        updateDuration(duration)
        guard position > 0 || trustedPosition == 0 else { return }
        if isAudible { trustedPosition = position }
        nowPlaying.updatePlaybackState(
            positionMilliseconds: position,
            speed: speed,
            playing: isPlaying
        )

        // K11: while paused/loading/at zero the progress UI must not move.
        if isAudible && !isLoading && position != 0 && (buffered != 0 || mediaSession?.sourceKind != .remote) {
            let next = PositionData(
                positionMilliseconds: position,
                bufferedMilliseconds: buffered,
                durationMilliseconds: duration ?? mediaSession?.durationMilliseconds ?? positionData.durationMilliseconds
            )
            if next != positionData { positionData = next }
        }

        guard isAudible, currentEpisode?.enclosureUrl != nil else { return }
        let now = nowMilliseconds()
        if now - lastProgressPersistAt >= 2_000 {
            persistProgress(positionMilliseconds: position, at: now)
        }
    }

    /// Completed → removeTop → next (K3).
    private func handleCompleted() async {
        guard currentPlaylistId != nil else { return }
        guard let url = queue.first?.enclosureUrl else { return }
        // Only the head that is actually playing can complete; anything else
        // (a stray end-of-item) must never drop a queued row.
        guard currentEpisode?.enclosureUrl == url else { return }
        let stopHere = shouldStopAtEpisodeEnd?() ?? false

        let generation = playbackGeneration
        queue.removeFirst()
        try? await store.removeEpisode(enclosureURL: url)
        guard generation == playbackGeneration else { return }
        await cache.remove(url: url)
        guard generation == playbackGeneration else { return }
        cacheStates[url] = nil
        onEpisodeRemoved?(url)

        if queue.isEmpty {
            // The completed-transition pause never persists (see
            // pauseEngineOnly); the row was removed above.
            pauseEngineOnly()
            await clearPlaybackState()
            return
        }

        await playByEpisode(queue[0])
        if !settings.continuousPlaying || stopHere {
            pauseEngineOnly()
            initProgress()
        }
    }

    /// Manual removal of the current track (the playlist remove of the
    /// queue head, playlists.dart:185-188 → `PlayerController.clear()`):
    /// pause WITHOUT persisting (the row is being deleted), then the full
    /// teardown. Remaining queue rows stay in the database — the caller's
    /// list reload resyncs them; the in-memory queue empties with the
    /// pointer that scoped it, so the mini player hides (the Dart bar is
    /// episode-driven, not queue-driven). Deliberate divergence from Dart:
    /// `unload()` also detaches the engine item and the Now Playing card
    /// so remote commands cannot resurrect the removed episode.
    public func clear() async {
        pauseEngineOnly()
        await clearPlaybackState()
    }

    /// Manual removal of the playing episode while the queue goes on: stop
    /// the audio and make the NEXT queue episode the current one, loaded but
    /// PAUSED — the mini player shows it, and only the user starts it. The
    /// removed row must already be deleted. Without a next episode this is
    /// `clear()`.
    public func replaceCurrentWithNext() async {
        pauseEngineOnly()
        guard let playlistId = currentPlaylistId else {
            await clearPlaybackState()
            return
        }
        let remaining = (try? await store.episodes(playlistId: playlistId)) ?? []
        guard let next = remaining.first else {
            await clearPlaybackState()
            return
        }
        queue = remaining
        resetLoading()
        await setByEpisode(next)
        setPlaying(false)
    }

    /// Undo of a removed playing episode: stored again at the queue head, it
    /// becomes the current episode once more, PAUSED, at its stored
    /// progress. A row that did not come back at the head is only a queue
    /// change (the queue's head must stay what is current).
    public func restoreCurrentPaused(enclosureURL: String, playlistId: Int64) async {
        let stored = (try? await store.episodes(playlistId: playlistId)) ?? []
        guard let episode = stored.first, episode.enclosureUrl == enclosureURL else {
            if currentPlaylistId == playlistId { queue = stored }
            return
        }
        pauseEngineOnly()
        queue = stored
        resetLoading()
        await setByEpisode(episode)
        setPlaying(false)
    }

    private func clearPlaybackState() async {
        seekGeneration &+= 1
        beginPlaybackSelection()
        currentEpisode = nil
        positionData = .zero
        currentPlaylistId = nil
        queue = []
        clearPlaybackError()
        resetLoading()
        setPlaying(false)
        engine.unload()
        nowPlaying.clear()
        let generation = playbackGeneration
        await cache.selectPlayback(url: nil)
        guard generation == playbackGeneration else { return }
        try? await store.clearPointer()
        guard generation == playbackGeneration else { return }
        await session.deactivate()
    }

    // MARK: - Progress persistence (K24)

    private var canPersistProgress: Bool {
        engine.hasItem && mediaSession != nil && mediaSession?.enclosureURL == currentEpisode?.enclosureUrl
    }

    private func saveProgressNow() {
        guard canPersistProgress else { return }
        capturePosition()
        persistProgress(positionMilliseconds: trustedPosition,
                        at: nowMilliseconds())
    }

    private func persistProgress(positionMilliseconds: Int64, at now: Int64) {
        guard canPersistProgress, let url = currentEpisode?.enclosureUrl else { return }
        lastProgressPersistAt = now
        if let index = queue.firstIndex(where: { $0.enclosureUrl == url }) {
            queue[index].playedDuration = positionMilliseconds
        }
        currentEpisode?.playedDuration = positionMilliseconds
        // The progress DISPLAY only ever moves through the K11-filtered
        // tick path (handleTick) or initProgress — persistence never
        // touches it (paused/zero ticks must not leak through).
        trackStoreWrite { try await self.store.updatePlayedDuration(positionMilliseconds, enclosureURL: url) }
    }

    private func initProgress() {
        guard let episode = currentEpisode else {
            positionData = .zero
            return
        }
        positionData = PositionData(
            positionMilliseconds: episode.playedDuration ?? 0,
            bufferedMilliseconds: 0,
            durationMilliseconds: episode.duration ?? 0
        )
    }

    /// The task inherits the main actor (created here), so the @MainActor
    /// store protocol stays on its actor.
    private func trackStoreWrite(_ operation: @escaping () async throws -> Void) {
        storeWrites.append(Task {
            try? await operation()
        })
    }
}

// MARK: - Store abstraction (real repositories for production, fakes in tests)

/// The DB surface the service needs, as one protocol so the §5.1 suite can
/// run against real temp databases (SQL truth) while call order stays
/// observable.
@MainActor
public protocol PlaybackStore: AnyObject {
    func episodes(playlistId: Int64) async throws -> [PlaylistEpisodeRow]
    /// Deletes the queue row only; transcripts stay (the cache FILE deletion
    /// happens in the cache store, outside).
    func removeEpisode(enclosureURL: String) async throws
    func updatePlayedDuration(_ milliseconds: Int64, enclosureURL: String) async throws
    func savePointer(playlistId: Int64?) async throws
    func clearPointer() async throws
    func insertHistory(episode: PlaylistEpisodeRow) async throws
    func loadSettings() async throws -> AppSettings
    func persistSpeed(_ value: Double) async throws
    func persistContinuousPlaying(_ value: Bool) async throws
}

/// Production store over the AnycastKit repositories (all SQL hops off the
/// main actor).
@MainActor
public final class DatabasePlaybackStore: PlaybackStore {
    private let database: AppDatabase

    public init(database: AppDatabase) {
        self.database = database
    }

    public func episodes(playlistId: Int64) async throws -> [PlaylistEpisodeRow] {
        try await database.playlistRepository().listEpisodes(playlistId: playlistId)
    }

    public func removeEpisode(enclosureURL: String) async throws {
        try await database.playlistRepository().removeEpisode(byEnclosureURL: enclosureURL)
    }

    public func updatePlayedDuration(_ milliseconds: Int64, enclosureURL: String) async throws {
        try await database.playlistRepository().updatePlayedDuration(milliseconds, byEnclosureURL: enclosureURL)
    }

    public func savePointer(playlistId: Int64?) async throws {
        try await database.playerRepository().updatePointer(currentPlaylistId: playlistId)
    }

    public func clearPointer() async throws {
        try await database.playerRepository().clear()
    }

    public func insertHistory(episode: PlaylistEpisodeRow) async throws {
        // History keeps its own primary key. Copying playlistEpisode.id
        // let a later queue row REPLACE an unrelated history row.
        let row = HistoryEpisodeRow(
            title: episode.title,
            description: episode.description,
            duration: episode.duration,
            enclosureUrl: episode.enclosureUrl,
            pubDate: episode.pubDate,
            imageUrl: episode.imageUrl,
            channelTitle: episode.channelTitle,
            rssFeedUrl: episode.rssFeedUrl
        )
        try await database.historyRepository().insert(row)
    }

    public func loadSettings() async throws -> AppSettings {
        try await database.settingsRepository().load()
    }

    public func persistSpeed(_ value: Double) async throws {
        try await database.settingsRepository().setSpeed(value)
    }

    public func persistContinuousPlaying(_ value: Bool) async throws {
        try await database.settingsRepository().setContinuousPlaying(value)
    }
}

// MARK: - Cache abstraction

public protocol EpisodeCaching: Actor {
    func playbackSource(for url: String) async -> PlaybackAudioSource
    func cancelAutomatic(url: String, producerID: UUID) async
    func selectPlayback(url: String?) async
    func discard(url: String, file: CachedAudioFile) async
    func automaticDownload(url: String, onProgress: @escaping @Sendable (Double?) -> Void) async -> Task<URL, Error>
    func cachedFile(for url: String) async -> URL?
    func cachedAudioFile(for url: String) async -> CachedAudioFile?
    @discardableResult
    func startDownload(url: String, onProgress: @escaping @Sendable (Double?) -> Void) async -> Task<URL, Error>
    func remove(url: String) async
}

extension EpisodeCaching {
    public func playbackSource(for url: String) async -> PlaybackAudioSource {
        if let cached = await cachedAudioFile(for: url) { return .file(cached) }
        guard let remote = URL(string: url) else { return .invalid }
        return .direct(remote)
    }
    public func cancelAutomatic(url: String, producerID: UUID) async {}
    public func selectPlayback(url: String?) async {}
    public func discard(url: String, file: CachedAudioFile) async {
        if await cachedAudioFile(for: url) == file { await remove(url: url) }
    }
    public func automaticDownload(url: String, onProgress: @escaping @Sendable (Double?) -> Void) async -> Task<URL, Error> {
        await startDownload(url: url, onProgress: onProgress)
    }

    public func cachedAudioFile(for url: String) async -> CachedAudioFile? {
        guard let file = await cachedFile(for: url) else { return nil }
        return CachedAudioFile(url: file)
    }
}

extension EpisodeCacheStore: EpisodeCaching {}
