import Foundation
import Testing
import UIKit
import AnycastKit
@testable import Anycast

#if DEBUG
/// Hosted flow: contiguous selection range -> primary action bar -> note
/// composer -> UUID-scoped Moment editing, with inclusive end timestamps,
/// overlapping same-start creation, scope guarding, and shared-queue ordering.
@MainActor
struct TranscriptSelectionFlowTests {

    private static func allViews(in view: UIView) -> [UIView] {
        view.subviews.flatMap { [$0] + allViews(in: $0) }
    }

    private static func button(in view: UIView, titled title: String) -> UIButton? {
        allViews(in: view).compactMap { $0 as? UIButton }.first {
            $0.configuration?.title == title || $0.accessibilityLabel == title
        }
    }

    private static func texts(in view: UIView) -> [String] {
        allViews(in: view).compactMap { ($0 as? UILabel)?.text }
    }

    private static func waitUntil(
        timeout: TimeInterval = 4,
        _ condition: @escaping () async throws -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(25))
        }
        #expect(try await condition())
    }

    private static func mount(_ page: SubtitlesPageViewController) throws -> UIWindow {
        let scene = try #require(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }
        )
        let window = UIWindow(windowScene: scene)
        window.rootViewController = page
        window.isHidden = false
        return window
    }

    private static func prepareDemo(
        fixture: MomentsTestContextFixture,
        window: UIWindow
    ) async throws -> SubtitlesPageViewController {
        let page = SubtitlesPageViewController(
            context: fixture.context,
            momentRepository: fixture.repository,
            momentWriteQueue: fixture.writeQueue
        )
        page.modalPresentationStyle = .fullScreen
        window.rootViewController = page
        try await Task.sleep(for: .milliseconds(250))
        page.activateDemoDocument()
        try await Task.sleep(for: .milliseconds(250))
        return page
    }

    @Test("Selection bar creates inclusive ranges, switches to Edit, and preserves overlapping same-start Moments")
    func selectionRangeToComposerFlow() async throws {
        let fixture = try await MomentsTestContextFixture.make()
        defer { fixture.cleanUp() }
        let window = try Self.mount(SubtitlesPageViewController(context: fixture.context))
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let page = try await Self.prepareDemo(fixture: fixture, window: window)
        #expect(page.momentWriteQueue === fixture.writeQueue, "injected queue must be the shared app queue")

        let lyrics = page.demoLyricsView
        let selectable = lyrics.lines.indices.filter {
            !lyrics.lines[$0].isUntranscribedGap
                && !lyrics.lines[$0].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        try #require(selectable.count >= 3)
        let first = selectable[0]
        let last = selectable[1]
        let start = lyrics.lines[first].startMilliseconds
        let end = lyrics.lines[last].startMilliseconds
        let expectedQuote = [lyrics.lines[first].text, lyrics.lines[last].text]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .joined(separator: "\n")

        lyrics.select(range: first...last)
        #expect(lyrics.selectedRange == first...last)
        let summaryText = TranscriptSelectionSummary.Content(
            lineCount: 2, startMilliseconds: start, endMilliseconds: end
        ).text
        #expect(Self.texts(in: page.view).contains(summaryText))
        let keepButton = try #require(Self.button(in: page.view, titled: "Keep"))
        keepButton.sendActions(for: .touchUpInside)

        try await Self.waitUntil { page.presentedViewController is MomentNoteComposerSheetViewController }
        let creator = try #require(page.presentedViewController as? MomentNoteComposerSheetViewController)
        creator.loadViewIfNeeded()
        #expect(Self.texts(in: creator.view).contains(expectedQuote))
        #expect(Self.texts(in: creator.view).contains(summaryText))
        creator.saveButton.sendActions(for: .touchUpInside)

        try await Self.waitUntil {
            try await fixture.repository.listActive(ownerScope: "").count == 1
        }
        let created = try #require(try await fixture.repository.listActive(ownerScope: "").first)
        #expect(created.quoteText == expectedQuote)
        #expect(created.startMilliseconds == Int64(start))
        #expect(created.endMilliseconds == Int64(end), "end is the final selected line's inclusive start")
        #expect(created.note == nil)
        try await Self.waitUntil { page.presentedViewController == nil }
        #expect(lyrics.selectedRange == nil)

        // Exact range match offers Edit for that UUID.
        lyrics.select(range: first...last)
        let editButton = try #require(Self.button(in: page.view, titled: "Edit"))
        editButton.sendActions(for: .touchUpInside)
        try await Self.waitUntil { page.presentedViewController is MomentNoteComposerSheetViewController }
        let editor = try #require(page.presentedViewController as? MomentNoteComposerSheetViewController)
        editor.loadViewIfNeeded()
        editor.noteTextView.text = "Flow note"
        editor.textViewDidChange(editor.noteTextView)
        editor.saveButton.sendActions(for: .touchUpInside)
        try await Self.waitUntil {
            try await fixture.repository.fetch(ownerScope: "", id: created.id)?.note == "Flow note"
        }
        try await Self.waitUntil { page.presentedViewController == nil }
        #expect(try await fixture.repository.listActive(ownerScope: "").count == 1)

        // Overlapping single-line selection creates a distinct same-start Moment.
        lyrics.select(range: first...first)
        let keepAgain = try #require(Self.button(in: page.view, titled: "Keep"))
        keepAgain.sendActions(for: .touchUpInside)
        try await Self.waitUntil { page.presentedViewController is MomentNoteComposerSheetViewController }
        let overlappingCreator = try #require(
            page.presentedViewController as? MomentNoteComposerSheetViewController
        )
        overlappingCreator.loadViewIfNeeded()
        overlappingCreator.saveButton.sendActions(for: .touchUpInside)
        try await Self.waitUntil {
            try await fixture.repository.listActive(ownerScope: "").count == 2
        }
        let rows = try await fixture.repository.listActive(ownerScope: "")
        #expect(rows.count == 2)
        #expect(rows.allSatisfy { $0.startMilliseconds == Int64(start) })
        #expect(Set(rows.map(\.id)).count == 2)
        let editedRow = try #require(rows.first { $0.id == created.id })
        #expect(editedRow.note == "Flow note")
        #expect(editedRow.endMilliseconds == Int64(end))
        let singleRow = try #require(rows.first { $0.id != created.id })
        #expect(singleRow.endMilliseconds == Int64(start))
        #expect(singleRow.note == nil)
    }

    @Test("Keep immediately followed by sign-in commits then claims on the shared queue")
    func keepImmediatelyFollowedBySignIn() async throws {
        let fixture = try await MomentsTestContextFixture.make()
        defer { fixture.cleanUp() }
        let window = try Self.mount(SubtitlesPageViewController(context: fixture.context))
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let page = try await Self.prepareDemo(fixture: fixture, window: window)
        #expect(page.momentWriteQueue === fixture.writeQueue)

        let lyrics = page.demoLyricsView
        let selectable = lyrics.lines.indices.filter {
            !lyrics.lines[$0].isUntranscribedGap
                && !lyrics.lines[$0].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let index = try #require(selectable.first)
        let expectedText = lyrics.lines[index].text.trimmingCharacters(in: .whitespacesAndNewlines)
        lyrics.select(range: index...index)
        try #require(Self.button(in: page.view, titled: "Keep")).sendActions(for: .touchUpInside)
        try await Self.waitUntil { page.presentedViewController is MomentNoteComposerSheetViewController }
        let composer = try #require(page.presentedViewController as? MomentNoteComposerSheetViewController)
        composer.loadViewIfNeeded()
        composer.noteTextView.text = "Queued signed-out note"
        composer.saveButton.sendActions(for: .touchUpInside)

        // Sign in immediately after Keep's submission was accepted (before the
        // queued write had a chance to finish) and enqueue the claim on the
        // same app-owned queue.
        fixture.auth.setCurrentUID("uid-A")
        let claimed = try await fixture.writeQueue.enqueueBarrier { repo in
            try await repo.claimAnonymous(ownerScope: "uid-A") { true }
        }
        #expect(claimed == 1, "claim runs strictly after the signed-out Keep write")
        try await Self.waitUntil {
            try await fixture.repository.listActive(ownerScope: "uid-A").count == 1
        }
        #expect(try await fixture.repository.listActive(ownerScope: "").isEmpty)
        let claimedRow = try #require(try await fixture.repository.listActive(ownerScope: "uid-A").first)
        #expect(claimedRow.quoteText == expectedText)
        #expect(claimedRow.note == "Queued signed-out note")
        #expect(composer.isInvalidated)
    }

    @Test("Summary quote at the same range never switches transcript Keep to Edit or steals its source")
    func summaryQuoteExcludedFromTranscriptMatching() async throws {
        let fixture = try await MomentsTestContextFixture.make()
        defer { fixture.cleanUp() }
        let window = try Self.mount(SubtitlesPageViewController(context: fixture.context))
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let page = try await Self.prepareDemo(fixture: fixture, window: window)
        let lyrics = page.demoLyricsView
        let selectable = lyrics.lines.indices.filter {
            !lyrics.lines[$0].isUntranscribedGap
                && !lyrics.lines[$0].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        try #require(selectable.count >= 2)
        let first = selectable[0]
        let last = selectable[1]
        let start = lyrics.lines[first].startMilliseconds
        let end = lyrics.lines[last].startMilliseconds
        let summary = Moment(
            enclosureURL: "demo://t5",
            episodeTitle: "Demo episode",
            showTitle: "Demo show",
            startMilliseconds: start,
            endMilliseconds: end,
            text: "Summary quote text",
            source: .summaryQuote
        )
        #expect(try await fixture.repository.add(summary, ownerScope: "") == .added)
        try await Task.sleep(for: .milliseconds(150))

        let candidates = SubtitlesPageViewController.transcriptMomentCandidates(
            episodeURL: "demo://t5",
            startMilliseconds: start,
            endMilliseconds: end,
            in: [summary]
        )
        #expect(candidates.isEmpty)
        let migrated = Moment(
            enclosureURL: "demo://t5",
            episodeTitle: "Demo episode",
            showTitle: "Demo show",
            startMilliseconds: start,
            endMilliseconds: end,
            text: "Migrated line",
            source: .migrated
        )
        #expect(SubtitlesPageViewController.transcriptMomentCandidates(
            episodeURL: "demo://t5",
            startMilliseconds: start,
            endMilliseconds: end,
            in: [summary, migrated]
        ).map(\.id) == [migrated.id])

        lyrics.select(range: first...last)
        #expect(Self.button(in: page.view, titled: "Keep") != nil)
        #expect(Self.button(in: page.view, titled: "Edit") == nil)
        try #require(Self.button(in: page.view, titled: "Keep")).sendActions(for: .touchUpInside)
        try await Self.waitUntil { page.presentedViewController is MomentNoteComposerSheetViewController }
        let composer = try #require(page.presentedViewController as? MomentNoteComposerSheetViewController)
        composer.loadViewIfNeeded()
        #expect(composer.isEditingExisting == false, "a summary quote must not be edited as a transcript Moment")
        composer.saveButton.sendActions(for: .touchUpInside)
        try await Self.waitUntil {
            try await fixture.repository.listActive(ownerScope: "").count == 2
        }
        let rows = try await fixture.repository.listActive(ownerScope: "")
        #expect(rows.contains { $0.source == "summary_quote" })
        #expect(rows.contains { $0.source == "transcript" })
    }

    @Test("VoiceOver over shared interior lines offers a labeled UUID chooser instead of deleting the first Moment")
    func voiceOverChooserForMultipleCoveringMoments() async throws {
        let fixture = try await MomentsTestContextFixture.make()
        defer { fixture.cleanUp() }
        let window = try Self.mount(SubtitlesPageViewController(context: fixture.context))
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let page = try await Self.prepareDemo(fixture: fixture, window: window)
        let lyrics = page.demoLyricsView
        let selectable = lyrics.lines.indices.filter {
            !lyrics.lines[$0].isUntranscribedGap
                && !lyrics.lines[$0].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        try #require(selectable.count >= 3)
        let first = selectable[0]
        let mid = selectable[1]
        let last = selectable[2]
        let m1 = Moment(
            enclosureURL: "demo://t5",
            episodeTitle: "Demo episode", showTitle: "Demo show",
            startMilliseconds: lyrics.lines[first].startMilliseconds,
            endMilliseconds: lyrics.lines[mid].startMilliseconds,
            text: "First covering Moment"
        )
        let m2 = Moment(
            enclosureURL: "demo://t5",
            episodeTitle: "Demo episode", showTitle: "Demo show",
            startMilliseconds: lyrics.lines[first].startMilliseconds,
            endMilliseconds: lyrics.lines[last].startMilliseconds,
            text: "Second covering Moment"
        )
        #expect(try await fixture.repository.add(m1, ownerScope: "") == .added)
        #expect(try await fixture.repository.add(m2, ownerScope: "") == .added)
        try await Task.sleep(for: .milliseconds(150))

        let covering = SubtitlesPageViewController.transcriptMomentsCovering(
            episodeURL: "demo://t5",
            milliseconds: lyrics.lines[first].startMilliseconds,
            in: try await fixture.repository.listActiveMoments(ownerScope: "")
        )
        #expect(Set(covering.map(\.id)) == [m1.id, m2.id])

        let actions = page.accessibilityActions(for: first)
        let names = actions.map(\.name)
        #expect(names.contains("Choose Moment (2)"))
        #expect(!names.contains("Remove moment"), "shared interior line must never silently remove the first Moment")
        #expect(!names.contains("Edit moment"))

        page.presentMomentChooser(for: [m1, m2])
        try await Self.waitUntil { page.presentedViewController is UIAlertController }
        let chooser = try #require(page.presentedViewController as? UIAlertController)
        let titles = chooser.actions.compactMap(\.title)
        #expect(titles.contains { $0.contains(m1.id.uuidString.lowercased()) })
        #expect(titles.contains { $0.contains(m2.id.uuidString.lowercased()) })
        #expect(titles.contains { $0.hasPrefix("Delete") && $0.contains(m1.id.uuidString.lowercased()) })
        chooser.dismiss(animated: false)
    }

    @Test("Stale A VoiceOver actions are rejected after A -> B and cannot edit or delete B's same-UUID Moment")
    func staleVoiceOverActionsAfterUIDTransition() async throws {
        let fixture = try await MomentsTestContextFixture.make(uid: "uid-A")
        defer { fixture.cleanUp() }
        let window = try Self.mount(
            SubtitlesPageViewController(
                context: fixture.context,
                momentRepository: fixture.repository,
                momentWriteQueue: fixture.writeQueue
            )
        )
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let page = try await Self.prepareDemo(fixture: fixture, window: window)
        let lyrics = page.demoLyricsView
        let selectable = lyrics.lines.indices.filter {
            !lyrics.lines[$0].isUntranscribedGap
                && !lyrics.lines[$0].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let first = try #require(selectable.first)
        let start = lyrics.lines[first].startMilliseconds
        let sharedID = UUID()
        let aMoment = Moment(
            id: sharedID,
            enclosureURL: "demo://t5",
            episodeTitle: "Demo episode", showTitle: "Demo show",
            startMilliseconds: start, endMilliseconds: start,
            text: "A moment"
        )
        #expect(try await fixture.repository.add(aMoment, ownerScope: "uid-A") == .added)
        try await Self.waitUntil {
            page.accessibilityActions(for: first).map(\.name).contains("Remove moment")
        }
        let oldActions = page.accessibilityActions(for: first)
        let oldEdit = try #require(oldActions.first { $0.name == "Edit moment" })
        let oldRemove = try #require(oldActions.first { $0.name == "Remove moment" })

        // B holds a different Moment with the same UUID and range.
        let bMoment = Moment(
            id: sharedID,
            enclosureURL: "demo://t5",
            episodeTitle: "Demo episode", showTitle: "Demo show",
            startMilliseconds: start, endMilliseconds: start,
            text: "B moment"
        )
        #expect(try await fixture.repository.add(bMoment, ownerScope: "uid-B") == .added)

        fixture.auth.setCurrentUID("uid-B")
        // Old callbacks from A are rejected immediately.
        #expect(oldEdit.actionHandler?(oldEdit) == false)
        #expect(oldRemove.actionHandler?(oldRemove) == false)
        #expect(page.presentedViewController == nil)
        // A's marks are cleared immediately and reload rebinds to B.
        try await Self.waitUntil {
            page.accessibilityActions(for: first).map(\.name).contains("Remove moment")
        }
        #expect(try await fixture.repository.listActive(ownerScope: "uid-B").count == 1)
        #expect(try await fixture.repository.listActive(ownerScope: "uid-A").count == 1)

        // A new VoiceOver action is bound to the B session.
        let newRemove = try #require(
            page.accessibilityActions(for: first).first { $0.name == "Remove moment" }
        )
        #expect(newRemove.actionHandler?(newRemove) == true)
        try await Self.waitUntil {
            try await fixture.repository.listActive(ownerScope: "uid-B").isEmpty
        }
        #expect(try await fixture.repository.listActive(ownerScope: "uid-A").count == 1)
    }

    @Test("Multi-line selection Share opens the quote card sheet with current display mode and canonical bounds")
    func selectionShareOpensQuoteCardSheet() async throws {
        let fixture = try await MomentsTestContextFixture.make()
        defer { fixture.cleanUp() }
        let window = try Self.mount(
            SubtitlesPageViewController(
                context: fixture.context,
                momentRepository: fixture.repository,
                momentWriteQueue: fixture.writeQueue
            )
        )
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let page = try await Self.prepareDemo(fixture: fixture, window: window)
        let lyrics = page.demoLyricsView
        let selectable = lyrics.lines.indices.filter {
            !lyrics.lines[$0].isUntranscribedGap
                && !lyrics.lines[$0].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        try #require(selectable.count >= 2)
        let first = selectable[0]
        let last = selectable[1]
        let start = lyrics.lines[first].startMilliseconds
        let end = lyrics.lines[last].startMilliseconds
        lyrics.select(range: first...last)
        let shareButton = try #require(Self.button(in: page.view, titled: "Share"))
        shareButton.sendActions(for: .touchUpInside)

        try await Self.waitUntil {
            page.presentedViewController is QuoteShareSheetViewController
        }
        let sheet = try #require(page.presentedViewController as? QuoteShareSheetViewController)
        sheet.loadViewIfNeeded()
        #expect(sheet.lastRenderedModel?.languageMode == .bilingual, "defaults to current transcript display mode")
        #expect(sheet.lastRenderedModel?.startMilliseconds == start)
        #expect(sheet.lastRenderedModel?.endMilliseconds == end)
        #expect(sheet.lastRenderedModel?.lines.count == 2)
        #expect(sheet.lastRenderedModel?.hasTranslation == true)
        #expect(sheet.languageControl.isHidden == false)
        #expect(sheet.noteToggleRow.isHidden == true)
        #expect(sheet.shareResolutionCallCount == 0, "demo:// feed is not eligible for public short links")
        sheet.dismiss(animated: false)
    }

    @Test("Same-range UUID/source replacement refreshes visible VoiceOver actions even when ranges match")
    func sameRangeReplacementRefreshesActions() async throws {
        let fixture = try await MomentsTestContextFixture.make()
        defer { fixture.cleanUp() }
        let window = try Self.mount(
            SubtitlesPageViewController(
                context: fixture.context,
                momentRepository: fixture.repository,
                momentWriteQueue: fixture.writeQueue
            )
        )
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        let page = try await Self.prepareDemo(fixture: fixture, window: window)
        let lyrics = page.demoLyricsView
        let selectable = lyrics.lines.indices.filter {
            !lyrics.lines[$0].isUntranscribedGap
                && !lyrics.lines[$0].text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        let first = try #require(selectable.first)
        let start = lyrics.lines[first].startMilliseconds
        let transcript = Moment(
            enclosureURL: "demo://t5",
            episodeTitle: "Demo episode", showTitle: "Demo show",
            startMilliseconds: start, endMilliseconds: start,
            text: "Transcript moment"
        )
        #expect(try await fixture.repository.add(transcript, ownerScope: "") == .added)
        try await Self.waitUntil {
            page.accessibilityActions(for: first).map(\.name).contains("Remove moment")
        }
        let cellActions: () -> [String] = {
            (lyrics.collectionView.cellForItem(at: IndexPath(item: first, section: 0)) as? LyricLineCell)?
                .accessibilityCustomActions?.map(\.name) ?? []
        }
        try await Self.waitUntil { cellActions().contains("Remove moment") }

        // Replace with a summary quote at the exact same [start, end] range;
        // covered ranges are identical but transcript actions must switch to Keep.
        #expect(try await fixture.repository.remove(id: transcript.id, ownerScope: "") == true)
        let summary = Moment(
            enclosureURL: "demo://t5",
            episodeTitle: "Demo episode", showTitle: "Demo show",
            startMilliseconds: start, endMilliseconds: start,
            text: "Summary quote",
            source: .summaryQuote
        )
        #expect(try await fixture.repository.add(summary, ownerScope: "") == .added)
        try await Self.waitUntil {
            let names = page.accessibilityActions(for: first).map(\.name)
            return names.contains("Keep moment") && !names.contains("Remove moment")
        }
        try await Self.waitUntil {
            lyrics.keptRanges == [start...start]
                && cellActions().contains("Keep moment")
                && !cellActions().contains("Remove moment")
        }
        #expect(lyrics.keptRanges == [start...start], "ranges are unchanged while identities changed")
    }
}

#endif
