import Foundation
import Testing
import UIKit
import AnycastKit
@testable import Anycast

/// Hosted check of the Moments screen and note composer: signed-out banner,
/// multi-line cards, filters, UUID deletion, zero-input save, note edit,
/// scope-guarded UID transitions, duplicate draft preservation, and Markdown
/// export cleanup on cancellation/error.
@MainActor
struct MomentsViewControllerTests {

    private static func allViews(in view: UIView) -> [UIView] {
        view.subviews.flatMap { [$0] + allViews(in: $0) }
    }

    private static func visibleTexts(in view: UIView) -> [String] {
        allViews(in: view).compactMap { candidate -> String? in
            guard let label = candidate as? UILabel else { return nil }
            var node: UIView? = label
            while let current = node {
                if current.isHidden || current.alpha == 0 { return nil }
                node = current.superview
            }
            return label.text
        }
    }

    private static func button(in view: UIView, identifier: String) -> UIButton? {
        allViews(in: view).compactMap { $0 as? UIButton }
            .first { $0.accessibilityIdentifier == identifier }
    }

    private static func button(in view: UIView, labeled label: String) -> UIButton? {
        allViews(in: view).compactMap { $0 as? UIButton }.first {
            $0.accessibilityLabel == label || $0.configuration?.title == label
        }
    }

