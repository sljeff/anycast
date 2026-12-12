import Foundation
import Testing
import AnycastKit
@testable import Anycast

/// LyricDocument: the flutter_lyric 3.0.2 LRC port (parse + active-line
/// binary search), pinned against the Dart grammar that
/// `SubtitleModel.toLrc()` / `TranslationModel.toLrc()` emit.
struct LyricDocumentTests {

    // MARK: - Parse (LrcParser port)

    @Test("toLrc-shaped documents keep the end-timestamp spacer lines")
    func parsesToLrcShape() {
        // What SubtitleModel.toLrc emits for one segment (01 §6.2).
        let main = "[00:00.000]line one\n[00:03.900]\n[00:04.000]line two\n[00:08.500]\n"
        let lines = LyricDocument.parse(mainLRC: main, translationLRC: nil)

        #expect(lines.count == 4)
        #expect(lines[0] == LyricLine(startMilliseconds: 0, text: "line one", translation: nil))
        #expect(lines[1] == LyricLine(startMilliseconds: 3_900, text: "", translation: nil))
        #expect(lines[2] == LyricLine(startMilliseconds: 4_000, text: "line two", translation: nil))
        #expect(lines[3] == LyricLine(startMilliseconds: 8_500, text: "", translation: nil))
    }

    @Test("Translation aligns by exact millisecond key (no tolerance)")
    func translationAlignment() {
        let main = "[00:00.000]hello\n[00:03.900]\n[00:04.000]world\n[00:08.500]\n"

        // Same stamps: every main line carries its translation; the empty
        // end-spacers in the translation LRC are skipped ('' filter), so
        // they never mask a real translation.
        let matching = "[00:00.000]你好\n[00:03.900]\n[00:04.000]世界\n[00:08.500]\n"
        let aligned = LyricDocument.parse(mainLRC: main, translationLRC: matching)
        #expect(aligned[0].translation == "你好")
        #expect(aligned[1].translation == nil)
        #expect(aligned[2].translation == "世界")

        // One millisecond off: NO alignment — the LRC parser has no
        // tolerance (that path exists only for QRC).
        let off = "[00:00.001]你好\n"
        let unaligned = LyricDocument.parse(mainLRC: main, translationLRC: off)
        #expect(unaligned[0].translation == nil)
    }

    @Test("'//' and empty translation texts are dropped, multiple stamps split")
    func translationFiltersAndMultiStamp() {
        let main = "[00:01.000][00:05.000]repeat\n"
        let translation = "[00:01.000]//\n[00:05.000]second\n"
        let lines = LyricDocument.parse(mainLRC: main, translationLRC: translation)

        #expect(lines.count == 2)
        #expect(lines[0] == LyricLine(startMilliseconds: 1_000, text: "repeat", translation: nil))
        #expect(lines[1] == LyricLine(startMilliseconds: 5_000, text: "repeat", translation: "second"))
    }

    @Test("Fraction padding/truncation and minute overflow")
    func stampPrecision() {
        // .5 → 500 ms (padRight), .1234 → 123 ms (truncate), minutes 62.
        let main = "[00:00.5]a\n[00:01.1234]b\n[01:02.000]c\n[62:00.000]d\n"
        let lines = LyricDocument.parse(mainLRC: main, translationLRC: nil)
        let stamps = lines.map(\.startMilliseconds)
        #expect(stamps == [500, 1_123, 62_000, 3_720_000])
    }

    @Test("ID tag lines are skipped; unsorted lines are sorted by start")
    func tagsAndSorting() {
        let main = "[ti:ignored]\n[00:10.000]later\n[00:02.000]earlier\n[ar:also ignored]\n"
        let lines = LyricDocument.parse(mainLRC: main, translationLRC: nil)
        #expect(lines.map(\.text) == ["earlier", "later"])
        #expect(lines.map(\.startMilliseconds) == [2_000, 10_000])
    }

