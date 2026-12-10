import UIKit
import Testing
import AnycastKit
@testable import Anycast

// MARK: - Pure fitting

@Suite("Show meta fitting")
struct ShowMetaFitTests {

    /// Round, easy numbers: date 50, time 100, label 95, icon 16, gap 6.
    private let widths = ShowMetaFit.Widths(
        date: 50, time: 100, inPlaylistLabel: 95, inPlaylistIcon: 16,
        downloaded: 16, transcript: 16, separator: 12, iconGap: 6
    )

    @Test("Everything fits: all tokens, the label stays a label")
    func allFit() {
        let full = ShowMetaFit.fullest(widths)
        let expected: CGFloat = 50 + 12 + 100 + 12 + 95 + 6 + 16 + 6 + 16
        #expect(ShowMetaFit.width(widths, full) == expected)
        #expect(ShowMetaFit.fit(widths, available: 400) == full)
        #expect(full.items == [.date, .time, .inPlaylistLabel, .downloaded, .transcript])
    }

    @Test("Too narrow: the label becomes its icon first, everything else stays")
    func labelCollapsesToIcon() {
        let full = ShowMetaFit.width(widths, ShowMetaFit.fullest(widths))
        let result = ShowMetaFit.fit(widths, available: full - 1)
        #expect(result.inPlaylist == .icon && result.time && result.downloaded && result.transcript)
        #expect(result.items == [.date, .time, .inPlaylistIcon, .downloaded, .transcript])
    }

    @Test("Trailing icons drop right to left, then the time goes last; the date never drops")
    func dropOrder() {
        var seen: [ShowMetaFit.Visibility] = []
        for available in stride(from: CGFloat(400), through: 0, by: -1) {
            let visibility = ShowMetaFit.fit(widths, available: available)
            #expect(visibility.items.first == .date, "date dropped at \(available)")
            if seen.last != visibility { seen.append(visibility) }
        }
        let steps = seen.map(\.items)
        #expect(steps == [
            [.date, .time, .inPlaylistLabel, .downloaded, .transcript],
            [.date, .time, .inPlaylistIcon, .downloaded, .transcript],
            [.date, .time, .inPlaylistIcon, .downloaded],
            [.date, .time, .inPlaylistIcon],
            [.date, .time],
            [.date],
        ])
    }

    @Test("Fitted lines never exceed the width while anything beyond the date remains")
    func fittedWidthWithinAvailable() {
        for available in stride(from: CGFloat(50), through: 400, by: 1) {
            let visibility = ShowMetaFit.fit(widths, available: available)
            #expect(ShowMetaFit.width(widths, visibility) <= available)
        }
    }

    @Test("Absent tokens leave no separator; a missing date starts at the next token")
    func absentTokens() {
        let narrow = ShowMetaFit.Widths(
            date: nil, time: 40, inPlaylistLabel: nil, inPlaylistIcon: nil,
            downloaded: 16, transcript: nil, separator: 12, iconGap: 6
        )
        let expected: CGFloat = 40 + 6 + 16
        #expect(ShowMetaFit.width(narrow, ShowMetaFit.fullest(narrow)) == expected)
        let bare = ShowMetaFit.Widths(date: 50, separator: 12, iconGap: 6)
        #expect(ShowMetaFit.fullest(bare).items == [.date])
        #expect(ShowMetaFit.fit(bare, available: 10).items == [.date])
    }

    @MainActor
    @Test("Realistic measured tokens at 320 / 390 / 430 pt, default and accessibility sizes")
    func realisticWidths() {
        let meta = ShowMeta(
            dateText: "4d ago", timeText: "12m left", progress: 0.6,
            inPlaylist: true, downloaded: true, transcript: .translated
        )
        for category in [UIContentSizeCategory.large, .accessibilityExtraLarge] {
            let traits = UITraitCollection(preferredContentSizeCategory: category)
            let measured = ShowMetaComposer.widths(of: ShowMetaComposer.fragments(for: meta, traits: traits))
            for cardWidth in [CGFloat(320), 390, 430] {
                // Card width minus the page insets, padding, cover and gaps.
                let available = cardWidth - 32 - 12 - EpisodeCardCell.coverSide - 12 - 12
                let visibility = ShowMetaFit.fit(measured, available: available - 1)
                #expect(visibility.items.first == .date)
                let width = ShowMetaFit.width(measured, visibility)
                let dateOnly = measured.date ?? 0
                #expect(width <= available || width == dateOnly, "\(category.rawValue) \(cardWidth): \(width) > \(available)")
                let line = ShowMetaComposer.line(meta: meta, available: available, traits: traits)
                #expect(ceil(line.size().width) <= available, "\(category.rawValue) \(cardWidth) line \(line.size().width) > \(available)")
                #expect(line.string.hasPrefix("4d ago"))
            }
            if category == .large {
                let roomy = ShowMetaFit.fit(measured, available: 430 - 32 - 100)
                #expect(roomy == ShowMetaFit.fullest(measured) || roomy.inPlaylist != .label, "430pt default keeps the time left")
                #expect(roomy.time)
            }
        }
    }
}