    private static func moment(
        id: UUID = UUID(),
        episodeURL: String,
        episodeTitle: String,
        showTitle: String,
        start: Int,
        end: Int? = nil,
        text: String,
        translation: String? = nil,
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
            translation: translation,
            note: note,
            source: source
        )
    }

    private static func waitUntil(
        timeout: TimeInterval = 4,
        _ condition: @escaping () async throws -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(try await condition())
    }

    private static func exportDirectories() -> Set<URL> {
        let fileManager = FileManager.default
        let urls = (try? fileManager.contentsOfDirectory(
            at: fileManager.temporaryDirectory,
            includingPropertiesForKeys: nil
        )) ?? []
        return Set(urls.filter { $0.lastPathComponent.hasPrefix("moments-export-") })
    }

    private static func mount(_ controller: UIViewController) throws -> UIWindow {
        let scene = try #require(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }
        )
        let window = UIWindow(windowScene: scene)
        window.rootViewController = controller
        window.isHidden = false
        controller.view.layoutIfNeeded()
        return window
    }

    @Test("Moments screen shows signed-out banner, multi-line cards, filters, UUID delete, and export cleanup")
    func screenContentFiltersDeleteAndExport() async throws {
        let fixture = try await MomentsTestContextFixture.make()
        defer { fixture.cleanUp() }

        let episodeA = "https://example.test/a.mp3"
        let episodeB = "https://example.test/b.mp3"
        let first = Self.moment(
            episodeURL: episodeA, episodeTitle: "Alpha Episode", showTitle: "Alpha Show",
            start: 731_000, end: 754_000,
            text: "First line\nSecond line\nThird line", translation: "翻译", note: "Remember this"
        )
        let overlapping = Self.moment(
            episodeURL: episodeA, episodeTitle: "Alpha Episode", showTitle: "Alpha Show",
            start: 731_000, end: 731_000, text: "Overlapping single line"
        )
        let summary = Self.moment(
            episodeURL: episodeB, episodeTitle: "Beta Episode", showTitle: "Beta Show",
            start: 61_000, text: "Summary quote", source: .summaryQuote
        )
        for moment in [first, overlapping, summary] {
            #expect(try await fixture.repository.add(moment, ownerScope: "") == .added)
        }

        let controller = MomentsViewController(
            context: fixture.context,
            database: fixture.database,
            momentRepository: fixture.repository,
            momentWriteQueue: fixture.writeQueue
        )
        let window = try Self.mount(controller)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        await controller.reloadMoments()
        controller.view.layoutIfNeeded()

        let texts = Self.visibleTexts(in: controller.view)
        #expect(texts.contains("Moments"))
        #expect(texts.contains("Saved on this iPhone only"))
        #expect(texts.contains("Sign in to sync your Moments across devices."))
        #expect(Self.button(in: controller.view, labeled: "Sign In") != nil)
        #expect(Self.button(in: controller.view, labeled: "Export Markdown") != nil)
        #expect(texts.contains("First line\nSecond line\nThird line"))
        #expect(texts.contains("翻译"))
        #expect(texts.contains("Note"))
        #expect(texts.contains("Remember this"))
        #expect(texts.contains("3 lines · Transcript"))
        #expect(texts.contains("AI Summary"))
        #expect(texts.contains("Summary quote"))
        #expect(Self.button(in: controller.view, identifier: "moments-filter-all") != nil)
        let betaFilter = Self.button(in: controller.view, identifier: "moments-filter-\(episodeB)")
        #expect(betaFilter != nil)

        betaFilter?.sendActions(for: .touchUpInside)
        let betaTexts = Self.visibleTexts(in: controller.view)
        #expect(betaTexts.contains("Summary quote"))
        #expect(!betaTexts.contains("First line\nSecond line\nThird line"))
        Self.button(in: controller.view, identifier: "moments-filter-all")?
            .sendActions(for: .touchUpInside)
        #expect(Self.visibleTexts(in: controller.view).contains("First line\nSecond line\nThird line"))

        let cards = Self.allViews(in: controller.view).compactMap { $0 as? MomentCardView }
        let targetCard = try #require(cards.first { $0.quoteLabel.text == "Overlapping single line" })
        let deleteButton = try #require(Self.button(in: targetCard, labeled: "Delete"))
        deleteButton.sendActions(for: .touchUpInside)
        try await Self.waitUntil {
            try await fixture.repository.listActive(ownerScope: "").count == 2
        }
        let remaining = try await fixture.repository.listActive(ownerScope: "")
        #expect(Set(remaining.map(\.id)) == [first.canonicalID, summary.canonicalID])
        #expect(try await fixture.repository.fetch(ownerScope: "", id: first.id)?.quoteText == "First line\nSecond line\nThird line")

        let exported = try MomentsViewController.writeMarkdownExport(moments: [first, summary])
        #expect(exported.fileURL.lastPathComponent == "Moments.md")
        #expect(FileManager.default.fileExists(atPath: exported.fileURL.path))
        let markdown = try String(contentsOf: exported.fileURL, encoding: .utf8)
        #expect(markdown == MomentMarkdownExporter.markdown(for: [first, summary]))
        #expect(markdown.contains("> First line\n> Second line\n> Third line"))
        MomentsViewController.cleanUpMarkdownExport(
            fileURL: exported.fileURL, directory: exported.directory
        )
        #expect(!FileManager.default.fileExists(atPath: exported.fileURL.path))
        #expect(!FileManager.default.fileExists(atPath: exported.directory.path))
    }

    @Test("Composer saves zero-input Moments, edits notes, and deletes by UUID preserving overlaps")
    func composerCreateEditDelete() async throws {
        let fixture = try await MomentsTestContextFixture.make()
        defer { fixture.cleanUp() }

        let draft = Self.moment(
            episodeURL: "https://example.test/composer.mp3",
            episodeTitle: "Composer Episode", showTitle: "Show",
            start: 10_000, end: 12_000, text: "Line one\nLine two"
        )
        let creator = MomentNoteComposerSheetViewController(
            context: fixture.context, mode: .create(draft), writeQueue: fixture.writeQueue
        )
        creator.loadViewIfNeeded()
        #expect(Self.visibleTexts(in: creator.view).contains("Add a note (optional)"))
        #expect(creator.deleteButton.isHidden)
        #expect(creator.saveButton.isEnabled)
        creator.saveButton.sendActions(for: .touchUpInside)
        try await Self.waitUntil {
            try await fixture.repository.listActive(ownerScope: "").count == 1
        }
        let createdRow = try #require(try await fixture.repository.listActive(ownerScope: "").first)
        #expect(createdRow.id == draft.canonicalID)
        #expect(createdRow.note == nil)
        #expect(createdRow.quoteText == "Line one\nLine two")
        #expect(createdRow.startMilliseconds == 10_000)
        #expect(createdRow.endMilliseconds == 12_000)

        let overlapping = Self.moment(
            episodeURL: "https://example.test/composer.mp3",
            episodeTitle: "Composer Episode", showTitle: "Show",
            start: 10_000, end: 10_000, text: "Line one"
        )
        #expect(try await fixture.repository.add(overlapping, ownerScope: "") == .added)

        let editor = MomentNoteComposerSheetViewController(
            context: fixture.context, mode: .edit(overlapping), writeQueue: fixture.writeQueue
        )
        editor.loadViewIfNeeded()
        #expect(!editor.deleteButton.isHidden)
        editor.noteTextView.text = "A personal note"
        editor.textViewDidChange(editor.noteTextView)
        #expect(editor.placeholderLabel.isHidden)
        editor.saveButton.sendActions(for: .touchUpInside)
        try await Self.waitUntil {
            try await fixture.repository.fetch(ownerScope: "", id: overlapping.id)?.note == "A personal note"
        }
        #expect(try await fixture.repository.fetch(ownerScope: "", id: overlapping.id)?.note == "A personal note")
        #expect(try await fixture.repository.fetch(ownerScope: "", id: draft.id)?.note == nil)
        #expect(try await fixture.repository.fetch(ownerScope: "", id: draft.id)?.quoteText == "Line one\nLine two")

        let deleter = MomentNoteComposerSheetViewController(
            context: fixture.context, mode: .edit(overlapping), writeQueue: fixture.writeQueue
        )
        deleter.loadViewIfNeeded()
        deleter.deleteButton.sendActions(for: .touchUpInside)
        try await Self.waitUntil {
            try await fixture.repository.listActive(ownerScope: "").count == 1
        }
        let rows = try await fixture.repository.listActive(ownerScope: "")
        #expect(rows.map(\.id) == [draft.canonicalID])
        #expect(try await fixture.repository.fetch(ownerScope: "", id: draft.id)?.quoteText == "Line one\nLine two")
    }

    @Test("Duplicate create preserves the note draft and offers editing the resolved existing UUID")
    func duplicatePreservesDraftAndOffersEdit() async throws {
        let fixture = try await MomentsTestContextFixture.make()
        defer { fixture.cleanUp() }

        let existing = Self.moment(
            episodeURL: "https://example.test/dup.mp3",
            episodeTitle: "Dup Episode", showTitle: "Show",
            start: 5_000, end: 6_000, text: "Duplicate passage",
            note: "Old note"
        )
        #expect(try await fixture.repository.add(existing, ownerScope: "") == .added)

        let draft = Self.moment(
            episodeURL: "https://example.test/dup.mp3",
            episodeTitle: "Dup Episode", showTitle: "Show",
            start: 5_000, end: 6_000, text: "Duplicate passage"
        )
        let composer = MomentNoteComposerSheetViewController(
            context: fixture.context, mode: .create(draft), writeQueue: fixture.writeQueue
        )
        let host = UIViewController()
        let window = try Self.mount(host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        host.present(composer, animated: false)
        try await Self.waitUntil { host.presentedViewController === composer }
        composer.loadViewIfNeeded()
        composer.noteTextView.text = "User draft note"
        composer.saveButton.sendActions(for: .touchUpInside)

        try await Self.waitUntil { composer.presentedViewController is UIAlertController }
        // No new row and no "Moment kept" dismissal.
        #expect(try await fixture.repository.listActive(ownerScope: "").count == 1)
        #expect(host.presentedViewController === composer)
        #expect(composer.noteTextView.text == "User draft note", "note draft is preserved on duplicate")
        #expect(composer.pendingDuplicateMoment?.id == existing.id)
        let alert = try #require(composer.presentedViewController as? UIAlertController)
        #expect(alert.actions.contains { $0.title == "Edit Existing Moment" })
        alert.dismiss(animated: false)
        composer.resolveDuplicateByEditingExisting()
        #expect(composer.isEditingExisting, "duplicate offer resolves to editing the existing UUID")
        #expect(!composer.deleteButton.isHidden)
        #expect(composer.noteTextView.text == "User draft note")
        composer.saveButton.sendActions(for: .touchUpInside)

        try await Self.waitUntil {
            try await fixture.repository.fetch(ownerScope: "", id: existing.id)?.note == "User draft note"
        }
        let rows = try await fixture.repository.listActive(ownerScope: "")
        #expect(rows.map(\.id) == [existing.canonicalID])
        #expect(rows.first?.note == "User draft note")
        #expect(rows.first?.quoteText == "Duplicate passage")
    }

    @Test("Zero-input duplicate -> Edit Existing seeds the stored note so an unchanged Save preserves it")
    func zeroInputDuplicatePreservesStoredNote() async throws {
        let fixture = try await MomentsTestContextFixture.make()
        defer { fixture.cleanUp() }

        let existing = Self.moment(
            episodeURL: "https://example.test/dup-zero.mp3",
            episodeTitle: "Dup Zero", showTitle: "Show",
            start: 7_000, end: 8_000, text: "Duplicate zero passage",
            note: "Stored note"
        )
        #expect(try await fixture.repository.add(existing, ownerScope: "") == .added)
        let draft = Self.moment(
            episodeURL: "https://example.test/dup-zero.mp3",
            episodeTitle: "Dup Zero", showTitle: "Show",
            start: 7_000, end: 8_000, text: "Duplicate zero passage"
        )
        let composer = MomentNoteComposerSheetViewController(
            context: fixture.context, mode: .create(draft), writeQueue: fixture.writeQueue
        )
        let host = UIViewController()
        let window = try Self.mount(host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        host.present(composer, animated: false)
        try await Self.waitUntil { host.presentedViewController === composer }
        composer.loadViewIfNeeded()
        #expect(composer.noteTextView.text.isEmpty)
        composer.saveButton.sendActions(for: .touchUpInside)

        try await Self.waitUntil { composer.presentedViewController is UIAlertController }
        #expect(composer.pendingDuplicateMoment?.id == existing.id)
        let alert = try #require(composer.presentedViewController as? UIAlertController)
        alert.dismiss(animated: false)
        composer.resolveDuplicateByEditingExisting()
        #expect(composer.isEditingExisting)
        #expect(composer.noteTextView.text == "Stored note",
                "empty draft is seeded with the stored note when editing the duplicate")
        composer.saveButton.sendActions(for: .touchUpInside)
        try await Self.waitUntil {
            host.presentedViewController == nil
        }
        let row = try #require(try await fixture.repository.fetch(ownerScope: "", id: existing.id))
        #expect(row.note == "Stored note", "saving unchanged must not wipe the stored note")
        #expect(try await fixture.repository.listActive(ownerScope: "").count == 1)
    }

    // MARK: - UID transitions

    private func makeSignedInScreenFixture(uid: String) async throws -> (
        fixture: MomentsTestContextFixture,
        controller: MomentsViewController,
        window: UIWindow,
        row: MomentRow
    ) {
        let fixture = try await MomentsTestContextFixture.make(uid: uid)
        let moment = Self.moment(
            episodeURL: "https://example.test/transition.mp3",
            episodeTitle: "Transition Episode", showTitle: "Show",
            start: 10_000, end: 12_000, text: "Transition passage",
            note: "Original note"
        )
        #expect(try await fixture.repository.add(moment, ownerScope: uid) == .added)
        let controller = MomentsViewController(
            context: fixture.context,
            database: fixture.database,
            momentRepository: fixture.repository,
            momentWriteQueue: fixture.writeQueue
        )
        let window = try Self.mount(controller)
        await controller.reloadMoments()
        controller.view.layoutIfNeeded()
        let row = try #require(try await fixture.repository.fetch(ownerScope: uid, id: moment.id))
        return (fixture, controller, window, row)
    }

    private func assertComposerDismissedOnTransition(from uid: String, to nextUID: String?) async throws {
        let setup = try await makeSignedInScreenFixture(uid: uid)
        defer {
            setup.window.isHidden = true
            setup.window.rootViewController = nil
            setup.fixture.cleanUp()
        }
        let cards = Self.allViews(in: setup.controller.view).compactMap { $0 as? MomentCardView }
        let card = try #require(cards.first)
        try #require(Self.button(in: card, labeled: "Edit Note")).sendActions(for: .touchUpInside)
        try await Self.waitUntil {
            setup.controller.presentedViewController is MomentNoteComposerSheetViewController
        }
        let composer = try #require(
            setup.controller.presentedViewController as? MomentNoteComposerSheetViewController
        )
        composer.loadViewIfNeeded()
        composer.noteTextView.text = "Stale note"

        setup.fixture.auth.setCurrentUID(nextUID)
        try await Self.waitUntil { setup.controller.presentedViewController == nil }
        #expect(composer.isInvalidated)
        #expect(!composer.saveButton.isEnabled)
        // A stale sheet can never write into the next or signed-out scope.
        let nextScope = nextUID ?? ""
        #expect(try await setup.fixture.repository.listActive(ownerScope: nextScope).isEmpty)
        let original = try #require(try await setup.fixture.repository.fetch(ownerScope: uid, id: setup.row.id))
        #expect(original.note == "Original note")
    }

    private func assertShareDismissedOnTransition(from uid: String, to nextUID: String?) async throws {
        let setup = try await makeSignedInScreenFixture(uid: uid)
        defer {
            setup.window.isHidden = true
            setup.window.rootViewController = nil
            setup.fixture.cleanUp()
        }
        let cards = Self.allViews(in: setup.controller.view).compactMap { $0 as? MomentCardView }
        let card = try #require(cards.first)
        try #require(Self.button(in: card, labeled: "Share")).sendActions(for: .touchUpInside)
        try await Self.waitUntil {
            setup.controller.presentedViewController is QuoteShareSheetViewController
        }
        let sheet = try #require(
            setup.controller.presentedViewController as? QuoteShareSheetViewController
        )
        sheet.loadViewIfNeeded()
        #expect(sheet.includeNoteSwitch.isOn == false, "Moment note starts opt-in off")
        #expect(sheet.noteToggleRow.isHidden == false)
        setup.fixture.auth.setCurrentUID(nextUID)
        try await Self.waitUntil { setup.controller.presentedViewController == nil }
        #expect(sheet.isInvalidated)
    }

    private func assertExportDismissedAndCleanedOnTransition(
        from uid: String, to nextUID: String?
    ) async throws {
        let setup = try await makeSignedInScreenFixture(uid: uid)
        defer {
            setup.window.isHidden = true
            setup.window.rootViewController = nil
            setup.fixture.cleanUp()
        }
        let before = Self.exportDirectories()
        try #require(Self.button(in: setup.controller.view, labeled: "Export Markdown"))
            .sendActions(for: .touchUpInside)
        try await Self.waitUntil {
            setup.controller.presentedViewController is UIActivityViewController
        }
        let staged = Self.exportDirectories().subtracting(before)
        let stagedDirectory = try #require(staged.first)
        #expect(FileManager.default.fileExists(
            atPath: stagedDirectory.appendingPathComponent("Moments.md").path
        ))
        setup.fixture.auth.setCurrentUID(nextUID)
        try await Self.waitUntil { setup.controller.presentedViewController == nil }
        try await Self.waitUntil { !FileManager.default.fileExists(atPath: stagedDirectory.path) }
    }

    @Test("A -> B transition dismisses open composer/share/export and cleans staged files")
    func transitionAToB() async throws {
        try await assertComposerDismissedOnTransition(from: "uid-A", to: "uid-B")
        try await assertShareDismissedOnTransition(from: "uid-A", to: "uid-B")
        try await assertExportDismissedAndCleanedOnTransition(from: "uid-A", to: "uid-B")
    }

    @Test("A -> signed-out transition dismisses open composer/share/export and cleans staged files")
    func transitionAToNil() async throws {
        try await assertComposerDismissedOnTransition(from: "uid-A", to: nil)
        try await assertShareDismissedOnTransition(from: "uid-A", to: nil)
        try await assertExportDismissedAndCleanedOnTransition(from: "uid-A", to: nil)
    }

    @Test("Export sheet cleans its staged file on both cancellation and error completion callbacks")
    func exportCompletionCancellationAndErrorCleanup() async throws {
        let fixture = try await MomentsTestContextFixture.make()
        defer { fixture.cleanUp() }
        let moment = Self.moment(
            episodeURL: "https://example.test/export.mp3",
            episodeTitle: "Export Episode", showTitle: "Show",
            start: 1_000, text: "Exported line"
        )
        #expect(try await fixture.repository.add(moment, ownerScope: "") == .added)
        let controller = MomentsViewController(
            context: fixture.context,
            database: fixture.database,
            momentRepository: fixture.repository,
            momentWriteQueue: fixture.writeQueue
        )
        let window = try Self.mount(controller)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        await controller.reloadMoments()
        controller.view.layoutIfNeeded()

        for isError in [false, true] {
            let before = Self.exportDirectories()
            try #require(Self.button(in: controller.view, labeled: "Export Markdown"))
                .sendActions(for: .touchUpInside)
            try await Self.waitUntil {
                controller.presentedViewController is UIActivityViewController
            }
            let staged = Self.exportDirectories().subtracting(before)
            let directory = try #require(staged.first)
            let activity = try #require(controller.presentedViewController as? UIActivityViewController)
            if isError {
                let error = NSError(domain: "test.export", code: 1)
                activity.completionWithItemsHandler?(nil, false, nil, error)
            } else {
                activity.completionWithItemsHandler?(nil, false, nil, nil)
            }
            try await Self.waitUntil { !FileManager.default.fileExists(atPath: directory.path) }
            activity.dismiss(animated: false)
            try await Self.waitUntil { controller.presentedViewController == nil }
        }
    }
}
