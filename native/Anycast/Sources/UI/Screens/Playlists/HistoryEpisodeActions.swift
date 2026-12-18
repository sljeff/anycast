import UIKit
import AnycastKit

/// What a history row can do, shared by the History sheet and the Library's
/// Recently played: open Detail with Play / Remove, play, and prepare the
/// episode for its transcript.
@MainActor
enum HistoryEpisodeActions {

    /// Opens Detail for `episode` from `presenter`. Play replays it and then
    /// calls `didPlay`; Remove calls `remove` with the enclosure URL.
    static func presentDetail(
        _ episode: HistoryEpisodeRow,
        from presenter: UIViewController,
        context: UIContext,
        didPlay: @escaping () async -> Void,
        remove: @escaping (String) -> Void
    ) {
        let detailEpisode = DetailViewController.Episode(
            title: episode.title ?? "",
            channelTitle: episode.channelTitle ?? "",
            pubDateMilliseconds: episode.pubDate,
            durationMilliseconds: episode.duration,
            imageURL: episode.imageUrl,
            rssFeedURL: episode.rssFeedUrl ?? "",
            enclosureURL: episode.enclosureUrl ?? "",
            descriptionHTML: episode.description ?? ""
        )
        DetailViewController.present(
            from: presenter,
            episode: detailEpisode,
            actions: [
                EpisodeCardAction(
                    icon: AppIcons.play,
                    accessibilityLabel: "Play"
                ) {
                    Task {
                        await play(episode, context: context)
                        await didPlay()
                    }
                },
                EpisodeCardAction(
                    icon: AppIcons.remove,
                    accessibilityLabel: "Remove"
                ) {
                    guard let url = episode.enclosureUrl else { return }
                    remove(url)
                },
            ],
            htmlRenderer: HTMLContentRenderer(),
            shareLink: { rssFeedURL, enclosureURL in
                await context.api.createEpisodeShareV2(
                    rssFeedURL: rssFeedURL, enclosureURL: enclosureURL
                )
            },
            transcript: DetailTranscriptCoordinator(
                context: context,
                episode: detailEpisode,
                prepareEpisode: {
                    await prepareTranscriptEpisode(episode, context: context)
                }
            )
        )
    }

    /// Same insert as play, without starting audio.
    static func prepareTranscriptEpisode(
        _ episode: HistoryEpisodeRow, context: UIContext
    ) async -> PlaylistEpisodeRow? {
        guard let enclosureURL = episode.enclosureUrl, !enclosureURL.isEmpty else { return nil }
        return await queueHead(for: episode, context: context)
    }

    static func play(_ episode: HistoryEpisodeRow, context: UIContext) async {
        guard let row = await queueHead(for: episode, context: context) else { return }
        await context.playback.playByEpisode(row)
    }

    /// Puts `episode` at the head of the default playlist and returns the
    /// stored row (it keeps the saved progress).
    private static func queueHead(for episode: HistoryEpisodeRow, context: UIContext) async -> PlaylistEpisodeRow? {
        let playlistId = ChannelPlaylistLogic.defaultPlaylistID
        var row = PlaylistEpisodeRow(
            title: episode.title,
            description: episode.description,
            duration: episode.duration,
            enclosureUrl: episode.enclosureUrl,
            pubDate: episode.pubDate,
            imageUrl: episode.imageUrl,
            channelTitle: episode.channelTitle,
            rssFeedUrl: episode.rssFeedUrl,
            playlistId: playlistId
        )
        let repository = context.database.playlistRepository()
        try? await repository.insertOrUpdateByIndex(row, playlistId: playlistId, index: 0)
        if let stored = try? await repository.episode(byEnclosureURL: episode.enclosureUrl ?? "") {
            row = stored
        }
        return row
    }
}

/// Replays a kept moment: the episode starts at the moment's transcript
/// position. Alignment refinement captures an operation token and the
/// expected seek generation at initiation, validates them after every await,
/// revalidates the cached file/duration/transcript revision/session after
/// storing the resolved map, and falls back to the raw transcript offset
/// whenever the session changed or the user manually seeked.
@MainActor
enum MomentPlayback {

    private static var activeOperationID: UUID?

