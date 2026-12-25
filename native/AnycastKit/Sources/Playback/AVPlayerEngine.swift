import AVFoundation
import Foundation

/// The production engine: one `AVPlayer`, one item at a time (docs/migration
/// 04 §1.2 — the app-layer queue is the database, never AVQueuePlayer).
///
/// - Position/buffering come from a periodic time observer on the main
///   queue (the Dart `positionDataStream`).
/// - Completion is `AVPlayerItemDidPlayToEndTime`; a failed item or a
///   `FailedToPlayToEndTime` error surfaces as `.failed` (K6).
/// - Speed sets `defaultRate` + live `rate`; pitch is preserved with
///   `.timeDomain` (04 §8/§9 — speech-optimized, 1/32–32×).
@MainActor
public final class AVPlayerEngine: PlaybackEngine {

    public var events: (@MainActor (PlaybackEngineEvent) -> Void)?

    private let player = AVPlayer()
    private var desiredSpeed: Float = 1.0
    private var pendingSeek: (id: UUID, milliseconds: Int64)?
    // Observer tokens: removed from a nonisolated deinit (the underlying
    // AVPlayer/NSNotificationCenter APIs are documented thread-safe).
    nonisolated(unsafe) private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var rateObservation: NSKeyValueObservation?
    nonisolated(unsafe) private var endToken: (any NSObjectProtocol)?
    nonisolated(unsafe) private var failureToken: (any NSObjectProtocol)?

