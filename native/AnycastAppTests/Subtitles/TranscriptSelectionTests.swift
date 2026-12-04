import UIKit
import Testing
@testable import Anycast

#if DEBUG
/// Long-press selection of a transcript line and the quoted chat question.
@MainActor
struct TranscriptSelectionTests {

    @Test("Question composition over a quote")
    func questionComposition() {
        #expect(ChatViewController.question(text: "hi", quote: nil) == "hi")
        #expect(ChatViewController.question(text: " why? ", quote: "abc")
            == "About this part of the episode: \"abc\"\n\nwhy?")
        #expect(ChatViewController.question(text: "  ", quote: "abc")
            == "About this part of the episode: \"abc\"\n\nCan you explain this part?")
    }

    @Test("Selecting, moving and clearing a line; tap seeks only without a selection")
    func selectMoveClear() async throws {
        guard let context = (UIApplication.shared.delegate as? AppDelegate)?.environment.uiContext,
              let window = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene })
                .flatMap(\.windows).first(where: \.isKeyWindow)
        else {
            print("App environment not ready; skipping selection test")
            return
        }
        var top = window.rootViewController
        for _ in 0..<40 {
            top = window.rootViewController
            while let next = top?.presentedViewController { top = next }
            if let top, top.view.window != nil, !top.isBeingPresented, top.transitionCoordinator == nil { break }
            try await Task.sleep(for: .milliseconds(250))
        }
        let controller = SubtitlesPageViewController(context: context)
        controller.modalPresentationStyle = .fullScreen
        top?.present(controller, animated: false)
        try await Task.sleep(for: .milliseconds(600))
        controller.activateDemoDocument()
        controller.view.backgroundColor = Theme.playerBackground // standalone host has no player base
        defer { controller.dismiss(animated: false) }
        try await Task.sleep(for: .milliseconds(1200))
        #expect(controller.view.window != nil, "the page must be on screen")

        let lyrics = controller.demoLyricsView
        let text = lyrics.lines.indices.filter { !lyrics.lines[$0].text.trimmingCharacters(in: .whitespaces).isEmpty }
        let (a, b, c) = (text[text.count - 2], text[text.count - 1], text[text.count - 2])
        #expect(lyrics.selectedIndex == nil)
        lyrics.select(a)
        #expect(lyrics.selectedIndex == a)
        #expect(!lyrics.isFollowing, "selection pauses following")
        try await Task.sleep(for: .milliseconds(500))

        let collection = lyrics.collectionView
        collection.delegate?.collectionView?(collection, didSelectItemAt: IndexPath(item: b, section: 0))
        #expect(lyrics.selectedIndex == b, "a tap moves the selection")
        #expect(controller.demoCapsuleID != "undo-\(lyrics.lines[b].startMilliseconds)", "no seek while selected")
        try await Task.sleep(for: .milliseconds(600))

        collection.delegate?.collectionView?(collection, didSelectItemAt: IndexPath(item: b, section: 0))
        #expect(lyrics.selectedIndex == nil, "tapping the selected line clears it")
        #expect(lyrics.isFollowing, "clearing resumes following")

        lyrics.select(c)
        controller.openChat(quote: lyrics.lines[c].text)
        try await Task.sleep(for: .milliseconds(1200))
        var chat = window.rootViewController
        while let next = chat?.presentedViewController { chat = next }
        #expect((chat as? ChatViewController)?.inputBar.quote == lyrics.lines[c].text.trimmingCharacters(in: .whitespacesAndNewlines))
        chat?.dismiss(animated: false)
    }

}
#endif
