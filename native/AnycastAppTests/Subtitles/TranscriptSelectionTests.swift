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

    @Test("Selection survives V2 async word-payload reload and clears when switching episodes")
    func selectionSurvivesWordPayloadReload() {
        let lyrics = LyricsView()
        let window = LyricsViewScrollTests.mount(lyrics, size: CGSize(width: 402, height: 420))
        defer { window.isHidden = true }

        let lineOnly = [
            LyricLine(startMilliseconds: 0, endMilliseconds: 2_000, text: "First sentence.", translation: nil),
            LyricLine(startMilliseconds: 2_500, endMilliseconds: 5_000, text: "Second sentence.", translation: nil),
        ]
        lyrics.updateDocument(lines: lineOnly, positionMilliseconds: 0)
        window.layoutIfNeeded()

        lyrics.select(1)
        #expect(lyrics.selectedIndex == 1)

        // Async V2 word-level hydration & translation arrival for the same transcript must not wipe selection.
        let hydratedWithWords = [
            LyricLine(
                startMilliseconds: 0,
                endMilliseconds: 2_000,
                text: "First sentence.",
                translation: "第一句。",
                words: [LyricWord(startMilliseconds: 0, endMilliseconds: 900, endCharacterCount: 5)]
            ),
            LyricLine(
                startMilliseconds: 2_500,
                endMilliseconds: 5_000,
                text: "Second sentence.",
                translation: "第二句。",
                words: [LyricWord(startMilliseconds: 2_500, endMilliseconds: 3_500, endCharacterCount: 6)]
            ),
        ]
        lyrics.updateDocument(lines: hydratedWithWords, positionMilliseconds: 0)
        #expect(lyrics.selectedIndex == 1, "same-line V2 word/translation reload must keep selection")

        // Replacing with a different episode's transcript clears the selection.
        let otherEpisode = [
            LyricLine(startMilliseconds: 0, endMilliseconds: 2_000, text: "Different episode.", translation: nil),
        ]
        lyrics.updateDocument(lines: otherEpisode, positionMilliseconds: 0)
        #expect(lyrics.selectedIndex == nil, "switching episodes must clear selection")
    }

    @Test("ChatInputBar with a quote chip keeps the V2 Stop button active while streaming")
    func quotedChatInputBarKeepsStopButton() throws {
        let bar = ChatInputBar()
        var stopped = false
        bar.onStop = { stopped = true }
        bar.setQuote("Quoted transcript line")

        let send = try #require(Self.findButton(in: bar, labeled: "Send message"))
        #expect(send.isEnabled, "quote alone enables Send when idle")

        bar.setSending(true)
        #expect(send.isEnabled && send.accessibilityLabel == "Stop generating")
        send.sendActions(for: .touchUpInside)
        #expect(stopped, "tapping Stop during streaming must invoke onStop even when a quote chip is attached")
    }

    private static func findButton(in view: UIView, labeled label: String) -> UIButton? {
        if let button = view as? UIButton, button.accessibilityLabel == label { return button }
        for subview in view.subviews {
            if let found = findButton(in: subview, labeled: label) { return found }
        }
        return nil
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
        #expect(lyrics.selectedRange == nil)
        lyrics.select(a)
        #expect(lyrics.selectedRange == a...a)
        #expect(lyrics.selectedIndex == a)
        #expect(!lyrics.isFollowing, "selection pauses following")
        try await Task.sleep(for: .milliseconds(500))

        let collection = lyrics.collectionView
        collection.delegate?.collectionView?(collection, didSelectItemAt: IndexPath(item: b, section: 0))
        #expect(lyrics.selectedRange == a...b, "a tap expands the contiguous range across selectable lines")
        #expect(controller.demoCapsuleID != "undo-\(lyrics.lines[b].startMilliseconds)", "no seek while selected")
        try await Task.sleep(for: .milliseconds(600))

        collection.delegate?.collectionView?(collection, didSelectItemAt: IndexPath(item: b, section: 0))
        #expect(lyrics.selectedRange == a...a, "tapping a boundary contracts the range by one selectable line")
        collection.delegate?.collectionView?(collection, didSelectItemAt: IndexPath(item: a, section: 0))
        #expect(lyrics.selectedRange == nil, "tapping the sole selected line clears it")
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