    @Test("Full Dart pipeline: segments → toLrc → loadLyric alignment")
    func segmentsThroughRenderAndParse() {
        // Mirrors the Dart chain: SubtitleModel.toLrc() +
        // TranslationModel.toLrc() → loadLyric(main, translationLyric:).
        let segments = [
            SubtitleSegment(start: 0.0, end: 2.5, text: "first"),
            SubtitleSegment(start: 2.5, end: 6.75, text: "second"),
        ]
        let translationSegments = [
            SubtitleSegment(start: 0.0, end: 2.5, text: "第一"),
            SubtitleSegment(start: 2.5, end: 6.75, text: "第二"),
        ]
        let main = LRC.render(segments: segments)
        let translation = LRC.render(segments: translationSegments)
        let lines = LyricDocument.parse(mainLRC: main, translationLRC: translation)

        #expect(lines.count == 4)
        #expect(lines[0].text == "first")
        #expect(lines[0].translation == "第一")
        // End spacer of segment 1 sits between the two content lines.
        #expect(lines[1].text == "")
        #expect(lines[1].startMilliseconds == 2_500)
        // It shares segment 2's stamp but must not repeat its translation.
        #expect(lines[1].translation == nil)
        #expect(lines[2].text == "second")
        #expect(lines[2].translation == "第二")
    }

    // MARK: - Active line lookup (getIndexByProgress port)

    @Test("Position → active line across gaps, exacts and the last line")
    func activeLineLookup() {
        let lines = LyricDocument.parse(
            mainLRC: "[00:00.000]a\n[00:10.000]b\n[00:20.000]c\n",
            translationLRC: nil
        )
        // stamps: 0, 10_000, 20_000
        #expect(LyricDocument.activeLineIndex(lines: lines, positionMilliseconds: -100) == 0)
        #expect(LyricDocument.activeLineIndex(lines: lines, positionMilliseconds: 0) == 0)
        #expect(LyricDocument.activeLineIndex(lines: lines, positionMilliseconds: 5_000) == 0)
        #expect(LyricDocument.activeLineIndex(lines: lines, positionMilliseconds: 10_000) == 1)
        #expect(LyricDocument.activeLineIndex(lines: lines, positionMilliseconds: 19_999) == 1)
        // After the last stamp the last line stays active.
        #expect(LyricDocument.activeLineIndex(lines: lines, positionMilliseconds: 120_000) == 2)
        // Empty document is index 0, never a crash.
        #expect(LyricDocument.activeLineIndex(lines: [], positionMilliseconds: 1_000) == 0)
    }

    @Test("Lookup with toLrc spacers: the blank end-line becomes active in gaps")
    func activeLineWithSpacers() {
        // toLrc of one 0–3.9 s segment: [0]text, [3.9]"".
        let lines = LyricDocument.parse(
            mainLRC: "[00:00.000]text\n[00:03.900]\n",
            translationLRC: nil
        )
        #expect(LyricDocument.activeLineIndex(lines: lines, positionMilliseconds: 1_000) == 0)
        // Past the end stamp the blank spacer is the active line (Dart
        // behavior: the model contains it).
        #expect(LyricDocument.activeLineIndex(lines: lines, positionMilliseconds: 4_000) == 1)
    }

    @Test("Duplicate stamps resolve to a valid index")
    func duplicateStamps() {
        let lines = LyricDocument.parse(
            mainLRC: "[00:01.000][00:01.000]twin\n[00:02.000]next\n",
            translationLRC: nil
        )
        let index = LyricDocument.activeLineIndex(lines: lines, positionMilliseconds: 1_000)
        #expect(lines.indices.contains(index))
        #expect(lines[index].startMilliseconds == 1_000)
    }

    // MARK: - V2 Modal word-level rendering & fallback

