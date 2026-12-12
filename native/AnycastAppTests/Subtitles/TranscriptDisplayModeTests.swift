import Foundation
import UIKit
import Testing
import AnycastKit
@testable import Anycast

/// Display modes (`Original` / `Bilingual` / `Translation only`, plus the
/// bilingual order toggle) are presentation-only: the `LyricLine` keeps its
/// original text, translation, word timings and segment end, while rendering,
/// find and copy/export follow the active choice.
@MainActor
struct TranscriptDisplayModeTests {

    // MARK: - Preferences persistence

    @Test("Display preferences default to bilingual/original-first and persist a round trip")
    func preferencesPersistence() throws {
        let suiteName = "transcript-display-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = TranscriptDisplayPreferencesStore(defaults: defaults)
        #expect(store.load() == TranscriptDisplayPreferences())
        #expect(store.load().mode == .bilingual)
        #expect(store.load().translationFirst == false)

        store.save(TranscriptDisplayPreferences(mode: .translation, translationFirst: true))
        let reloaded = TranscriptDisplayPreferencesStore(defaults: defaults).load()
        #expect(reloaded.mode == .translation)
        #expect(reloaded.translationFirst)

        // An unknown stored value falls back to the default mode instead of
        // breaking the transcript.
        defaults.set("bogus", forKey: "transcript.display.mode")
        #expect(TranscriptDisplayPreferencesStore(defaults: defaults).load().mode == .bilingual)
    }

    // MARK: - Styling combinations

    private func alpha(_ color: UIColor?) -> CGFloat {
        guard let color else { return -1 }
        var value: CGFloat = 0
        color.getRed(nil, green: nil, blue: nil, alpha: &value)
        return value
    }

    private func font(at index: Int, in string: NSAttributedString) -> UIFont? {
        string.attribute(.font, at: index, effectiveRange: nil) as? UIFont
    }

    private func foreground(at index: Int, in string: NSAttributedString) -> UIColor? {
        string.attribute(.foregroundColor, at: index, effectiveRange: nil) as? UIColor
    }

    private let line = LyricLine(
        startMilliseconds: 0,
        endMilliseconds: 3_000,
        text: "Hello world",
        translation: "你好世界",
        words: [
            LyricWord(startMilliseconds: 0, endMilliseconds: 800, endCharacterCount: 5),
            LyricWord(startMilliseconds: 1_000, endMilliseconds: 2_000, endCharacterCount: 11),
        ]
    )

