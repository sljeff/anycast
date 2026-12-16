import Foundation
import Testing
import AnycastKit
@testable import Anycast

/// Moments page model: truthful sync-status copy and All/episode filtering.
@MainActor
struct MomentsPageModelTests {

    private func moment(
        id: UUID = UUID(),
        episodeURL: String,
        episodeTitle: String = "Episode",
        showTitle: String = "Show",
        start: Int,
        end: Int? = nil,
        text: String,
        note: String? = nil,
        source: MomentSource = .transcript
    ) -> Moment {
        Moment(
            id: id,
            enclosureURL: episodeURL,
            episodeTitle: episodeTitle,
            showTitle: showTitle,
            startMilliseconds: start,
            endMilliseconds: end,
            text: text,
            note: note,
            source: source
        )
    }

    @Test("Sync pill copy is truthful for every controller status and rejected rows")
    func syncPillTruthTable() {
        #expect(MomentsPageModel.syncPill(status: .signedOut) == .hidden)
        #expect(MomentsPageModel.syncStatusText(status: .signedOut) == nil)
        #expect(!MomentsPageModel.needsRetry(status: .signedOut))

        #expect(MomentsPageModel.syncPill(status: .synced) == .title("Synced", retry: false))
        #expect(MomentsPageModel.syncStatusText(status: .synced) == "Synced")
        #expect(!MomentsPageModel.needsRetry(status: .synced))

        // Never report Synced while any row is rejected.
        #expect(MomentsPageModel.syncPill(status: .synced, rejectedCount: 1)
            == .title("Sync issue · Tap to retry", retry: true))
        #expect(MomentsPageModel.needsRetry(status: .synced, rejectedCount: 1))

        #expect(MomentsPageModel.syncStatusText(status: .syncing) == "Syncing…")
        #expect(!MomentsPageModel.needsRetry(status: .syncing))

        #expect(MomentsPageModel.syncStatusText(status: .pending) == "Pending sync")
        #expect(!MomentsPageModel.needsRetry(status: .pending))

        #expect(MomentsPageModel.syncStatusText(status: .offline) == "Offline · Saved locally")
        #expect(!MomentsPageModel.needsRetry(status: .offline))

        #expect(MomentsPageModel.syncStatusText(status: .partial) == "Sync issue · Tap to retry")
        #expect(MomentsPageModel.needsRetry(status: .partial))

        #expect(MomentsPageModel.syncStatusText(status: .error) == "Sync issue · Tap to retry")
        #expect(MomentsPageModel.needsRetry(status: .error))

        #expect(MomentsPageModel.syncTapAction(status: .signedOut) == .none)
        #expect(MomentsPageModel.syncTapAction(status: .synced, rejectedCount: 0) == .none)
        #expect(MomentsPageModel.syncTapAction(status: .synced, rejectedCount: 1) == .reviewRejected)
        #expect(MomentsPageModel.syncTapAction(status: .syncing) == .none)
        #expect(MomentsPageModel.syncTapAction(status: .pending) == .none)
        #expect(MomentsPageModel.syncTapAction(status: .offline) == .none)
        #expect(MomentsPageModel.syncTapAction(status: .partial) == .reviewRejected)
        #expect(MomentsPageModel.syncTapAction(status: .partial, rejectedCount: 2) == .reviewRejected)
        #expect(MomentsPageModel.syncTapAction(status: .error, rejectedCount: 0) == .retrySync)
        #expect(MomentsPageModel.syncTapAction(status: .error, rejectedCount: 1) == .reviewRejected)
    }

    @Test("All and episode filters select the expected Moments and expose unique episode chips")
    func filtering() {
        let a1 = moment(episodeURL: "https://example.test/a.mp3", episodeTitle: "A One", showTitle: "Show A", start: 1_000, text: "A1")
        let b1 = moment(episodeURL: "https://example.test/b.mp3", episodeTitle: "B One", showTitle: "Show B", start: 2_000, text: "B1")
        let a2 = moment(episodeURL: "https://example.test/a.mp3", episodeTitle: "A One", showTitle: "Show A", start: 3_000, text: "A2")
        let b2 = moment(episodeURL: "https://example.test/b.mp3", episodeTitle: "B One", showTitle: "Show B", start: 4_000, text: "B2")
        let moments = [a1, b1, a2, b2]

        #expect(MomentsPageModel.filtered(moments, by: .all).map(\.id) == [a1.id, b1.id, a2.id, b2.id])
        #expect(MomentsPageModel.filtered(moments, by: .episode("https://example.test/a.mp3")).map(\.id) == [a1.id, a2.id])
        #expect(MomentsPageModel.filtered(moments, by: .episode("https://example.test/b.mp3")).map(\.id) == [b1.id, b2.id])
        #expect(MomentsPageModel.filtered(moments, by: .episode("https://example.test/missing.mp3")).isEmpty)
        #expect(MomentsPageModel.filtered(moments, episodeURL: nil).map(\.id) == [a1.id, b1.id, a2.id, b2.id])
        #expect(MomentsPageModel.filtered(moments, episodeURL: "https://example.test/a.mp3").map(\.id) == [a1.id, a2.id])

        let options = MomentsPageModel.episodeOptions(for: moments)
        #expect(options.map(\.id) == ["https://example.test/a.mp3", "https://example.test/b.mp3"])
        #expect(options.map(\.title) == ["A One", "B One"])

        let model = MomentsPageModel(moments: moments, filter: .episode("https://example.test/b.mp3"))
        #expect(model.filteredMoments.map(\.id) == [b1.id, b2.id])
        #expect(model.episodeOptions.count == 2)
        #expect(model.filter == .episode("https://example.test/b.mp3"))
    }

    @Test("Source metadata and timestamp range copy are formatted truthfully")
    func cardMetadata() {
        let single = moment(episodeURL: "https://example.test/a.mp3", start: 60_000, end: 60_000, text: "One line")
        let multi = moment(episodeURL: "https://example.test/a.mp3", start: 731_000, end: 754_000, text: "First\n\nSecond\nThird")
        let summary = moment(episodeURL: "https://example.test/a.mp3", start: 60_000, text: "Quote", source: .summaryQuote)
        let migrated = moment(episodeURL: "https://example.test/a.mp3", start: 60_000, text: "Legacy", source: .migrated)

        #expect(MomentsPageModel.sourceMeta(for: single) == "1 line")
        #expect(MomentsPageModel.sourceMeta(for: migrated) == "1 line")
        #expect(MomentsPageModel.sourceMeta(for: multi) == "3 lines · Transcript")
        #expect(MomentsPageModel.sourceMeta(for: summary) == "AI Summary")

        #expect(MomentsPageModel.timestampRangeText(for: single) == "01:00")
        #expect(MomentsPageModel.timestampRangeText(for: multi) == "12:11 – 12:34")
        #expect(MomentsPageModel.timestampRangeText(
            startMilliseconds: 3_725_000, endMilliseconds: 3_725_000
        ) == "1:02:05")
    }
}
