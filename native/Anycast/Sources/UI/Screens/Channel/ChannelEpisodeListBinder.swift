import UIKit
import AnycastKit

/// Covered Show cards with persistent, list-owned Play / Add / Details actions.
@MainActor
final class ChannelEpisodeListBinder {

    private unowned let owner: UIViewController
    private let context: UIContext
    private let viewModel: ChannelViewModel
    private let htmlRenderer: HTMLContentRenderer
    weak var actionController: ListActionController?
    private var pendingAdds: Set<String> = []

    /// Enclosure URLs known to sit in any playlist (isInPlaylists,
    /// states/playlist.dart) — refreshed on appear, after adds, and when the
    /// playback queue changes.
    private var playlistMembers: Set<String> = []
    private let observation = ObservationLoop()
    private let positionObservation = ObservationLoop()
    private let downloadObservation = ObservationLoop()
    private let transcriptObservation = ObservationLoop()

    // Per-episode relationship facts, each loaded in one batch per refresh
    // (never per cell) and keyed by enclosure URL.
    private var progressFacts: [String: PlayedProgress] = [:]
    private var diskDownloaded: Set<String> = [] { didSet { rebuildDownloaded() } }
    private var transcriptURLs: Set<String> = []
    private var translationURLs: Set<String> = []
    /// URLs whose download the live `cacheStates` map reports complete.
    private var liveCompleted: Set<String> = [] { didSet { rebuildDownloaded() } }
    /// diskDownloaded ∪ liveCompleted, rebuilt only when either changes.
    private var downloadedURLs: Set<String> = []
    /// Bumped when a facts refresh starts; a result whose number is no longer
    /// current was overtaken by a newer refresh and is dropped.
    private var factsGeneration = 0
    /// Last live position of the current episode, kept so the card that loses
    /// the marker shows where playback stopped before the saved row catches up.
    private var lastLive: (url: String, progress: PlayedProgress)?
    private var progressOverrides: [String: PlayedProgress] = [:]
    private var currentEpisodeRow: FeedEpisodeRow?
    private var lastCurrentURL: String?
    private var lastPlaying = false
    private var currentEpisodeInList = false
    private var lastCurrentMeta: ShowMeta?
    private var lastPositionPush: ContinuousClock.Instant?

    var onListContentChanged: (() -> Void)?
    /// Only these episodes (enclosure URLs) changed: the list reconfigures
    /// just their cards.
    var onItemsChanged: ((Set<String>) -> Void)?

    init(
        owner: UIViewController,
        context: UIContext,
        viewModel: ChannelViewModel,
        htmlRenderer: HTMLContentRenderer
    ) {
        self.owner = owner
        self.context = context
        self.viewModel = viewModel
        self.htmlRenderer = htmlRenderer
    }

    func startObservingPlayback() {
        lastCurrentURL = context.playback.currentEpisode?.enclosureUrl
        lastPlaying = context.playback.isPlaying
        observation.track(
            read: { [weak self] in
                guard let self else { return }
                _ = self.context.playback.currentEpisodeContent
                _ = self.context.playback.isPlaying
                _ = self.context.playback.isLoading
                _ = self.context.playback.queueEnclosureURLs
            },
            onChange: { [weak self] in
                self?.playbackChanged()
                self?.refreshGroup()
                self?.refreshFacts(includeDisk: false)
            }
        )
        // Position ticks reach only the current episode's card, at most 1 Hz.
        positionObservation.track(
            read: { [weak self] in _ = self?.context.playback.positionData },
            onChange: { [weak self] in self?.positionTicked() }
        )
        // A download finishing (or being removed) flips one card's mark;
        // progress ticks in between change nothing the Show card draws.
        downloadObservation.track(
            read: { [weak self] in _ = self?.context.playback.cacheStates },
            onChange: { [weak self] in self?.cacheStatesChanged() }
        )
        // A transcript (or translation) landing in the store.
        transcriptObservation.track(
            read: { [weak self] in _ = self?.context.subtitles.statuses },
            onChange: { [weak self] in self?.refreshFacts(includeDisk: false) }
        )
    }

    /// Full refresh (appear, new episode list): membership, progress,
    /// transcripts and the on-disk download set.
    func refreshPlaylistMembership() {
        refreshFacts(includeDisk: true)
    }