// MARK: - State mapping

@Suite("Show card state mapping")
struct ShowCardStateMappingTests {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var pub: Int64 { Int64(now.timeIntervalSince1970 * 1000) - 4 * 86_400_000 }

    private func meta(
        feed: Int64? = 1_800_000, facts: ShowCardMetaMapper.Facts = .init(), live: ShowCardMetaMapper.Live = .init()
    ) -> ShowMeta {
        ShowCardMetaMapper.meta(
            pubDateMilliseconds: pub, feedDurationMilliseconds: feed, facts: facts, live: live, now: now
        )
    }

    @Test("An untouched episode shows its date and plain duration only")
    func plain() {
        let value = meta()
        #expect(value.dateText == "4d ago" && value.timeText == "30m" && value.progress == nil)
        #expect(!value.inPlaylist && !value.downloaded && value.transcript == .none)
    }

    @Test("Saved progress becomes a meter and time left from the stored playedDuration")
    func inProgress() {
        let value = meta(facts: .init(played: 1_080_000))
        #expect(value.timeText == "12m left")
        // 0.6 of the 36 pt meter rounds to 22 whole points.
        #expect(value.progress == 22.0 / 36.0)
        #expect(value.accessibilityLabel(nowPlaying: false) == "4d ago, 12 minutes left")
    }

    @Test("Under 1 percent counts as not started; 99 percent and over counts as finished")
    func thresholds() {
        #expect(meta(facts: .init(played: 10_000)).progress == nil)
        #expect(meta(facts: .init(played: 10_000)).timeText == "30m")
        #expect(meta(facts: .init(played: 1_790_000)).progress == nil)
        #expect(meta(facts: .init(played: 1_790_000)).timeText == "30m")
        #expect(meta(facts: .init(played: 0)).progress == nil)
    }

    @Test("The stored playlist duration backs a feed row without one; no duration at all draws no meter")
    func durationFallback() {
        #expect(meta(feed: nil, facts: .init(played: 900_000, storedDuration: 1_800_000)).timeText == "15m left")
        #expect(meta(feed: 0, facts: .init(played: 900_000, storedDuration: 1_800_000)).progress == 0.5)
        let none = meta(feed: nil, facts: .init(played: 900_000))
        #expect(none.progress == nil && none.timeText == "")
    }

    @Test("The current episode reads the live position over the stored one")
    func liveWins() {
        let value = meta(
            facts: .init(played: 300_000),
            live: .init(isCurrent: true, positionMilliseconds: 1_200_000, durationMilliseconds: 1_800_000)
        )
        #expect(value.timeText == "10m left")
        // A just-loaded current episode (no live position yet) keeps the stored progress.
        let loading = meta(facts: .init(played: 900_000), live: .init(isCurrent: true))
        #expect(loading.timeText == "15m left")
    }

    @Test("Facts map from the bulk sets; a translation outranks a transcript")
    func facts() {
        let progress = ["a": PlayedProgress(playedMilliseconds: 5, durationMilliseconds: 9)]
        func facts(_ url: String) -> ShowCardMetaMapper.Facts {
            ShowCardMetaMapper.facts(
                url: url, members: ["a", "b"], progress: progress, downloaded: ["a", "c"],
                transcripts: ["a", "c", "d"], translations: ["a", "d"]
            )
        }
        #expect(facts("a") == .init(played: 5, storedDuration: 9, inPlaylist: true, downloaded: true, transcript: .translated))
        #expect(facts("b") == .init(inPlaylist: true))
        #expect(facts("c") == .init(downloaded: true, transcript: .available))
        #expect(facts("d").transcript == .translated)
        #expect(facts("zzz") == .init())
    }

    @Test("Every state is named in words")
    func spokenWords() {
        let all = ShowMeta(
            dateText: "4d ago", timeText: "1h 5m left", progress: 0.4,
            inPlaylist: true, downloaded: true, transcript: .translated
        )
        #expect(all.accessibilityLabel(nowPlaying: true)
            == "Now playing, 4d ago, 1 hour 5 minutes left, In playlist, Downloaded, Translated transcript available")
        let transcript = ShowMeta(dateText: "1d ago", timeText: "1m", transcript: .available)
        #expect(transcript.accessibilityLabel(nowPlaying: false) == "1d ago, 1 minute, Transcript available")
    }
}

// MARK: - Hosted card

@MainActor
@Suite(.serialized)
struct ShowCardMetaLineTests {

    private static let full = ShowMeta(
        dateText: "4d ago", timeText: "12m left", progress: 0.6,
        inPlaylist: true, downloaded: true, transcript: .translated
    )