    @Test("Original mode renders only the original text with the V2 word split")
    func originalMode() {
        let rendered = LyricsTextStyling.attributedText(
            for: line,
            state: .active(spokenCharacters: 8),
            display: TranscriptDisplayPreferences(mode: .original),
            traits: nil
        )
        #expect(rendered.string == "Hello world")
        #expect(alpha(foreground(at: 4, in: rendered)) == 1, "spoken prefix keeps full alpha")
        #expect(abs(alpha(foreground(at: 10, in: rendered)) - LyricsTextStyling.activeRestAlpha) < 0.01,
                "unspoken tail dims")
        #expect(alpha(foreground(at: 4, in: styledUpcoming(line, .original))) < 1)
    }

    @Test("Bilingual original-first renders original (bold) above translation (meta)")
    func bilingualOriginalFirst() {
        let rendered = LyricsTextStyling.attributedText(
            for: line,
            state: .active(spokenCharacters: 8),
            display: TranscriptDisplayPreferences(mode: .bilingual),
            traits: nil
        )
        #expect(rendered.string == "Hello world\n你好世界")
        let translationStart = "Hello world\n".utf16.count
        #expect(font(at: 0, in: rendered)?.pointSize == 22)
        #expect((font(at: translationStart, in: rendered)?.pointSize ?? 22) < 22,
                "the translation uses the meta font")
        #expect(alpha(foreground(at: 4, in: rendered)) == 1)
        #expect(abs(alpha(foreground(at: 10, in: rendered)) - LyricsTextStyling.activeRestAlpha) < 0.01)
    }

    @Test("Bilingual translation-first emphasizes translation and keeps the words split on the original below")
    func bilingualTranslationFirst() {
        let rendered = LyricsTextStyling.attributedText(
            for: line,
            state: .active(spokenCharacters: 8),
            display: TranscriptDisplayPreferences(mode: .bilingual, translationFirst: true),
            traits: nil
        )
        #expect(rendered.string == "你好世界\nHello world")

        let translationLength = ("你好世界" as NSString).length
        let originalStart = translationLength + 1
        #expect(font(at: 0, in: rendered)?.pointSize == 22)
        #expect((font(at: originalStart, in: rendered)?.pointSize ?? 22) < 22)
        #expect(alpha(foreground(at: 0, in: rendered)) == 1, "translation is the full-alpha primary slot")

        // "Hello wo" (8 chars) is spoken; the tail dims even in the meta slot.
        #expect(alpha(foreground(at: originalStart, in: rendered)) == 1)
        #expect(alpha(foreground(at: originalStart + 7, in: rendered)) == 1)
        #expect(abs(alpha(foreground(at: originalStart + 8, in: rendered)) - LyricsTextStyling.activeRestAlpha) < 0.01)

        // Spoken/upcoming states use the standard muted alphas on both slots.
        let upcoming = LyricsTextStyling.attributedText(
            for: line,
            state: .upcoming,
            display: TranscriptDisplayPreferences(mode: .bilingual, translationFirst: true),
            traits: nil
        )
        #expect(abs(alpha(foreground(at: 0, in: upcoming)) - LyricsTextStyling.upcomingAlpha) < 0.01)
        #expect(abs(alpha(foreground(at: originalStart, in: upcoming)) - LyricsTextStyling.upcomingAlpha) < 0.01)
    }

    @Test("Translation-only renders the translation at full alpha and never applies original word indices")
    func translationOnly() {
        let rendered = LyricsTextStyling.attributedText(
            for: line,
            state: .active(spokenCharacters: 8),
            display: TranscriptDisplayPreferences(mode: .translation),
            traits: nil
        )
        #expect(rendered.string == "你好世界")
        #expect(font(at: 0, in: rendered)?.pointSize == 22)
        for index in 0..<rendered.length {
            #expect(alpha(foreground(at: index, in: rendered)) == 1,
                    "the whole translated line highlights; original word cut (8) must not split it")
        }
    }

    @Test("Every mode falls back to the original text when a line has no translation")
    func monoFallback() {
        let mono = LyricLine(
            startMilliseconds: 0,
            endMilliseconds: 3_000,
            text: "Hello world",
            translation: nil,
            words: [
                LyricWord(startMilliseconds: 0, endMilliseconds: 800, endCharacterCount: 5),
                LyricWord(startMilliseconds: 1_000, endMilliseconds: 2_000, endCharacterCount: 11),
            ]
        )
        let displays = [
            TranscriptDisplayPreferences(mode: .original),
            TranscriptDisplayPreferences(mode: .bilingual),
            TranscriptDisplayPreferences(mode: .bilingual, translationFirst: true),
            TranscriptDisplayPreferences(mode: .translation),
        ]
        for display in displays {
            let rendered = LyricsTextStyling.attributedText(
                for: mono, state: .active(spokenCharacters: 8), display: display, traits: nil
            )
            #expect(rendered.string == "Hello world", "\(display.mode) must never render a blank line")
            #expect(abs(alpha(foreground(at: 10, in: rendered)) - LyricsTextStyling.activeRestAlpha) < 0.01)
        }

        // A whitespace-only translation is treated as absent too.
        let blankTranslation = LyricLine(
            startMilliseconds: 0, text: "Text", translation: "   "
        )
        for display in displays {
            let rendered = LyricsTextStyling.attributedText(
                for: blankTranslation, state: .upcoming, display: display, traits: nil
            )
            #expect(rendered.string == "Text")
        }
    }

    private func styledUpcoming(
        _ line: LyricLine, _ mode: TranscriptDisplayMode
    ) -> NSAttributedString {
        LyricsTextStyling.attributedText(
            for: line, state: .upcoming,
            display: TranscriptDisplayPreferences(mode: mode), traits: nil
        )
    }

    @Test("Height measurement follows the display mode")
    func heightFollowsDisplay() {
        let width: CGFloat = 320
        func height(_ display: TranscriptDisplayPreferences) -> CGFloat {
            LyricsTextStyling.height(for: line, width: width, display: display, traits: nil)
        }
        let mono = height(TranscriptDisplayPreferences(mode: .original))
        let bilingual = height(TranscriptDisplayPreferences(mode: .bilingual))
        let translation = height(TranscriptDisplayPreferences(mode: .translation))
        #expect(mono > 0)
        #expect(bilingual > mono, "the second paragraph adds height")
        #expect(translation > 0)
        #expect(abs(height(TranscriptDisplayPreferences(mode: .bilingual, translationFirst: true)) - bilingual) < 1,
                "swapping the slots keeps the same two paragraphs")
    }

    // MARK: - Find: search scope, order and UTF-16 offsets

    @Test("Find scans only the visible mode's text and maps ranges to the rendered order")
    func findScopeAndOffsets() throws {
        let translation = "🎧 配方笔记"
        let lines = [
            LyricLine(
                startMilliseconds: 0,
                text: "Secret recipe notebook",
                translation: translation
            )
        ]

        // Original mode: translation-only matches are invisible.
        var find = TranscriptFindState()
        find.update(lines: lines, query: "配方", display: TranscriptDisplayPreferences(mode: .original))
        #expect(find.matches.isEmpty, "the original text has no match")

        // Translation mode: original-only matches are invisible.
        find.update(lines: lines, query: "recipe", display: TranscriptDisplayPreferences(mode: .translation))
        #expect(find.matches.isEmpty)
        find.update(lines: lines, query: "配方", display: TranscriptDisplayPreferences(mode: .translation))
        let translationHighlight = try #require(find.highlight(forLine: 0, line: lines[0]))
        #expect(translationHighlight.textRanges.isEmpty)
        #expect(translationHighlight.translationRanges == [NSRange(location: 3, length: 2)],
                "🎧 occupies two UTF-16 units, then a space")

        // Bilingual translation-first: both scopes searched, offsets swapped
        // when rendered.
        let display = TranscriptDisplayPreferences(mode: .bilingual, translationFirst: true)
        find.update(lines: lines, query: "recipe", display: display)
        let originalHighlight = try #require(find.highlight(forLine: 0, line: lines[0]))
        #expect(originalHighlight.textRanges == [NSRange(location: 7, length: 6)])
        #expect(originalHighlight.translationRanges.isEmpty)

        find.update(lines: lines, query: "配方", display: display)
        let bilingualHighlight = try #require(find.highlight(forLine: 0, line: lines[0]))
        let rendered = LyricsTextStyling.attributedText(
            for: lines[0], state: .upcoming, display: display, highlight: bilingualHighlight, traits: nil
        )
        let translationLength = (translation as NSString).length
        let local = try #require(bilingualHighlight.translationRanges.first)
        let expectedTranslation = NSRange(location: local.location, length: local.length)
        let expectedOriginalStart = translationLength + 1
        for offset in expectedTranslation.location..<NSMaxRange(expectedTranslation) {
            #expect(rendered.attribute(.backgroundColor, at: offset, effectiveRange: nil) != nil,
                    "translation range must land at offset 0 first (translation-first)")
        }
        #expect(rendered.attribute(.backgroundColor, at: expectedOriginalStart, effectiveRange: nil) == nil)

        // Original-first keeps the original at offset 0 and the translation
        // behind the separator.
        let originalFirst = TranscriptDisplayPreferences(mode: .bilingual)
        find.update(lines: lines, query: "配方", display: originalFirst)
        let highlight = try #require(find.highlight(forLine: 0, line: lines[0]))
        let renderedOriginalFirst = LyricsTextStyling.attributedText(
            for: lines[0], state: .upcoming, display: originalFirst, highlight: highlight, traits: nil
        )
        let originalLength = ("Secret recipe notebook" as NSString).length
        let translationLocal = try #require(highlight.translationRanges.first)
        let expected = originalLength + 1 + translationLocal.location
        for offset in expected..<(expected + translationLocal.length) {
            #expect(renderedOriginalFirst.attribute(.backgroundColor, at: offset, effectiveRange: nil) != nil)
        }
    }

    @Test("Changing the display re-evaluates the active find query immediately")
    func findReevaluatesOnDisplayChange() throws {
        guard let context = Self.makeDemoContext() else {
            print("App environment not ready; skipping display-mode page test")
            return
        }
        let suiteName = "transcript-display-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let store = TranscriptDisplayPreferencesStore(defaults: defaults)
        let page = SubtitlesPageViewController(context: context, displayStore: store)
        page.loadViewIfNeeded()
        page.activateDemoDocument()

        page.openFindBar(focus: false)
        let field = try #require(Self.findTextField(in: page.view))
        field.text = "演示"
        field.sendActions(for: .editingChanged)
        #expect(page.findState.matches.isEmpty == false, "the demo translation matches")

        // Switching to Original (no translation visible) clears the matches
        // without any new query event.
        page.setDisplayForTests(.init(mode: .original))
        #expect(page.findState.matches.isEmpty, "hidden translation text must not keep matching")
        #expect(page.demoCapsuleID == "find-empty")

        page.setDisplayForTests(.init(mode: .bilingual, translationFirst: true))
        #expect(page.findState.matches.isEmpty == false)
    }

    @Test("LyricsView re-measures on display change and keeps the active line on the anchor")
    func lyricsViewReanchorsOnDisplayChange() throws {
        let lyrics = LyricsView()
        let window = LyricsViewScrollTests.mount(lyrics, size: CGSize(width: 402, height: 420))
        defer { window.isHidden = true }

        let lines = (0..<12).map { index in
            LyricLine(
                startMilliseconds: index * 4_000,
                endMilliseconds: index * 4_000 + 3_500,
                text: "Original line \\(index) with enough words to wrap across a couple of rows.",
                translation: "第 \\(index) 行的译文同样足够长，用来验证切换显示模式后的高度重新测量。"
            )
        }
        lyrics.updateDocument(lines: lines, positionMilliseconds: lines[5].startMilliseconds)
        window.layoutIfNeeded()

        func activeHeight() throws -> CGFloat {
            try #require(
                lyrics.collectionView.layoutAttributesForItem(at: IndexPath(item: 5, section: 0))?.frame.height
            )
        }
        let bilingualHeight = try activeHeight()
        lyrics.setDisplay(TranscriptDisplayPreferences(mode: .original))
        window.layoutIfNeeded()
        let originalHeight = try activeHeight()
        #expect(originalHeight < bilingualHeight, "dropping the translation paragraph shrinks the cell")

        let cell = lyrics.collectionView.cellForItem(at: IndexPath(item: 5, section: 0))
        #expect(cell?.frame.intersects(lyrics.collectionView.bounds) == true,
                "the active line stays anchored after re-measure")
    }

    // MARK: - Copy / export

    @Test("plainText follows every display mode and falls back to the original")
    func plainTextModes() {
        let lines = [
            LyricLine(startMilliseconds: 0, text: "One", translation: "Un"),
            LyricLine(startMilliseconds: 1_000, text: "Two", translation: nil),
            LyricLine(startMilliseconds: 2_000, text: "", translation: nil),
        ]
        #expect(LyricDocument.plainText(lines: lines, display: .init(mode: .original)) == "One\nTwo")
        #expect(LyricDocument.plainText(lines: lines, display: .init(mode: .bilingual)) == "One\nUn\n\nTwo")
        #expect(
            LyricDocument.plainText(lines: lines, display: .init(mode: .bilingual, translationFirst: true))
                == "Un\nOne\n\nTwo"
        )
        #expect(LyricDocument.plainText(lines: lines, display: .init(mode: .translation)) == "Un\n\nTwo")

        let mono = [LyricLine(startMilliseconds: 0, text: "One", translation: nil)]
        #expect(LyricDocument.plainText(lines: mono, display: .init(mode: .translation)) == "One")
    }

    @Test("ExportText's display variant swaps the primary body and labels the secondary block")
    func exportOrdering() {
        let translationFirst = ExportText.build(
            title: "EP",
            channelTitle: "Show",
            primaryLyric: "[00:00.000]你好\n",
            secondaryLyric: "[00:00.000]Hello\n",
            secondaryLabel: "Original"
        )
        #expect(translationFirst.contains("[00:00.000]你好"))
        #expect(translationFirst.contains("--- Original ---"))
        #expect(translationFirst.range(of: "你好")!.lowerBound < translationFirst.range(of: "Hello")!.lowerBound)

        let originalOnly = ExportText.build(
            title: "EP",
            channelTitle: "Show",
            primaryLyric: "[00:00.000]Hello\n",
            secondaryLyric: nil,
            secondaryLabel: "Translation"
        )
        #expect(!originalOnly.contains("--- Translation ---"))
    }

    // MARK: - Helpers

    /// A UI context sufficient for mounting the page; only reachable in the
    /// hosted app process, so the test skips gracefully when unavailable.
    private static func makeDemoContext() -> UIContext? {
        (UIApplication.shared.delegate as? AppDelegate)?.environment.uiContext
    }

    private static func findTextField(in view: UIView) -> UITextField? {
        if let field = view as? UITextField { return field }
        for subview in view.subviews {
            if let found = findTextField(in: subview) { return found }
        }
        return nil
    }
}
