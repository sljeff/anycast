import UIKit
import Testing
import AnycastKit
@testable import Anycast

/// Tests for batch S1 search, browse, and fix-round regressions:
/// - Moment source `rssFeedURL` resolution and URL trimming;
/// - Target timestamp → spoken line index & 30% detached anchor scroll;
/// - Stale find range safety across shorter translation reloads (Finding 1);
/// - Cross-episode single-seek adoption & Undo restoring prior episode,
///   position, play state, and pinned browse target (Finding 2);
/// - Resetting `pendingBrowseLaunch`, find/browse/jumpUndo on non-ready status,
///   container close, re-pin, disappear keyboard dismiss, and whitespace-only
///   queries (Finding 5);
/// - In-page empty find copy `"No matches"` and accessibility labels (Findings 7 & 8).
@MainActor
struct TranscriptSearchAndBrowseTests {

    // MARK: - Item 1 & Finding 3: Moment source rssFeedURL & trimmed URL comparison

    @Test("resolveMomentSource uses pinned rssFeedURL and trims enclosure URLs consistently")
    func momentSourceUsesPinnedRSSFeedURL() {
        let pinned = TranscriptBrowseTarget(
            enclosureURL: "  https://example.test/pinned.mp3 \n",
            rssFeedURL: "https://example.test/pinned-feed.xml",
            title: "897: Secret Formula",
            channelTitle: "This American Life",
            imageURL: "https://example.test/pinned.jpg"
        )
        let playing = PlaylistEpisodeRow(
            title: "901: Is Your Blue My Blue?",
            enclosureUrl: " https://example.test/playing.mp3 ",
            imageUrl: "https://example.test/playing.jpg",
            channelTitle: "Other Show",
            rssFeedUrl: "https://example.test/other-feed.xml",
            playlistId: 1
        )

        let resolvedPinned = SubtitlesPageViewController.resolveMomentSource(
            loadedURL: "https://example.test/pinned.mp3",
            pinned: pinned,
            currentEpisode: playing
        )
        #expect(resolvedPinned == SubtitlesPageViewController.MomentSource(
            enclosureURL: "https://example.test/pinned.mp3",
            rssFeedURL: "https://example.test/pinned-feed.xml",
            episodeTitle: "897: Secret Formula",
            showTitle: "This American Life",
            artworkURL: "https://example.test/pinned.jpg"
        ))

        // Unpinned falls back to the playing episode's rssFeedUrl even when padded with whitespace.
        let resolvedPlaying = SubtitlesPageViewController.resolveMomentSource(
            loadedURL: "https://example.test/playing.mp3",
            pinned: nil,
            currentEpisode: playing
        )
        #expect(resolvedPlaying?.rssFeedURL == "https://example.test/other-feed.xml")

        // Blank rssFeedURL strings normalize to nil rather than persisting "".
        let blankFeedPinned = TranscriptBrowseTarget(
            enclosureURL: "https://example.test/pinned.mp3",
            rssFeedURL: "   ",
            title: "Untitled"
        )
        let resolvedBlank = SubtitlesPageViewController.resolveMomentSource(
            loadedURL: "https://example.test/pinned.mp3",
            pinned: blankFeedPinned,
            currentEpisode: nil
        )
        #expect(resolvedBlank?.rssFeedURL == nil)

        // Mismatched loadedURL returns nil.
        #expect(SubtitlesPageViewController.resolveMomentSource(
            loadedURL: "https://example.test/unknown.mp3",
            pinned: pinned,
            currentEpisode: playing
        ) == nil)
    }

    #if DEBUG
    @Test("Pinned SubtitlesPageViewController records rssFeedURL when keeping a moment")
    func pinnedControllerKeepsMomentWithRSSFeedURL() async throws {
        guard let context = await Self.liveUIContext() else { return }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("pinned-moment-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let momentsDatabase = try await AppDatabase.openAt(
            directory.appendingPathComponent("anycast.db"), localeIdentifier: "en_US"
        )
        defer { try? momentsDatabase.queue.close() }
        let momentsRepository = momentsDatabase.momentRepository()
        let ownerScope = context.auth.currentUID ?? ""

        let episode = DetailViewController.Episode(
            title: "897: Secret Formula",
            channelTitle: "This American Life",
            imageURL: "https://example.test/cover.jpg",
            rssFeedURL: "https://example.test/tal.xml",
            enclosureURL: "demo://t5"
        )
        let coordinator = DetailTranscriptCoordinator(
            context: context,
            episode: episode,
            prepareEpisode: { nil }
        )
        let target = coordinator.makeBrowseTarget(
            targetMilliseconds: 12_000,
            highlightQuery: "demo"
        )
        #expect(target.rssFeedURL == "https://example.test/tal.xml")
        #expect(target.targetMilliseconds == 12_000)
        #expect(target.highlightQuery == "demo")

        let page = SubtitlesPageViewController(
            context: context,
            momentRepository: momentsRepository,
            momentWriteQueue: MomentsWriteQueue(
                repository: momentsRepository,
                auth: context.auth,
                importGate: context.momentsImportGate
            )
        )
        page.pinTranscript(target, adopt: { _ in false })
        page.loadViewIfNeeded()
        page.activateDemoDocument()

        #expect(page.momentSource()?.rssFeedURL == "https://example.test/tal.xml")
        let spokenIndex = try #require(page.demoLines.firstIndex { !$0.text.isEmpty })
        page.toggleMoment(at: spokenIndex)

        for _ in 0..<100 {
            let rows = (try? await momentsRepository.listActive(ownerScope: ownerScope)) ?? []
            if !rows.isEmpty { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let kept = try #require(try await momentsRepository.listActive(ownerScope: ownerScope).first)
        #expect(kept.rssFeedUrl == "https://example.test/tal.xml")
        #expect(kept.episodeTitle == "897: Secret Formula")
        #expect(kept.showTitle == "This American Life")
    }
    #endif

    // MARK: - Item 2: Target time → line index & 30% detached anchor

    @Test("targetLineIndex maps timestamps to spoken lines and skips blank LRC spacers")
    func targetTimeToLineIndex() {
        let segments = [
            SubtitleSegment(start: 2.0, end: 5.0, text: "Opening line"),
            SubtitleSegment(start: 5.0, end: 9.0, text: "Shared stamp with spacer"),
            SubtitleSegment(start: 12.0, end: 16.0, text: "After a three-second silence"),
        ]
        let lines = LyricDocument.parse(mainLRC: LRC.render(segments: segments), translationLRC: nil)
        #expect(lines.count == 6)
        #expect(lines[1].text.isEmpty && lines[1].startMilliseconds == 5_000)
        #expect(lines[2].text == "Shared stamp with spacer" && lines[2].startMilliseconds == 5_000)

        #expect(LyricDocument.targetLineIndex(lines: lines, targetMilliseconds: 0) == 0)
        #expect(LyricDocument.targetLineIndex(lines: lines, targetMilliseconds: 5_000) == 2)
        #expect(LyricDocument.targetLineIndex(lines: lines, targetMilliseconds: 7_400) == 2)
        #expect(LyricDocument.targetLineIndex(lines: lines, targetMilliseconds: 10_500) == 2)
        #expect(LyricDocument.targetLineIndex(lines: lines, targetMilliseconds: 12_000) == 4)
        #expect(LyricDocument.targetLineIndex(lines: lines, targetMilliseconds: 99_000) == 4)

        #expect(LyricDocument.targetLineIndex(lines: [], targetMilliseconds: 1_000) == nil)
        let blanksOnly = [LyricLine(startMilliseconds: 1_000, text: "   ", translation: nil)]
        #expect(LyricDocument.targetLineIndex(lines: blanksOnly, targetMilliseconds: 1_000) == nil)
    }

    @Test("Detaching and scrolling to a target line places it at the 30% anchor without seeking activeIndex")
    func targetScrollPlacesLineAtThirtyPercentAnchor() throws {
        let lyrics = LyricsView()
        let window = LyricsViewScrollTests.mount(lyrics, size: CGSize(width: 402, height: 420))
        defer { window.isHidden = true }

        let lines = LyricsViewScrollTests.makeLines(120)
        lyrics.updateDocument(lines: lines, positionMilliseconds: lines[2].startMilliseconds)
        lyrics.detachFollowing()
        lyrics.scrollToLine(45, animated: false)
        window.layoutIfNeeded()

        #expect(!lyrics.isFollowing)
        #expect(lyrics.activeIndex == 2, "scrolling to a target line must not move playback activeIndex")

        let attrs = try #require(lyrics.collectionView.layoutAttributesForItem(at: IndexPath(item: 45, section: 0)))
        let anchorInViewport = (attrs.frame.minY + attrs.frame.height * LyricsView.activeAnchorFraction)
            - lyrics.collectionView.contentOffset.y
        #expect(abs(anchorInViewport - lyrics.collectionView.bounds.height * LyricsView.activeAnchorFraction) < 1)
    }

    // MARK: - Finding 1: Stale find ranges across shorter translation reloads

    @Test("Reloading transcript with shorter or missing translations never applies stale String.Index ranges")
    func reloadWithShorterTranslationsNeverAppliesStaleRanges() {
        let lyrics = LyricsView()
        let window = LyricsViewScrollTests.mount(lyrics, size: CGSize(width: 402, height: 420))
        defer { window.isHidden = true }

        let longLines = (0..<12).map { index in
            LyricLine(
                startMilliseconds: index * 4_000,
                text: "Line \(index): Family history from Harbin.",
                translation: "第 \(index) 行：这本漫长的药房笔记本在末尾位置记录了独家草本秘密配方。"
            )
        }
        var find = TranscriptFindState()
        find.update(lines: longLines, query: "配方", display: TranscriptDisplayPreferences(mode: .bilingual))
        lyrics.updateDocument(lines: longLines, positionMilliseconds: 0, findState: find)
        window.layoutIfNeeded()
        #expect(find.matches.count == longLines.count)

        // 1. Direct `updateDocument` with much shorter translations clears stale findState before reloadData().
        let shorterLines = (0..<12).map { index in
            LyricLine(
                startMilliseconds: index * 4_000,
                text: "Line \(index): Short.",
                translation: index == 1 ? "新配方" : "短译"
            )
        }
        lyrics.updateDocument(lines: shorterLines, positionMilliseconds: 0)
        window.layoutIfNeeded()

        // 2. Even if an un-updated `find` state is queried against a shorter `LyricLine`,
        // `highlight(forLine:line:)` recomputes UTF-16 NSRanges live on the new text instead of crashing.
        #expect(find.highlight(forLine: 0, line: shorterLines[0]) == nil)
        let recomputed = find.highlight(forLine: 1, line: shorterLines[1])
        #expect(recomputed?.translationRanges == [NSRange(location: 1, length: 2)])

        // 3. Recomputing `find` before `updateDocument(..., findState:)` updates highlights cleanly in one pass.
        find.update(lines: shorterLines, query: "配方", display: TranscriptDisplayPreferences(mode: .bilingual))
        lyrics.updateDocument(lines: shorterLines, positionMilliseconds: 0, findState: find)
        window.layoutIfNeeded()
        #expect(find.matches.map(\.lineIndex) == [1])
    }

    @Test("Find highlight on an active line preserves the V2 word-level spoken/unspoken foreground alpha split")
    func activeLineFindHighlightPreservesWordAlphaSplit() throws {
        let line = LyricLine(
            startMilliseconds: 0,
            endMilliseconds: 3_000,
            text: "Hello world podcast",
            translation: nil
        )
        // Highlight spans "world" (UTF-16 range 6..<11), while spokenCharacters = 8 ("Hello wo") splits right across it.
        let highlight = TranscriptLineHighlight(
            textRanges: [NSRange(location: 6, length: 5)],
            translationRanges: [],
            isCurrentMatch: true
        )
        let rendered = LyricsTextStyling.attributedText(
            for: line,
            state: .active(spokenCharacters: 8),
            highlight: highlight,
            traits: nil
        )
        let spokenColor = try #require(rendered.attribute(.foregroundColor, at: 6, effectiveRange: nil) as? UIColor)
        let unspokenColor = try #require(rendered.attribute(.foregroundColor, at: 9, effectiveRange: nil) as? UIColor)
        let bgColor = try #require(rendered.attribute(.backgroundColor, at: 9, effectiveRange: nil) as? UIColor)

        var spokenAlpha: CGFloat = 0
        var unspokenAlpha: CGFloat = 0
        spokenColor.getRed(nil, green: nil, blue: nil, alpha: &spokenAlpha)
        unspokenColor.getRed(nil, green: nil, blue: nil, alpha: &unspokenAlpha)

        #expect(abs(spokenAlpha - 1.0) < 0.01)
        #expect(abs(unspokenAlpha - LyricsTextStyling.activeRestAlpha) < 0.01)
        #expect(bgColor.cgColor.alpha > 0)
    }

    // MARK: - Finding 2: Cross-episode single-seek adoption & Undo restoration (logic level)

    @Test("Cross-episode adoption starts directly at target time in one seek and Undo restores episode, position, play state, and browse target")
    func crossEpisodeSingleSeekAdoptAndUndoLogic() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("cross-episode-undo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let database = try await AppDatabase.openAt(
            directory.appendingPathComponent("anycast.db"),
            localeIdentifier: "en_US"
        )
        let settings = try await database.settingsRepository().load()
        let engine = SpyPlaybackEngine()
        let playback = PlaybackService(
            engine: engine,
            cache: NoopEpisodeCache(),
            store: DatabasePlaybackStore(database: database),
            settings: settings,
            session: AudioSessionController(backend: NoopAudioSessionBackend()),
            nowPlaying: NowPlayingController(artworkProvider: NoopArtworkProvider())
        )
        let playlist = database.playlistRepository()
        let playlistId: Int64 = 1

        let urlA = "https://example.test/episode-a.mp3"
        let urlB = "https://example.test/episode-b.mp3"
        var episodeA = PlaylistEpisodeRow(
            title: "Episode A",
            enclosureUrl: urlA,
            channelTitle: "Show A",
            rssFeedUrl: "https://example.test/feed-a.xml",
            playlistId: playlistId
        )
        episodeA.playedDuration = 1_500_000 // 25:00
        try await playlist.insertOrUpdateByIndex(episodeA, playlistId: playlistId, index: 0)
        try await playlist.updatePlayedDuration(1_500_000, byEnclosureURL: urlA)
        await playback.playByEpisode(episodeA)
        await playback.flushStoreWrites()

        #expect(playback.currentEpisode?.enclosureUrl == urlA)
        #expect(playback.positionData.positionMilliseconds == 1_500_000)
        #expect(playback.isPlaying)

        // Prepare closure for pinned Episode B (unheard, saved playedDuration == 0).
        let prepareB: () async -> PlaylistEpisodeRow? = {
            let row = PlaylistEpisodeRow(
                title: "Episode B",
                enclosureUrl: urlB,
                channelTitle: "Show B",
                rssFeedUrl: "https://example.test/feed-b.xml",
                playlistId: playlistId
            )
            try? await playlist.insertOrUpdateByIndex(row, playlistId: playlistId, index: 0)
            return try? await playlist.episode(byEnclosureURL: urlB)
        }

        let browseB = TranscriptBrowseTarget(
            enclosureURL: urlB,
            rssFeedURL: "https://example.test/feed-b.xml",
            title: "Episode B",
            channelTitle: "Show B"
        )
        let jumpUndo = PlaybackJumpUndo()

        // --- Case 1: Episode A was PLAYING at 25:00; tap line at 18:42 (1_122_000 ms) on Episode B ---
        engine.resetRecordedCalls()
        let snapshotPlaying = PlaybackJumpUndo.PreviousPlayback(
            episode: playback.currentEpisode,
            playlistId: playback.currentPlaylistId,
            positionMilliseconds: Int(playback.positionData.positionMilliseconds),
            isPlaying: playback.isPlaying,
            pinnedTarget: browseB
        )
        let adoptHandler: (Int?) async -> Bool = { startMs in
            await DetailTranscriptCoordinator.loadPrepared(
                prepare: prepareB,
                playlist: playlist,
                playback: playback,
                autoplay: true,
                startMilliseconds: startMs
            )
        }

        let adopted = await adoptHandler(1_122_000)
        await playback.flushStoreWrites()
        #expect(adopted)
        // Must load Episode B directly at 18:42 with ONE initial load and ZERO extra seek calls.
        #expect(engine.loadCalls == [.init(url: URL(string: urlB)!, initialPositionMilliseconds: 1_122_000)])
        #expect(engine.seekCalls.isEmpty)
        #expect(playback.currentEpisode?.enclosureUrl == urlB)
        #expect(playback.positionData.positionMilliseconds == 1_122_000)
        #expect(playback.isPlaying)

        jumpUndo.recordCrossEpisode(previous: snapshotPlaying, adopt: adoptHandler, to: 1_122_000)
        let takenPlaying = try #require(jumpUndo.takeWithAdopt())
        let restoredOrigin = try #require(takenPlaying.jump.crossEpisode)
        #expect(takenPlaying.adopt != nil)
        #expect(restoredOrigin.pinnedTarget == browseB)

        await SubtitlesPageViewController.restorePlaybackSnapshot(
            restoredOrigin,
            playlist: playlist,
            playback: playback
        )
        await playback.flushStoreWrites()
        #expect(playback.currentEpisode?.enclosureUrl == urlA)
        #expect(playback.positionData.positionMilliseconds == 1_500_000)
        #expect(playback.isPlaying)
        #expect(playback.queue.first?.enclosureUrl == urlA)

        // --- Case 2: Episode A was PAUSED at 08:30 (510_000 ms); Undo restores Episode A PAUSED ---
        engine.setPosition(510_000)
        playback.pause()
        await playback.flushStoreWrites()
        #expect(!playback.isPlaying)

        let snapshotPaused = PlaybackJumpUndo.PreviousPlayback(
            episode: playback.currentEpisode,
            playlistId: playback.currentPlaylistId,
            positionMilliseconds: 510_000,
            isPlaying: playback.isPlaying,
            pinnedTarget: browseB
        )
        _ = await adoptHandler(180_000)
        await playback.flushStoreWrites()
        #expect(playback.currentEpisode?.enclosureUrl == urlB)
        #expect(playback.isPlaying)

        jumpUndo.recordCrossEpisode(previous: snapshotPaused, adopt: adoptHandler, to: 180_000)
        let takenPaused = try #require(jumpUndo.takeWithAdopt())
        await SubtitlesPageViewController.restorePlaybackSnapshot(
            try #require(takenPaused.jump.crossEpisode),
            playlist: playlist,
            playback: playback
        )
        await playback.flushStoreWrites()
        #expect(playback.currentEpisode?.enclosureUrl == urlA)
        #expect(playback.positionData.positionMilliseconds == 510_000)
        #expect(!playback.isPlaying)
    }

    // MARK: - Items 3, 5, 7, 8: Find indexing, empty copy, whitespace handling & zero reflow

    @Test("TranscriptFindState indexes matches, formats accessibility count, uses 'No matches', and normalizes whitespace")
    func findIndexingSteppingAndBilingualToggle() {
        #expect(TranscriptFindState.noMatchesMessage == "No matches")

        let lines: [LyricLine] = [
            LyricLine(startMilliseconds: 0, text: "Act One: Vault Seven.", translation: "第一幕：七号金库。"),
            LyricLine(startMilliseconds: 4_000, text: "", translation: nil),
            LyricLine(startMilliseconds: 4_000, text: "Old pharmacy recipe notebook.", translation: "一本药房老配方笔记本。"),
            LyricLine(startMilliseconds: 8_000, text: "Coca-Cola calls the recipe a secret.", translation: "可口可乐称这份配方是个秘密。"),
            LyricLine(startMilliseconds: 12_000, text: "Homemade soda tasted brighter.", translation: "即使没有工业蒸馏，自制配方依然明亮。"),
        ]

        var state = TranscriptFindState()

        // 1. English query matches original lines [2, 3] regardless of bilingual toggle.
        state.update(lines: lines, query: "recipe", display: TranscriptDisplayPreferences(mode: .original))
        #expect(state.isActive)
        #expect(state.matches.map(\.lineIndex) == [2, 3])
        #expect(state.countText == "1 of 2")
        #expect(state.accessibilityCountText == "Match 1 of 2")
        #expect(state.selectedLineIndex == 2)

        // Step next & wrap around.
        #expect(state.stepNext() == 3)
        #expect(state.countText == "2 of 2")
        #expect(state.accessibilityCountText == "Match 2 of 2")
        #expect(state.highlight(forLine: 2, line: lines[2])?.isCurrentMatch == false)
        #expect(state.highlight(forLine: 3, line: lines[3])?.isCurrentMatch == true)
        #expect(state.stepNext() == 2)
        #expect(state.countText == "1 of 2")
        #expect(state.stepPrevious() == 3)
        #expect(state.countText == "2 of 2")

        // 2. Chinese query matches translations [2, 3, 4] ONLY in Bilingual/Translation modes.
        state.update(lines: lines, query: "配方", display: TranscriptDisplayPreferences(mode: .bilingual), preferredLineIndex: 3)
        #expect(state.matches.map(\.lineIndex) == [2, 3, 4])
        #expect(state.selectedLineIndex == 3)
        #expect(state.countText == "2 of 3")
        #expect(state.accessibilityCountText == "Match 2 of 3")

        // Turning bilingual display OFF excludes translation-only matches.
        state.update(lines: lines, query: "配方", display: TranscriptDisplayPreferences(mode: .original))
        #expect(state.matches.isEmpty)
        #expect(state.countText == nil)
        #expect(state.accessibilityCountText == nil)
        #expect(state.showsNoMatches)

        // Below-threshold single Latin letter is inactive (neither count nor empty message).
        state.update(lines: lines, query: "r", display: TranscriptDisplayPreferences(mode: .bilingual))
        #expect(!state.isActive)
        #expect(state.countText == nil)
        #expect(!state.showsNoMatches)

        // Whitespace-only query normalizes to empty initial state, and clear() resets the display too.
        state.update(lines: lines, query: "   \n\t ", display: TranscriptDisplayPreferences(mode: .bilingual))
        #expect(state == TranscriptFindState())
        #expect(state.query.isEmpty)
    }

    @Test("Updating find highlights in LyricsView never reflows line heights or vertical positions")
    func typingFindQueryCausesZeroLineReflow() {
        let lyrics = LyricsView()
        let window = LyricsViewScrollTests.mount(lyrics, size: CGSize(width: 402, height: 420))
        defer { window.isHidden = true }

        let lines = (0..<30).map { index in
            LyricLine(
                startMilliseconds: index * 4_000,
                text: "Line \(index): Coca-Cola calls the secret recipe in his notebook an old formula.",
                translation: "第 \(index) 行：可口可乐称他笔记本里的秘密配方是一份古老配方。"
            )
        }
        lyrics.updateDocument(lines: lines, positionMilliseconds: 8_000)
        window.layoutIfNeeded()

        func allItemFrames() -> [CGRect] {
            (0..<lines.count).compactMap {
                lyrics.collectionView.layoutAttributesForItem(at: IndexPath(item: $0, section: 0))?.frame
            }
        }

        let baselineFrames = allItemFrames()
        #expect(baselineFrames.count == lines.count)

        var find = TranscriptFindState()
        for query in ["re", "recipe", "配方", "notebook", ""] {
            find.update(lines: lines, query: query, display: TranscriptDisplayPreferences(mode: .bilingual))
            lyrics.setFindState(find)
            window.layoutIfNeeded()
            #expect(allItemFrames() == baselineFrames, "frames reflowed for query '\(query)'")
        }
    }

    #if DEBUG
    @Test("Pre-filled browse query, No matches copy, single-seek adopt arg, and Finding 5 state resets")
    func prefilledFindResetsAndLifecycle() async throws {
        guard let context = await Self.liveUIContext() else { return }
        let page = SubtitlesPageViewController(context: context)
        var adoptedStartMilliseconds: [Int?] = []
        let target = TranscriptBrowseTarget(
            enclosureURL: "demo://t5",
            rssFeedURL: "https://example.test/feed.xml",
            title: "Demo Pinned",
            targetMilliseconds: 12_000,
            highlightQuery: "Undo"
        )
        page.pinTranscript(target) { startMs in
            adoptedStartMilliseconds.append(startMs)
            return true
        }
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = page
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        page.activateDemoDocument()
        window.layoutIfNeeded()

        let field = try #require(Self.findTextField(in: page.view))

        // 1. Pre-filled query opens find bar, detaches follow, and shows match count + VoiceOver label.
        #expect(field.superview?.isHidden == false)
        #expect(field.text == "Undo")
        #expect(!page.demoLyricsView.isFollowing)
        #expect(page.findState.countText == "1 of 1")
        #expect(page.demoCapsuleID == "find-0-1")
        #expect(Self.firstLabel(in: page.view, text: "1 of 1")?.accessibilityLabel == "Match 1 of 1")

        // 2. Unmatched query shows "No matches" in the status capsule (Finding 8).
        field.text = "zzzzzz"
        field.sendActions(for: .editingChanged)
        #expect(page.demoCapsuleID == "find-empty")
        #expect(Self.firstLabel(in: page.view, text: "No matches") != nil)

        // 3. Whitespace-only query + Done clears text to "" and hides the find bar (Finding 5).
        page.openFindBar(focus: true)
        #expect(field.isFirstResponder)
        field.text = "    "
        field.sendActions(for: .editingChanged)
        field.sendActions(for: .primaryActionTriggered)
        #expect(!field.isFirstResponder)
        #expect(field.text == "")
        #expect(field.superview?.isHidden == true)

        // 4. `pendingBrowseLaunch` was cleared after anchoring: resuming follow stays following across reloads.
        page.demoLyricsView.returnToNow()
        #expect(page.demoLyricsView.isFollowing)
        page.openFindBar(focus: true)
        #expect(field.isFirstResponder)
        // Disappear dismisses keyboard (Finding 5).
        page.beginAppearanceTransition(false, animated: false)
        page.endAppearanceTransition()
        #expect(!field.isFirstResponder)
        page.beginAppearanceTransition(true, animated: false)
        page.endAppearanceTransition()

        // 5. Tapping a line while pinned passes the target startMilliseconds directly to adopt (Finding 2).
        let lineIndex = try #require(page.demoLines.firstIndex { $0.startMilliseconds == 12_000 && !$0.text.isEmpty })
        page.demoTapLine(lineIndex)
        try await Task.sleep(for: .milliseconds(100))
        #expect(adoptedStartMilliseconds == [12_000])
        #expect(page.demoCapsuleID == "undo-12000")

        // 6. Re-pinning the same URL resets jumpUndo and find state (Finding 5).
        page.openFindBar(focus: false)
        field.text = "demo"
        field.sendActions(for: .editingChanged)
        #expect(field.superview?.isHidden == false)
        let repinTarget = TranscriptBrowseTarget(
            enclosureURL: "demo://t5",
            rssFeedURL: "https://example.test/repin.xml",
            title: "Demo Repinned",
            targetMilliseconds: 4_000,
            highlightQuery: "   "
        )
        page.pinTranscript(repinTarget, adopt: { _ in true })
        #expect(field.text == "")
        #expect(field.superview?.isHidden == true)
        #expect(page.demoCapsuleID == "backToNow")

        // 7. Container close resets pinned browse, find, and jumpUndo (Finding 5).
        page.openFindBar(focus: false)
        field.text = "demo"
        field.sendActions(for: .editingChanged)
        page.resetForContainerClose()
        #expect(field.text == "")
        #expect(field.superview?.isHidden == true)
        #expect(page.momentSource()?.rssFeedURL == nil)
    }

    @Test("Leaving ready status resets active find bar and jumpUndo")
    func nonReadyStatusResetsFindAndUndo() async throws {
        guard let context = await Self.liveUIContext() else { return }
        let testURL = "https://example.test/non-ready-\(UUID().uuidString).mp3"
        let row = SubtitleRow(
            enclosureUrl: testURL,
            status: "succeeded",
            subtitle: "[{\"start\":0,\"end\":4,\"text\":\"Secret recipe in Vault Seven.\"}]",
            language: "en",
            summary: nil
        )
        try await context.database.subtitleRepository().insert(row)
        await context.subtitles.start()
        defer {
            Task { await context.subtitles.remove(url: testURL) }
        }

        let page = SubtitlesPageViewController(context: context)
        page.pinTranscript(
            TranscriptBrowseTarget(enclosureURL: testURL, title: "Vault Seven", highlightQuery: "recipe"),
            adopt: { _ in true }
        )
        page.loadViewIfNeeded()
        for _ in 0..<20 where page.demoCapsuleID != "find-0-1" {
            try await Task.sleep(for: .milliseconds(50))
        }
        let field = try #require(Self.findTextField(in: page.view))
        #expect(field.superview?.isHidden == false)
        #expect(page.demoCapsuleID == "find-0-1")

        // Flip same URL to non-ready ("processing") via production `markUnusable`:
        // find bar closes, query clears, and capsule switches to processing.
        context.subtitles.markUnusable(url: testURL)
        for _ in 0..<20 where page.demoCapsuleID != "processing" {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(field.superview?.isHidden == true)
        #expect(field.text == "")
        #expect(!page.findState.isActive)

        // Reloading statuses back to "succeeded" resumes clean following rather than stale "1 of 1".
        await context.subtitles.start()
        for _ in 0..<20 where page.demoCapsuleID != "following" {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(page.demoCapsuleID == "following")
    }
    #endif

    // MARK: - Helpers

    private static func findTextField(in root: UIView) -> UITextField? {
        if let field = root as? UITextField, field.accessibilityIdentifier == "transcript-find-field" {
            return field
        }
        for subview in root.subviews {
            if let found = findTextField(in: subview) { return found }
        }
        return nil
    }

    private static func firstLabel(in root: UIView, text: String) -> UILabel? {
        if let label = root as? UILabel, label.text == text {
            return label
        }
        for subview in root.subviews {
            if let found = firstLabel(in: subview, text: text) { return found }
        }
        return nil
    }

    private static func liveUIContext() async -> UIContext? {
        for _ in 0..<40 {
            if let context = (UIApplication.shared.delegate as? AppDelegate)?.environment.uiContext {
                return context
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return nil
    }
}

// MARK: - Playback test doubles (Finding 2 logic-level verification)

@MainActor
private final class SpyPlaybackEngine: PlaybackEngine {

    struct LoadCall: Equatable {
        var url: URL
        var initialPositionMilliseconds: Int64
    }

    var events: (@MainActor (PlaybackEngineEvent) -> Void)?
    private(set) var hasItem = false
    private(set) var rate: Float = 1.0
    private(set) var positionMilliseconds: Int64 = 0
    var durationMilliseconds: Int64? = 3_600_000
    var bufferedMilliseconds: Int64 = 0

    private(set) var loadCalls: [LoadCall] = []
    private(set) var seekCalls: [Int64] = []

    func resetRecordedCalls() {
        loadCalls.removeAll()
        seekCalls.removeAll()
    }

    func setPosition(_ milliseconds: Int64) {
        positionMilliseconds = milliseconds
    }

    func load(url: URL, initialPositionMilliseconds: Int64) {
        hasItem = true
        positionMilliseconds = initialPositionMilliseconds
        loadCalls.append(LoadCall(url: url, initialPositionMilliseconds: initialPositionMilliseconds))
    }

    func playImmediately() {
        events?(.playingChanged(true))
    }

    func pause() {
        events?(.playingChanged(false))
    }

    func unload() {
        hasItem = false
        positionMilliseconds = 0
        events?(.playingChanged(false))
    }

    func seek(toMilliseconds: Int64) {
        positionMilliseconds = toMilliseconds
        seekCalls.append(toMilliseconds)
    }

    func setDesiredSpeed(_ speed: Float) {
        rate = speed
    }
}

private actor NoopEpisodeCache: EpisodeCaching {
    func cachedFile(for url: String) async -> URL? { nil }
    func startDownload(url: String, onProgress: @escaping @Sendable (Double?) -> Void) async -> Task<URL, Error> {
        Task { throw CancellationError() }
    }
    func remove(url: String) async {}
}

nonisolated private final class NoopAudioSessionBackend: AudioSessionController.Backend, Sendable {
    func setCategoryPlayback() throws {}
    func activate() async throws {}
    func deactivate(notifyOthers: Bool) async throws {}
    func setInterruptionHandler(_ handler: @escaping @Sendable (AudioSessionController.Interruption) -> Void) {}
    func setRouteChangeHandler(_ handler: @escaping @Sendable (AudioSessionController.RouteChange) -> Void) {}
}

nonisolated private struct NoopArtworkProvider: NowPlayingController.ArtworkProviding {
    func artwork(for urlString: String?) async -> UIImage? { nil }
}