    public init() {
        let observer = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600),
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.emitTick(at: self.player.currentTime())
            }
        }
        self.timeObserver = observer

        // Playing/buffering state: AVPlayer.timeControlStatus gives the play
        // intent (anything but .paused, as just_audio's `playing` stays true
        // while buffering) and buffering (.waitingToPlayAtSpecifiedRate);
        // item status not-yet-ready is the "loading" leg of just_audio's
        // ProcessingState.loading.
        rateObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
            Task { @MainActor in
                guard let self else { return }
                guard player.currentItem?.status != .failed else { return }
                let status = player.timeControlStatus
                self.events?(.playingChanged(status != .paused))
                self.events?(.bufferingChanged(status == .waitingToPlayAtSpecifiedRate))
            }
        }

        let center = NotificationCenter.default
        // `object: nil` observes every AVPlayerItem in the process; only the
        // engine's own current item may complete or fail the queue head.
        endToken = center.addObserver(forName: AVPlayerItem.didPlayToEndTimeNotification,
                                      object: nil, queue: .main) { [weak self] note in
            let sender = (note.object as? AVPlayerItem).map(ObjectIdentifier.init)
            MainActor.assumeIsolated {
                guard let self, self.isCurrentItem(sender) else { return }
                self.events?(.completed)
            }
        }
        failureToken = center.addObserver(forName: .AVPlayerItemFailedToPlayToEndTime,
                                          object: nil, queue: .main) { [weak self] note in
            let sender = (note.object as? AVPlayerItem).map(ObjectIdentifier.init)
            let reason = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)
            let message = reason?.localizedDescription ?? "playback failed"
            MainActor.assumeIsolated {
                guard let self, self.isCurrentItem(sender) else { return }
                self.events?(.failed(message))
            }
        }
    }

    deinit {
        // AVPlayer/NSNotificationCenter APIs here are documented thread-safe;
        // deinit cannot hop to the main actor.
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
        }
        statusObservation?.invalidate()
        rateObservation?.invalidate()
        let center = NotificationCenter.default
        if let endToken { center.removeObserver(endToken) }
        if let failureToken { center.removeObserver(failureToken) }
    }

    public var hasItem: Bool { player.currentItem != nil }
    /// Test seam: the item completion/failure notifications are matched against.
    var currentItemForTesting: AVPlayerItem? { player.currentItem }

    private func isCurrentItem(_ sender: ObjectIdentifier?) -> Bool {
        guard let sender, let current = player.currentItem else { return false }
        return sender == ObjectIdentifier(current)
    }
    public var rate: Float { player.rate }
    public var desiredSpeedValue: Float { desiredSpeed }

    public var positionMilliseconds: Int64 {
        if let pendingSeek { return pendingSeek.milliseconds }
        let seconds = player.currentTime().seconds
        guard seconds.isFinite, seconds >= 0 else { return 0 }
        return Int64((seconds * 1000).rounded())
    }

    public var durationMilliseconds: Int64? {
        guard let seconds = player.currentItem?.duration.seconds,
              seconds.isFinite, seconds > 0 else { return nil }
        return Int64((seconds * 1000).rounded())
    }

    public var bufferedMilliseconds: Int64 {
        guard let item = player.currentItem else { return 0 }
        let current = player.currentTime()
        let ranges = item.loadedTimeRanges.map(\.timeRangeValue)
        guard let range = ranges.first(where: { $0.containsTime(current) }) else { return 0 }
        let seconds = CMTimeGetSeconds(range.start) + CMTimeGetSeconds(range.duration)
        guard seconds.isFinite, seconds > 0 else { return 0 }
        return Int64((seconds * 1000).rounded())
    }

    private var loader: ProgressiveResourceLoader?
    private var loadID = UUID()

    public func load(progressive handle: ProgressiveAudioHandle, initialPositionMilliseconds: Int64) {
        #if DEBUG
        // Offline acceptance simulation blocks progressive stream reloads
        // too and clears any previously attached item before failing.
        if E2ELaunch.isOffline {
            unload()
            events?(.failed("Offline (test simulation)"))
            return
        }
        #endif
        let identifier = UUID()
        loadID = identifier
        var url = URL(string: "anycast-stream://\(identifier.uuidString)/episode")!
        let suffix = handle.originalURL.pathExtension.lowercased()
        if ["mp3", "m4a", "mp4", "aac", "wav", "flac", "caf", "aiff"].contains(suffix) {
            url.appendPathExtension(suffix)
        }
        let asset = AVURLAsset(url: url)
        let loader = ProgressiveResourceLoader(handle: handle) { [weak self] message in
            Task { @MainActor [weak self] in
                guard let self, self.loadID == identifier else { return }
                self.events?(.failed(message))
            }
        }
        self.loader = loader
        asset.resourceLoader.setDelegate(loader, queue: loader.queue)
        attach(AVPlayerItem(asset: asset), initialPositionMilliseconds: initialPositionMilliseconds)
    }

    public func load(url: URL, initialPositionMilliseconds: Int64) {
        loader = nil
        loadID = UUID()
        #if DEBUG
        // Offline acceptance simulation: cached local files remain playable,
        // but a remote stream fails exactly like a disconnected network.
        if E2ELaunch.isOffline, !url.isFileURL {
            // Fail closed: never leave the previous item loaded/playing.
            unload()
            events?(.failed("Offline (test simulation)"))
            return
        }
        #endif
        attach(AVPlayerItem(url: url), initialPositionMilliseconds: initialPositionMilliseconds)
    }

    private func attach(_ item: AVPlayerItem, initialPositionMilliseconds: Int64) {
        item.audioTimePitchAlgorithm = .timeDomain
        pendingSeek = nil
        player.replaceCurrentItem(with: item)
        events?(.loadingChanged(true))

        if initialPositionMilliseconds > 0 {
            seek(toMilliseconds: initialPositionMilliseconds)
        }

        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] item, _ in
            Task { @MainActor in
                guard let self, self.player.currentItem === item else { return }
                switch item.status {
                case .unknown:
                    break
                case .readyToPlay:
                    self.events?(.loadingChanged(false))
                case .failed:
                    // A failed item can leave timeControlStatus parked at
                    // .waitingToPlayAtSpecifiedRate, so the loading flag
                    // must be cleared explicitly — otherwise the UI spins
                    // forever on a track that will never play (just_audio
                    // lands in ProcessingState.idle on error).
                    self.events?(.failed(item.error?.localizedDescription ?? "load failed"))
                @unknown default:
                    break
                }
            }
        }
    }

    public func playImmediately() {
        player.defaultRate = desiredSpeed
        player.play()
        if desiredSpeed != 1.0 {
            player.rate = desiredSpeed
        }
    }

    public func pause() {
        player.pause()
    }

    public func unload() {
        loadID = UUID()
        loader = nil
        // The item-scoped status observation must not outlive its item.
        statusObservation?.invalidate()
        statusObservation = nil
        pendingSeek = nil
        player.replaceCurrentItem(with: nil)
    }

    public func seek(toMilliseconds: Int64) {
        let clamped = max(0, toMilliseconds)
        let target = CMTime(value: CMTimeValue(clamped), timescale: 1000)
        let tolerance = clamped == 0 ? CMTime.zero : CMTime(value: 50, timescale: 1000)
        let identifier = UUID()
        pendingSeek = (identifier, clamped)
        player.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.pendingSeek?.id == identifier else { return }
                self.pendingSeek = nil
                self.emitTick(at: self.player.currentTime())
            }
        }
    }

    public func setDesiredSpeed(_ speed: Float) {
        desiredSpeed = speed
        player.defaultRate = speed
        if player.timeControlStatus == .playing {
            player.rate = speed
        }
    }

    private func emitTick(at time: CMTime) {
        // CMTime is NaN/indefinite before an item's timeline exists.
        guard pendingSeek == nil, player.currentItem?.status == .readyToPlay else { return }
        let seconds = time.seconds
        guard seconds.isFinite, seconds >= 0 else { return }
        let position = Int64((seconds * 1000).rounded())
        events?(.positionTick(
            positionMilliseconds: position,
            bufferedMilliseconds: bufferedMilliseconds,
            durationMilliseconds: durationMilliseconds
        ))
    }
}