    private func refreshFacts(includeDisk: Bool) {
        Task { [weak self] in await self?.loadFacts(includeDisk: includeDisk) }
    }

    private func loadFacts(includeDisk: Bool) async {
        // Rebuild every set on each refresh: a union-only cache never
        // notices removals made elsewhere (playlist page, search page), so
        // the icon stayed "already in playlist" and the tap gate blocked
        // re-adding for the rest of the session. One batched query per
        // store instead of a DB read per episode.
        factsGeneration += 1
        let generation = factsGeneration
        let urls = viewModel.showEpisodes.compactMap(\.enclosureUrl)
        let before = factsSnapshot(urls)
        let database = context.database
        async let members = try? database.playlistRepository().playlistContainsURLs(urls)
        async let progress = try? database.playlistRepository().playedProgress(forURLs: urls)
        async let transcripts = try? database.subtitleRepository().enclosureURLs(in: urls)
        async let translations = try? database.translationRepository().enclosureURLs(in: urls)
        let loadedMembers = await members ?? []
        var loadedProgress = await progress ?? [:]
        let loadedTranscripts = await transcripts ?? []
        let loadedTranslations = await translations ?? []
        var loadedDisk: Set<String>?
        if includeDisk { loadedDisk = Set(await context.cacheStore.cachedURLs()) }
        guard generation == factsGeneration else { return }
        // A just-stopped episode's saved row may not have caught up yet.
        for (url, live) in progressOverrides
        where (loadedProgress[url]?.playedMilliseconds ?? 0) < live.playedMilliseconds {
            loadedProgress[url] = live
        }
        playlistMembers = loadedMembers
        progressFacts = loadedProgress
        transcriptURLs = loadedTranscripts
        translationURLs = loadedTranslations
        if let loadedDisk { diskDownloaded = loadedDisk }
        currentEpisodeRow = Self.row(in: viewModel.showEpisodes, url: context.playback.currentEpisode?.enclosureUrl)
        liveCompleted = Self.completed(context.playback.cacheStates)
        currentEpisodeInList = Self.contains(urls: urls, url: context.playback.currentEpisode?.enclosureUrl)

        let after = factsSnapshot(urls)
        let changed = Set(after.keys.filter { before[$0] != after[$0] })
        if !changed.isEmpty { onItemsChanged?(changed) }
        refreshGroup()
    }

    private func factsSnapshot(_ urls: [String]) -> [String: ShowCardMetaMapper.Facts] {
        var result: [String: ShowCardMetaMapper.Facts] = [:]
        for url in urls where result[url] == nil { result[url] = facts(for: url) }
        return result
    }

    func facts(for url: String) -> ShowCardMetaMapper.Facts {
        ShowCardMetaMapper.facts(
            url: url, members: playlistMembers, progress: progressFacts,
            downloaded: downloadedURLs,
            transcripts: transcriptURLs, translations: translationURLs
        )
    }

    private func rebuildDownloaded() {
        downloadedURLs = diskDownloaded.union(liveCompleted)
    }

    private static func row(in episodes: [FeedEpisodeRow], url: String?) -> FeedEpisodeRow? {
        guard let url, !url.isEmpty else { return nil }
        return episodes.first { $0.enclosureUrl == url }
    }

    nonisolated private static func completed(_ states: [String: Double]) -> Set<String> {
        Set(states.filter { $0.value >= 1 }.keys)
    }

    private static func contains(urls: [String], url: String?) -> Bool {
        guard let url, !url.isEmpty else { return false }
        return urls.contains(url)
    }

    // MARK: - Live state → affected cards

    /// The current episode or play/pause changed: only the card that lost the
    /// marker and the card that gained it reconfigure.
    private func playbackChanged() {
        let playback = context.playback
        let url = playback.currentEpisode?.enclosureUrl
        let playing = playback.isPlaying
        var changed: Set<String> = []
        if url != lastCurrentURL {
            if let lastCurrentURL { changed.insert(lastCurrentURL) }
            if let url { changed.insert(url) }
            if let outgoing = lastCurrentURL, let live = lastLive, live.url == outgoing {
                // Show where playback stopped until the saved row catches up.
                progressFacts[outgoing] = live.progress
                progressOverrides[outgoing] = live.progress
                scheduleOverrideExpiry(for: outgoing)
            }
            lastLive = nil
            lastCurrentURL = url
            currentEpisodeRow = Self.row(in: viewModel.showEpisodes, url: url)
            currentEpisodeInList = currentEpisodeRow != nil
            lastCurrentMeta = nil
        }
        if playing != lastPlaying {
            lastPlaying = playing
            if let url { changed.insert(url) }
        }
        if !changed.isEmpty { onItemsChanged?(changed) }
    }

