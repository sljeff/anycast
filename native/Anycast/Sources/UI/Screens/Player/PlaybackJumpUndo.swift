import UIKit
import AnycastKit

/// The player's one jump grammar: tapping a transcript line, a chapter or a
/// timestamp in the notes seeks there and offers "Playing from 26:23 · Undo"
/// for a few seconds. This holds the last jump and its timeout; each page
/// does its own seek and shows the content in its status capsule.
@MainActor
final class PlaybackJumpUndo {

    /// Snapshot of playback and browse state captured before adopting a pinned
    /// transcript episode so Undo restores the prior episode, position, play
    /// state, and pinned browse target.
    struct PreviousPlayback: Equatable {
        var episode: PlaylistEpisodeRow?
        var playlistId: Int64?
        var positionMilliseconds: Int
        var isPlaying: Bool
        var pinnedTarget: TranscriptBrowseTarget
    }

    struct Jump: Equatable {
        let previousMilliseconds: Int
        let targetMilliseconds: Int
        var crossEpisode: PreviousPlayback? = nil
    }

    /// How long the Undo stays after a jump.
    static let seconds: TimeInterval = 4

    private(set) var current: Jump?
    private var crossEpisodeAdopt: ((Int?) async -> Bool)?
    /// Fires whenever `current` appears, changes or goes away.
    var onChange: (() -> Void)?

    private var timer: Timer?

    func record(from previousMilliseconds: Int, to targetMilliseconds: Int) {
        crossEpisodeAdopt = nil
        current = Jump(previousMilliseconds: previousMilliseconds, targetMilliseconds: targetMilliseconds)
        scheduleTimeout()
        onChange?()
    }

    func recordCrossEpisode(
        previous: PreviousPlayback,
        adopt: @escaping (Int?) async -> Bool,
        to targetMilliseconds: Int
    ) {
        crossEpisodeAdopt = adopt
        current = Jump(
            previousMilliseconds: previous.positionMilliseconds,
            targetMilliseconds: targetMilliseconds,
            crossEpisode: previous
        )
        scheduleTimeout()
        onChange?()
    }

    private func scheduleTimeout() {
        timer?.invalidate()
        let timer = Timer(timeInterval: Self.seconds, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.clear() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Clears and returns the jump to undo.
    func take() -> Jump? {
        takeWithAdopt()?.jump
    }

    /// Clears and returns the jump together with any cross-episode adopt handler.
    func takeWithAdopt() -> (jump: Jump, adopt: ((Int?) async -> Bool)?)? {
        guard let jump = current else {
            clear()
            return nil
        }
        let adopt = crossEpisodeAdopt
        clear()
        return (jump, adopt)
    }

    func clear() {
        timer?.invalidate()
        timer = nil
        crossEpisodeAdopt = nil
        guard current != nil else { return }
        current = nil
        onChange?()
    }

    /// The status capsule's "Playing from … · Undo" content, nil when idle.
    func capsuleContent(undo: @escaping () -> Void) -> TranscriptStatusCapsuleView.Content? {
        guard let current else { return nil }
        return .init(
            id: "undo-\(current.targetMilliseconds)",
            message: "Playing from \(LyricsTimestamp.string(milliseconds: current.targetMilliseconds))",
            action: ("Undo", undo)
        )
    }
}