    private func host(width: CGFloat, category: UIContentSizeCategory, meta: ShowMeta, nowPlaying: EpisodeCardContent.NowPlaying = .none,
                      showsChannel: Bool = false, channelTitle: String = "Show")
        -> (UIWindow, EpisodeCardCell, UILabel)
    {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 400))
        let controller = UIViewController()
        window.rootViewController = controller
        window.isHidden = false
        controller.view.traitOverrides.preferredContentSizeCategory = category
        let cell = EpisodeCardCell(frame: CGRect(x: 0, y: 0, width: width, height: EpisodeCardCell.showRowHeight))
        controller.view.addSubview(cell)
        cell.configure(EpisodeCardContent(
            title: String(repeating: "A long episode title ", count: 4), channelTitle: channelTitle, rightText: "",
            descriptionHTML: nil, imageURL: nil, showsChannel: showsChannel, layout: .show,
            nowPlaying: nowPlaying, showMeta: meta
        ), actions: [])
        window.layoutIfNeeded()
        cell.layoutIfNeeded()
        let label = Self.metaLabel(in: cell)
        return (window, cell, label)
    }

    private static func titleElement(in view: UIView) -> UIView? {
        func find(_ view: UIView) -> UIView? {
            if view.accessibilityIdentifier == "episode-card-title" { return view }
            return view.subviews.lazy.compactMap(find).first
        }
        return find(view)
    }

    private static func metaLabel(in view: UIView) -> UILabel {
        func find(_ view: UIView) -> UILabel? {
            if view.accessibilityIdentifier == "episode-card-meta", let label = view as? UILabel { return label }
            return view.subviews.lazy.compactMap(find).first
        }
        return find(view)!
    }

    @Test("At 320 pt, default and AX3, the line is one label, the date survives, nothing is cut")
    func oneLineAtNarrowWidth() {
        for category in [UIContentSizeCategory.large, .accessibilityExtraLarge] {
            for playing in [EpisodeCardContent.NowPlaying.none, .playing] {
                let (window, cell, label) = host(width: 320, category: category, meta: Self.full, nowPlaying: playing)
                defer { window.isHidden = true }
                let text = label.attributedText?.string ?? ""
                #expect(label.numberOfLines == 1)
                #expect(text.hasPrefix("4d ago"), "\(category.rawValue): \(text)")
                let textWidth = label.attributedText?.size().width ?? 0
                #expect(label.bounds.width + 0.5 >= textWidth, "\(category.rawValue) clipped: \(textWidth) in \(label.bounds.width)")
                let font = label.attributedText?.attribute(.font, at: 0, effectiveRange: nil) as? UIFont
                #expect(label.bounds.height < 2 * (font?.lineHeight ?? 10), "\(category.rawValue) wrapped")
                // The words survive however far the line collapsed.
                let spoken = Self.titleElement(in: cell)?.accessibilityValue ?? ""
                #expect(!label.isAccessibilityElement, "the meta line is not a separate element")
                for word in ["12 minutes left", "In playlist", "Downloaded", "Translated transcript available"] {
                    #expect(spoken.contains(word), "\(category.rawValue): missing \(word) in \(spoken)")
                }
                #expect(spoken.hasPrefix(playing == .none ? "4d ago" : "Now playing, 4d ago"))
                #expect(cell.cardFrameInCell.height >= EpisodeCardCell.showRowHeight - 0.5)
            }
        }
    }

    @Test("Search card at 320 pt and AX3: show name plus date; the date is whole, never cut mid-word")
    func searchCardNarrowAX3() {
        // Search passes its own meta: date and duration as separate tokens.
        let search = ShowCardMetaMapper.meta(
            pubDateMilliseconds: Int64(Date().addingTimeInterval(-4 * 86_400).timeIntervalSince1970 * 1000),
            feedDurationMilliseconds: 1_800_000, facts: .init(inPlaylist: true), live: .init()
        )
        #expect(search.dateText == "4d ago" && search.timeText == "30m")
        for category in [UIContentSizeCategory.large, .accessibilityExtraLarge] {
            let (window, _, label) = host(
                width: 320, category: category, meta: search, showsChannel: true,
                channelTitle: "A Rather Long Podcast Name"
            )
            defer { window.isHidden = true }
            let text = label.attributedText?.string ?? ""
            #expect(label.numberOfLines == 1)
            #expect(text.hasPrefix("4d ago"), "\(category.rawValue): \(text)")
            let textWidth = label.attributedText?.size().width ?? 0
            #expect(label.bounds.width + 0.5 >= textWidth, "\(category.rawValue) clipped: \(textWidth) in \(label.bounds.width)")
        }
    }

    @Test("A roomy card keeps every token, with the label")
    func roomyKeepsAll() {
        let (window, _, label) = host(width: 430, category: .large, meta: Self.full)
        defer { window.isHidden = true }
        let text = label.attributedText?.string ?? ""
        #expect(text.contains("12m left") && text.contains("In playlist"))
    }

    @Test("A narrow card collapses the label to its icon before dropping anything")
    func narrowCollapses() {
        let (window, _, label) = host(width: 320, category: .large, meta: Self.full)
        defer { window.isHidden = true }
        let text = label.attributedText?.string ?? ""
        #expect(!text.contains("In playlist"))
        #expect(text.contains("12m left"))
        #expect(label.attributedText?.string.contains("\u{FFFC}") == true)
    }

    @Test("The old right-side In playlist chip is gone")
    func noChip() {
        let (window, cell, _) = host(width: 390, category: .large, meta: Self.full)
        defer { window.isHidden = true }
        func all(_ view: UIView) -> [UIView] { view.subviews.flatMap { [$0] + all($0) } }
        #expect(all(cell).allSatisfy { $0.accessibilityIdentifier != "episode-card-in-playlist" })
        #expect(!all(cell).contains { $0 is CapsuleView })
    }
}