    @Test("V2 word-level payload maps English and CJK words onto character spans and aligns translations")
    func v2WordLevelMappingAndProgress() {
        let payload = V2TranscriptPayload(
            engine: "cohere-transcribe-2.0",
            granularity: .word,
            detectedLanguage: "zh",
            duration: 6.0,
            segments: [
                V2TranscriptSegment(
                    id: 0,
                    start: 0.0,
                    end: 2.0,
                    text: "Hello, world!",
                    words: [
                        V2TranscriptWord(w: "Hello", s: 0.2, e: 0.8, p: ","),
                        V2TranscriptWord(w: "world", s: 1.0, e: 1.9, p: "!"),
                    ]
                ),
                V2TranscriptSegment(
                    id: 1,
                    start: 2.1,
                    end: 4.5,
                    text: "今天聊播客。",
                    words: [
                        V2TranscriptWord(w: "今天", s: 2.1, e: 2.6),
                        V2TranscriptWord(w: "聊", s: 2.7, e: 3.1),
                        V2TranscriptWord(w: "播客", s: 3.2, e: 4.4, p: "。"),
                    ]
                ),
            ]
        )
        let translation = "[00:00.000]你好，世界！\n[00:02.100]Talking podcasts today.\n"
        let lines = LyricDocument.build(from: payload, translationLRC: translation)

        let english = lines[0]
        #expect(english.text == "Hello, world!")
        #expect(english.translation == "你好，世界！")
        #expect(english.words?.count == 2)
        #expect(LyricDocument.spokenCharacterCount(for: english, positionMilliseconds: 100, nextLineStartMilliseconds: 2_100) == 0)
        #expect(LyricDocument.spokenCharacterCount(for: english, positionMilliseconds: 500, nextLineStartMilliseconds: 2_100) == 6) // "Hello,"
        #expect(LyricDocument.spokenCharacterCount(for: english, positionMilliseconds: 1_100, nextLineStartMilliseconds: 2_100) == 13) // "Hello, world!"

        let cjk = lines[1]
        #expect(cjk.text == "今天聊播客。")
        #expect(cjk.translation == "Talking podcasts today.")
        #expect(LyricDocument.spokenCharacterCount(for: cjk, positionMilliseconds: 2_200, nextLineStartMilliseconds: 4_500) == 2) // "今天"
        #expect(LyricDocument.spokenCharacterCount(for: cjk, positionMilliseconds: 2_800, nextLineStartMilliseconds: 4_500) == 3) // "今天聊"
        #expect(LyricDocument.spokenCharacterCount(for: cjk, positionMilliseconds: 3_500, nextLineStartMilliseconds: 4_500) == 6) // "今天聊播客。"
    }

    @Test("V2 line-granularity payload degrades smoothly to line-duration estimation")
    func v2LineGranularityFallback() {
        let payload = V2TranscriptPayload(
            engine: "replicate-whisperx",
            granularity: .line,
            detectedLanguage: "en",
            duration: 4.0,
            segments: [
                V2TranscriptSegment(id: 0, start: 0.0, end: 4.0, text: "First second third"),
            ]
        )
        let lines = LyricDocument.build(from: payload, translationLRC: nil)
        #expect(lines[0].words == nil)
        let mid = LyricDocument.spokenCharacterCount(
            for: lines[0], positionMilliseconds: 2_000, nextLineStartMilliseconds: 4_000
        )
        #expect(mid > 0 && mid <= lines[0].text.count)
    }

    @Test("V2 build keeps each segment ahead of its equal-timestamp end spacer")
    func v2BuildPreservesSegmentBeforeEqualTimestampSpacer() {
        let payload = V2TranscriptPayload(
            engine: "cohere-transcribe-2.0",
            granularity: .line,
            detectedLanguage: "en",
            duration: 5.0,
            segments: [
                V2TranscriptSegment(id: 0, start: 1.0, end: 1.0, text: "Instant"),
                V2TranscriptSegment(id: 1, start: 3.0, end: 3.0, text: "Later"),
            ]
        )
        let lines = LyricDocument.build(from: payload, translationLRC: nil)
        #expect(lines.count == 4)
        #expect(lines[0].startMilliseconds == 1_000 && lines[0].text == "Instant")
        #expect(lines[1].startMilliseconds == 1_000 && lines[1].text == "")
        #expect(lines[2].startMilliseconds == 3_000 && lines[2].text == "Later")
        #expect(lines[3].startMilliseconds == 3_000 && lines[3].text == "")
    }