    /// Drops the override once the saved row has had time to land, then
    /// reloads so the stored value takes over.
    private func scheduleOverrideExpiry(for url: String) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self else { return }
            progressOverrides[url] = nil
            refreshFacts(includeDisk: false)
        }
    }

    /// Live position of the current episode, checked at most once a second
    /// (every check, not only every push); skipped while the card would read
    /// the same (time left in minutes, meter in 1/36ths).
    private func positionTicked() {
        guard currentEpisodeInList, let url = context.playback.currentEpisode?.enclosureUrl else { return }
        let now = ContinuousClock.now
        if let last = lastPositionPush, now - last < .seconds(1) { return }
        lastPositionPush = now
        let position = context.playback.positionData
        if position.positionMilliseconds > 0 {
            lastLive = (url, PlayedProgress(
                playedMilliseconds: position.positionMilliseconds,
                durationMilliseconds: position.durationMilliseconds > 0 ? position.durationMilliseconds : nil
            ))
        }
        if currentEpisodeRow?.enclosureUrl != url {
            currentEpisodeRow = Self.row(in: viewModel.showEpisodes, url: url)
        }
        guard let episode = currentEpisodeRow else { return }
        let meta = showMeta(for: episode)
        guard meta != lastCurrentMeta else { return }
        lastCurrentMeta = meta
        onItemsChanged?([url])
    }

    private func cacheStatesChanged() {
        let states = context.playback.cacheStates
        let completed = Self.completed(states)
        let flipped = completed.symmetricDifference(liveCompleted)
        // A completed download the service no longer tracks was deleted
        // (cache cleared, episode removed): it must not linger as downloaded
        // from the on-disk set.
        let removed = liveCompleted.filter { states[$0] == nil }
        if !removed.isEmpty { diskDownloaded.subtract(removed) }
        liveCompleted = completed
        guard !flipped.isEmpty else { return }
        let listed = Set(viewModel.showEpisodes.compactMap(\.enclosureUrl))
        let changed = flipped.intersection(listed)
        if !changed.isEmpty { onItemsChanged?(changed) }
    }

    func showMeta(for episode: FeedEpisodeRow) -> ShowMeta {
        let url = episode.enclosureUrl ?? ""
        let playback = context.playback
        let isCurrent = !url.isEmpty && playback.currentEpisode?.enclosureUrl == url
        let position = playback.positionData
        return ShowCardMetaMapper.meta(
            pubDateMilliseconds: episode.pubDate,
            feedDurationMilliseconds: episode.duration,
            facts: facts(for: url),
            live: ShowCardMetaMapper.Live(
                isCurrent: isCurrent,
                positionMilliseconds: isCurrent ? position.positionMilliseconds : 0,
                durationMilliseconds: isCurrent ? position.durationMilliseconds : 0
            )
        )
    }

    /// The row's long-press menu: Play / Pause, then Add to playlist (or a
    /// disabled "In playlist" — the channel-page inPlaylist guard).
    func menu(for episode: FeedEpisodeRow) -> UIMenu {
        let enclosureURL = episode.enclosureUrl ?? ""
        let playing = !enclosureURL.isEmpty && context.playback.isPlayingEpisode(enclosureURL)
        let inPlaylist = playlistMembers.contains(enclosureURL)
        let play = UIAction(
            title: playing ? "Pause" : "Play",
            image: playing ? AppIcons.pause : AppIcons.play
        ) { [weak self] _ in self?.playTapped(episode) }
        let add = inPlaylist
            ? UIAction(title: "In playlist", image: AppIcons.addedToList, attributes: .disabled) { _ in }
            : UIAction(title: "Add to playlist", image: AppIcons.addToList) { [weak self] _ in
                self?.addTapped(episode)
            }
        return UIMenu(children: [play, add])
    }

    // MARK: - Cell configuration

    func register(in collectionView: UICollectionView) {
        collectionView.register(EpisodeCardCell.self, forCellWithReuseIdentifier: EpisodeCardCell.reuseIdentifier)
    }

    /// `actionID` is the row's list-action identity — nil for a duplicate
    /// enclosure URL, whose row then toggles nothing and carries no gap.
    func configure(
        cell: EpisodeCardCell,
        episode: FeedEpisodeRow,
        actionID: String?,
        at indexPath: IndexPath,
        in collectionView: UICollectionView
    ) {
        let enclosureURL = episode.enclosureUrl ?? ""
        let inPlaylist = playlistMembers.contains(enclosureURL)
        let playback = context.playback
        let isCurrent = !enclosureURL.isEmpty && playback.currentEpisode?.enclosureUrl == enclosureURL
        let meta = showMeta(for: episode)
        if isCurrent { lastCurrentMeta = meta }

        let content = EpisodeCardContent(
            title: episode.title ?? "",
            channelTitle: episode.channelTitle ?? viewModel.channel.title ?? "",
            rightText: Self.rightText(for: episode),
            descriptionHTML: nil,
            imageURL: episode.imageUrl ?? viewModel.channel.imageUrl,
            showsChannel: false,
            layout: .show,
            inPlaylist: inPlaylist,
            nowPlaying: isCurrent ? (playback.isPlaying ? .playing : .paused) : .none,
            showMeta: meta,
            accessibilityIdentity: "channel-episode-\(OpaqueIdentity.digest(enclosureURL))"
        )
        cell.configure(content, actions: detailActions(for: episode))
        cell.onCardTap = { [weak self] in
            guard let actionID else { return }
            self?.actionController?.toggle(id: actionID)
        }
        cell.onCoverTap = { [weak self] in self?.presentDetail(episode: episode) }
        actionController?.reapplyGap(to: cell, id: actionID ?? "")
    }

    func groupItems(for episode: FeedEpisodeRow) -> [ListActionItem] {
        let inPlaylist = playlistMembers.contains(episode.enclosureUrl ?? "")
        return [
            ListActionItem(id: "play", content: .icon(AppIcons.play), accessibilityLabel: "Play") { [weak self] in
                self?.playTapped(episode)
            },
            ListActionItem(id: "add", content: .icon(inPlaylist ? AppIcons.addedToList : AppIcons.addToList),
                           accessibilityLabel: inPlaylist ? "In playlist" : "Add to playlist") { [weak self] in
                self?.addTapped(episode)
            },
            ListActionItem(id: "details", content: .title("Details"), accessibilityLabel: "Details") { [weak self] in
                self?.presentDetail(episode: episode)
            },
        ]
    }

    func refreshGroup() {
        guard let controller = actionController, let id = controller.selectedID else { return }
        ShowEpisodeActionGroup.refresh(
            controller, playback: context.playback, inPlaylist: playlistMembers.contains(id)
        )
    }

    /// Card right text: "{relative date} · {duration}" (shared episode
    /// meta); a nil pubDate omits the date instead of the Dart `pubDate!`
    /// crash (K4 family).
    nonisolated static func rightText(for episode: FeedEpisodeRow) -> String {
        RelativeTimeFormatter.dateAndDuration(
            pubDateMilliseconds: episode.pubDate, durationMilliseconds: episode.duration
        )
    }

    // MARK: - Actions (channel.dart:137-186 / 831-880)

    private func playTapped(_ episode: FeedEpisodeRow) {
        guard let enclosureURL = episode.enclosureUrl, !enclosureURL.isEmpty else { return }
        if context.playback.isPlayingEpisode(enclosureURL) {
            context.playback.pause()
            onListContentChanged?()
            return
        }
        Task { [weak self] in
            guard let row = await self?.addToTop(episode) else { return }
            await self?.context.playback.playByEpisode(row)
        }
    }

    /// addToTop(1, ep) then playByEpisode (channel.dart:143-149). Also the
    /// "Latest Episode" path (channel.dart:506-512).
    func addToTop(_ episode: FeedEpisodeRow) async -> PlaylistEpisodeRow? {
        guard !Task.isCancelled, let enclosureURL = episode.enclosureUrl else { return nil }
        let row = ChannelPlaylistLogic.playlistRow(from: episode, playlistId: ChannelPlaylistLogic.defaultPlaylistID)
        let repository = context.database.playlistRepository()
        try? await repository.insertOrUpdateByIndex(
            row, playlistId: ChannelPlaylistLogic.defaultPlaylistID, index: 0
        )
        guard !Task.isCancelled else { return nil }
        if let stored = try? await repository.episode(byEnclosureURL: enclosureURL) {
            return stored
        }
        return row
    }

    private func addTapped(_ episode: FeedEpisodeRow) {
        
        guard let url = episode.enclosureUrl, !url.isEmpty,
              ChannelPlaylistGate.action(inPlaylist: playlistMembers.contains(url)) != .blocked,
              pendingAdds.insert(url).inserted else { return }
        Task { [weak self] in
            guard let self else { return }
            defer { pendingAdds.remove(url) }
            await insertIntoPlaylist(episode)
        }
    }

    /// addToPlaylist(1, ep) (states/feed_episode.dart:80-105).
    private func insertIntoPlaylist(_ episode: FeedEpisodeRow) async {
        guard let enclosureURL = episode.enclosureUrl else { return }
        let row = ChannelPlaylistLogic.playlistRow(from: episode, playlistId: ChannelPlaylistLogic.defaultPlaylistID)
        let repository = context.database.playlistRepository()
        let index = ChannelPlaylistLogic.addToPlaylistIndex(
            currentPlaylistId: context.playback.currentPlaylistId,
            targetPlaylistId: ChannelPlaylistLogic.defaultPlaylistID,
            currentEnclosureURL: context.playback.currentEpisode?.enclosureUrl,
            episodeEnclosureURL: enclosureURL
        )
        if let index {
            do {
                try await repository.insertOrUpdateByIndex(
                    row, playlistId: ChannelPlaylistLogic.defaultPlaylistID, index: index
                )
                playlistMembers.insert(enclosureURL)
            } catch {
                // A failed write must not flip the icon to the added
                // variant — keep the pre-tap membership so the add can be
                // retried.
            }
        } else {
            // nil index = the episode already is the playing queue head —
            // a member without another write.
            playlistMembers.insert(enclosureURL)
        }
        if context.playback.currentPlaylistId == ChannelPlaylistLogic.defaultPlaylistID {
            await context.playback.reloadQueue()
        }
        onListContentChanged?()
        refreshGroup()
    }

    // MARK: - Detail (cover tap, card.dart:129-138)

    func presentDetail(episode: FeedEpisodeRow) {
        guard let enclosureURL = episode.enclosureUrl else { return }
        let detailEpisode = DetailViewController.Episode(
            title: episode.title ?? "",
            channelTitle: episode.channelTitle ?? viewModel.channel.title ?? "",
            pubDateMilliseconds: episode.pubDate,
            durationMilliseconds: episode.duration,
            imageURL: episode.imageUrl,
            rssFeedURL: viewModel.rssFeedURL,
            enclosureURL: enclosureURL,
            descriptionHTML: episode.description ?? ""
        )
        // The same card actions render inside Detail (card.dart:115).
        DetailViewController.present(
            from: owner,
            episode: detailEpisode,
            actions: detailActions(for: episode),
            htmlRenderer: htmlRenderer,
            openChannel: { [weak self] reference in
                guard let self else { return }
                // Detail stays open; the channel stacks on top (03 §10.1).
                let seed = SubscriptionRow(rssFeedUrl: reference.rssFeedURL, title: reference.title)
                ChannelViewController.present(
                    from: self.owner.topMostPresented(),
                    context: self.context,
                    rssFeedURL: reference.rssFeedURL,
                    seed: seed
                )
            },
            shareLink: { [weak self] rssFeedURL, enclosureURL in
                await self?.context.api.createEpisodeShareV2(
                    rssFeedURL: rssFeedURL, enclosureURL: enclosureURL
                )
            },
            transcript: DetailTranscriptCoordinator(
                context: context,
                episode: detailEpisode,
                prepareEpisode: { [weak self] in
                    guard let self else { return nil }
                    return await self.addToTop(episode)
                }
            )
        )
    }

    private func detailActions(for episode: FeedEpisodeRow) -> [EpisodeCardAction] {
        [
            EpisodeCardAction(
                icon: AppIcons.play,
                accessibilityLabel: "Play"
            ) { [weak self] in
                self?.playTapped(episode)
            },
            EpisodeCardAction(
                icon: AppIcons.addToList,
                accessibilityLabel: "Add to playlist"
            ) { [weak self] in
                self?.addTapped(episode)
            },
        ]
    }
}