// MARK: - Binder → cards (real Channel page, in-memory database)

@MainActor
@Suite(.serialized)
struct ShowCardStatesIntegrationTests {

    @Test("Stored rows reach the cards: time left, in playlist, transcript, translated, plain")
    func rowsReachCards() async throws {
        let host = try await ChannelHost.make(count: 5, seed: { context, episodes in
            var played = ChannelPlaylistLogic.playlistRow(
                from: episodes[0], playlistId: ChannelPlaylistLogic.defaultPlaylistID
            )
            played.playedDuration = 1_080_000
            try await context.database.playlistRepository().insertOrUpdateByIndex(
                played, playlistId: ChannelPlaylistLogic.defaultPlaylistID, index: 0
            )
            try await context.database.subtitleRepository().insert(SubtitleRow(
                enclosureUrl: episodes[1].enclosureUrl, status: "succeeded",
                subtitle: "[{\"start\":0,\"end\":1,\"text\":\"hi\"}]", language: "en"
            ))
            try await context.database.subtitleRepository().insert(SubtitleRow(
                enclosureUrl: episodes[2].enclosureUrl, status: "succeeded",
                subtitle: "[{\"start\":0,\"end\":1,\"text\":\"hi\"}]", language: "en"
            ))
            try await context.database.translationRepository().insert(TranslationRow(
                enclosureUrl: episodes[2].enclosureUrl, status: "succeeded",
                translation: "[{\"start\":0,\"end\":1,\"text\":\"hi\"}]", language: "zh"
            ))
            // Rows that are not ready never mark a card: a processing
            // transcript and a failed translation (with a failed transcript).
            try await context.database.subtitleRepository().insert(SubtitleRow(
                enclosureUrl: episodes[3].enclosureUrl, status: "processing", subtitle: "[{\"start\":0,\"end\":1,\"text\":\"hi\"}]", language: "en"
            ))
            try await context.database.subtitleRepository().insert(SubtitleRow(
                enclosureUrl: episodes[4].enclosureUrl, status: "failed", subtitle: "[{\"start\":0,\"end\":1,\"text\":\"hi\"}]", language: "en"
            ))
            try await context.database.translationRepository().insert(TranslationRow(
                enclosureUrl: episodes[4].enclosureUrl, status: "failed", translation: "[{\"start\":0,\"end\":1,\"text\":\"hi\"}]", language: "zh"
            ))
        })
        defer { host.close() }
        try await host.waitFor { Self.spoken(try? host.card(0)).contains("12 minutes left") }
        try await host.settle()
        let spoken = (0..<5).map { Self.spoken(try? host.card($0)) }
        #expect(spoken[0].contains("12 minutes left") && spoken[0].contains("In playlist"), "\(spoken[0])")
        #expect(spoken[1].contains("Transcript available") && !spoken[1].contains("Translated"), "\(spoken[1])")
        #expect(spoken[2].contains("Translated transcript available"), "\(spoken[2])")
        #expect(spoken[3].hasSuffix("30 minutes") || spoken[3].hasSuffix("30 minutes,"), "\(spoken[3])")
        for plain in [spoken[3], spoken[4]] {
            #expect(!plain.contains("In playlist") && !plain.contains("Downloaded") && !plain.contains("left")
                && !plain.contains("Transcript") && !plain.contains("Now playing"), "\(plain)")
        }
    }

    private static func spoken(_ cell: EpisodeCardCell?) -> String {
        guard let cell else { return "" }
        func find(_ view: UIView) -> UIView? {
            if view.accessibilityIdentifier == "episode-card-title" { return view }
            return view.subviews.lazy.compactMap(find).first
        }
        return find(cell)?.accessibilityValue ?? ""
    }
}