    static func play(_ moment: Moment, context: UIContext) async {
        let token = UUID()
        activeOperationID = token
        defer { finish(token) }
        let raw = max(0, moment.startMilliseconds)
        let initiationGeneration = context.playback.seekGeneration
        let sameEpisode = context.playback.currentEpisode?.enclosureUrl == moment.enclosureURL

        if sameEpisode {
            await context.playback.seek(Int64(raw))
            let expectedGeneration = initiationGeneration &+ 1
            guard isActive(token),
                  context.playback.seekGeneration == expectedGeneration,
                  context.playback.currentEpisode?.enclosureUrl == moment.enclosureURL
            else { return }
            await refineAlignedStart(
                moment, context: context, token: token,
                expectedSeekGeneration: expectedGeneration, raw: raw
            )
            return
        }

        let playlistId = ChannelPlaylistLogic.defaultPlaylistID
        var row = PlaylistEpisodeRow(
            title: moment.episodeTitle,
            enclosureUrl: moment.enclosureURL,
            imageUrl: moment.artworkURL,
            channelTitle: moment.showTitle,
            rssFeedUrl: moment.rssFeedURL,
            playlistId: playlistId
        )
        let repository = context.database.playlistRepository()
        try? await repository.insertOrUpdateByIndex(row, playlistId: playlistId, index: 0)
        guard isActive(token),
              context.playback.seekGeneration == initiationGeneration
        else { return }
        if let stored = try? await repository.episode(byEnclosureURL: moment.enclosureURL) {
            row = stored
        }
        guard isActive(token),
              context.playback.seekGeneration == initiationGeneration
        else { return }
        row.playedDuration = Int64(raw)
        await context.playback.playByEpisode(row)
        let expectedGeneration = initiationGeneration &+ 1
        guard isActive(token),
              context.playback.seekGeneration == expectedGeneration
        else { return }
        await refineAlignedStart(
            moment, context: context, token: token,
            expectedSeekGeneration: expectedGeneration, raw: raw
        )
    }

    private static func isActive(_ token: UUID) -> Bool {
        !Task.isCancelled && activeOperationID == token
    }

    private static func finish(_ token: UUID) {
        if activeOperationID == token { activeOperationID = nil }
    }

    /// Maps the canonical transcript start to the cached audio timeline at
    /// most once. The captured operation token + expected seek generation are
    /// revalidated after every await.
    private static func refineAlignedStart(
        _ moment: Moment,
        context: UIContext,
        token: UUID,
        expectedSeekGeneration: UInt64,
        raw: Int
    ) async {
        func baselineValid(sessionID: UUID) -> Bool {
            isActive(token)
                && context.playback.seekGeneration == expectedSeekGeneration
                && context.playback.mediaSession?.id == sessionID
                && context.playback.currentEpisode?.enclosureUrl == moment.enclosureURL
        }

        guard isActive(token),
              let sessionID = context.playback.mediaSession?.id,
              baselineValid(sessionID: sessionID)
        else { return }

        let subtitleRepository = context.database.subtitleRepository(wordStore: context.wordStore)
        guard let row = try? await subtitleRepository.get(byEnclosureURL: moment.enclosureURL)
        else { return }
        guard baselineValid(sessionID: sessionID) else { return }
        guard let payload = await subtitleRepository.loadWordPayload(for: row)
        else { return }
        guard baselineValid(sessionID: sessionID) else { return }
        guard let session = context.playback.mediaSession,
              let file = session.file,
              file.isCurrent,
              let request = AudioAlignmentStore.Request(
                  enclosure: moment.enclosureURL, payload: payload, session: session
              )
        else { return }

        let store = AudioAlignmentStore.shared
        guard let map = try? await store.resolve(request, api: context.api),
              baselineValid(sessionID: sessionID),
              file.isCurrent,
              context.playback.mediaSession?.file?.isCurrent == true
        else { return }

        await store.store(map, for: request)

        // Revalidate cached file, duration, transcript revision/payload, and
        // active session after store.store's await before any mapped seek.
        guard baselineValid(sessionID: sessionID),
              let activeSession = context.playback.mediaSession,
              activeSession.id == sessionID,
              activeSession.file == file,
              let activeFile = activeSession.file,
              activeFile.isCurrent,
              activeSession.durationMilliseconds == session.durationMilliseconds,
              activeSession.durationMilliseconds ?? 0 > 0
        else { return }
        guard let freshRow = try? await subtitleRepository.get(byEnclosureURL: moment.enclosureURL)
        else { return }
        guard let freshPayload = await subtitleRepository.loadWordPayload(for: freshRow)
        else { return }
        guard isActive(token),
              context.playback.seekGeneration == expectedSeekGeneration,
              let currentSession = context.playback.mediaSession,
              currentSession.id == sessionID,
              currentSession.enclosureURL == moment.enclosureURL,
              let currentFile = currentSession.file,
              currentFile.isCurrent,
              currentFile == file,
              let freshRequest = AudioAlignmentStore.Request(
                  enclosure: moment.enclosureURL, payload: freshPayload, session: currentSession
              ),
              freshRequest == request
        else { return }

        guard !map.isIdentity else { return }
        let mapped = max(0, map.transcriptToLocal(raw))
        guard mapped != raw,
              isActive(token),
              context.playback.seekGeneration == expectedSeekGeneration,
              context.playback.mediaSession?.id == sessionID
        else { return }
        await context.playback.seek(Int64(mapped))
    }
}