    // MARK: - V2 translation segment_id alignment

    @Test("V2 translations align by segment_id even when timestamps drift")
    func v2TranslationAlignsByID() {
        let payload = V2TranscriptPayload(
            engine: "cohere-transcribe-2.0",
            granularity: .word,
            detectedLanguage: "en",
            duration: 8.0,
            segments: [
                V2TranscriptSegment(
                    id: 10, start: 0.0, end: 2.0, text: "Hello world",
                    words: [
                        V2TranscriptWord(w: "Hello", s: 0.2, e: 0.8),
                        V2TranscriptWord(w: "world", s: 1.0, e: 1.8),
                    ]
                ),
                V2TranscriptSegment(id: 11, start: 4.0, end: 6.5, text: "Second line"),
            ]
        )
        // Deliberately drifting timestamps (no exact-ms match for line 2) and
        // reverse order: only the ids are authoritative.
        let translations = [
            V2TranslationSegment(id: 11, start: 4.250, end: 6.500, text: "第二行"),
            V2TranslationSegment(id: 10, start: 0.125, end: 2.000, text: "你好世界"),
        ]
        let lines = LyricDocument.build(from: payload, translationSegments: translations)

        #expect(lines[0].text == "Hello world")
        #expect(lines[0].translation == "你好世界")
        #expect(lines[0].endMilliseconds == 2_000, "segment end is never replaced by translation data")
        #expect(lines[0].words?.count == 2, "word timings survive translation alignment")

        let second = lines.first { $0.text == "Second line" }
        #expect(second?.translation == "第二行")
        #expect(second?.endMilliseconds == 6_500)
    }

    @Test("An unmatched id or a legacy row falls back to exact-ms translation alignment")
    func v2TranslationTimestampFallback() {
        let payload = V2TranscriptPayload(
            engine: "cohere-transcribe-2.0",
            granularity: .line,
            detectedLanguage: "en",
            duration: 4.0,
            segments: [
                V2TranscriptSegment(id: 7, start: 0.0, end: 4.0, text: "Line A"),
                V2TranscriptSegment(id: nil, start: 4.0, end: 8.0, text: "Line B"),
            ]
        )

        // id 7 has no matching translation → fall back to its timestamp; the
        // id-less segment always uses the timestamp.
        let translations = [
            V2TranslationSegment(id: 99, start: 0.0, end: 4.0, text: "甲"),
            V2TranslationSegment(id: nil, start: 4.0, end: 8.0, text: "乙"),
        ]
        let lines = LyricDocument.build(from: payload, translationSegments: translations)
        #expect(lines.first { $0.text == "Line A" }?.translation == "甲")
        #expect(lines.first { $0.text == "Line B" }?.translation == "乙")

        // Legacy LRC only — the old exact-ms behavior is unchanged.
        let legacy = LyricDocument.build(
            from: payload,
            translationLRC: "[00:00.000]甲\n[00:04.000]乙\n"
        )
        #expect(legacy.first { $0.text == "Line A" }?.translation == "甲")
        #expect(legacy.first { $0.text == "Line B" }?.translation == "乙")

        // "//" and blank translations are treated as absent.
        let filtered = LyricDocument.build(
            from: payload,
            translationSegments: [
                V2TranslationSegment(id: 7, start: 0.0, end: 4.0, text: "//"),
                V2TranslationSegment(id: nil, start: 4.0, end: 8.0, text: "   "),
            ]
        )
        #expect(filtered.allSatisfy { $0.translation == nil })
    }
}
