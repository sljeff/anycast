import Foundation

/// Immutable episode metadata carried by a playback transition snapshot.
public struct PlaybackEpisodeSnapshot: Equatable, Sendable {
    public let enclosureURL: String?
    public let rssFeedURL: String?
    public let showTitle: String?
    public let episodeTitle: String?
    public let artworkURL: String?
    public let durationMilliseconds: Int64?

    public init(
        enclosureURL: String?,
        rssFeedURL: String?,
        showTitle: String?,
        episodeTitle: String?,
        artworkURL: String?,
        durationMilliseconds: Int64?
    ) {
        self.enclosureURL = enclosureURL
        self.rssFeedURL = rssFeedURL
        self.showTitle = showTitle
        self.episodeTitle = episodeTitle
        self.artworkURL = artworkURL
        self.durationMilliseconds = durationMilliseconds
    }

    public init(episode: PlaylistEpisodeRow) {
        self.init(
            enclosureURL: episode.enclosureUrl,
            rssFeedURL: episode.rssFeedUrl,
            showTitle: episode.channelTitle,
            episodeTitle: episode.title,
            artworkURL: episode.imageUrl,
            durationMilliseconds: episode.duration
        )
    }
}

/// Ordered, immutable playback transition snapshot emitted synchronously
/// before `currentEpisode` changes (and before the asynchronous completed
/// queue-head removal). The listening collector consumes this stream rather
/// than polling mutable playback state.
public struct PlaybackSnapshot: Equatable, Sendable {
    public enum Reason: String, Equatable, Sendable {
        case audibleBegan
        case paused
        case buffering
        case speedChanged
        case episodeChanged
        case completed
        case backgrounded
    }

    public let sequence: UInt64
    public let reason: Reason
    public let previousEpisode: PlaybackEpisodeSnapshot?
    public let currentEpisode: PlaybackEpisodeSnapshot?
    public let mediaSessionID: UUID?
    /// Monotonic uptime in seconds at the transition.
    public let monotonicUptime: TimeInterval
    public let positionMilliseconds: Int64
    public let speed: Float
    public let isAudible: Bool

    public var monotonicUptimeSeconds: TimeInterval { monotonicUptime }
    public var playbackRate: Double { Double(speed) }

    public init(
        sequence: UInt64,
        reason: Reason,
        previousEpisode: PlaybackEpisodeSnapshot?,
        currentEpisode: PlaybackEpisodeSnapshot?,
        mediaSessionID: UUID?,
        monotonicUptime: TimeInterval,
        positionMilliseconds: Int64,
        speed: Float,
        isAudible: Bool
    ) {
        self.sequence = sequence
        self.reason = reason
        self.previousEpisode = previousEpisode
        self.currentEpisode = currentEpisode
        self.mediaSessionID = mediaSessionID
        self.monotonicUptime = monotonicUptime
        self.positionMilliseconds = max(0, positionMilliseconds)
        self.speed = speed
        self.isAudible = isAudible
    }
}
