import AnycastKit
import Foundation

/// Word-level timing span aligned to a character prefix of `LyricLine.text`.
struct LyricWord: Equatable, Sendable {
    let startMilliseconds: Int
    let endMilliseconds: Int
    /// Number of `Character`s from the start of `LyricLine.text` covered once
    /// this word (and its attached punctuation) has been spoken.
    let endCharacterCount: Int
}

/// One rendered lyric line: a start timestamp, the main text, the
/// translation aligned by exact millisecond (flutter_lyric `LyricLine`), and
/// optional Modal word-level timings when `granularity == "word"`.
struct LyricLine: Equatable {
    let startMilliseconds: Int
    let endMilliseconds: Int?
    let text: String
    let translation: String?
    let isUntranscribedGap: Bool
    let gapIndex: Int?
    let words: [LyricWord]?

    init(
        startMilliseconds: Int,
        endMilliseconds: Int? = nil,
        text: String,
        translation: String?,
        words: [LyricWord]? = nil,
        isUntranscribedGap: Bool = false,
        gapIndex: Int? = nil
    ) {
        self.startMilliseconds = startMilliseconds
        self.endMilliseconds = endMilliseconds
        self.text = text
        self.translation = translation
        self.words = words
        self.isUntranscribedGap = isUntranscribedGap
        self.gapIndex = gapIndex
    }
}

/// Port of the flutter_lyric 3.0.2 LRC path used by the player
/// (core/lyric_parse.dart `LrcParser` + core/lyric_controller.dart
/// `getIndexByProgress`). The Dart app feeds `SubtitleModel.toLrc()` /
/// `TranslationModel.toLrc()` strings in, so this parser is pinned to that
/// grammar:
/// - a line may carry one or more `[mm:ss(.fff)?]` stamps; the stamps are
///   stripped and the remainder is the text;
/// - a leading `[tag:value]` (non-digit tag) is an ID tag, not a line;
/// - translation lines are collected into a ms → text map first, skipping
///   empty and `//` texts; a main line's translation is the EXACT-ms map
///   lookup (no tolerance — the QRC tolerance path never runs for LRC);
/// - lines are sorted by start ascending;
/// - the main LRC's bare `[end]` spacer lines stay in the model as
///   empty-text lines (the Dart render keeps them as blank rows).
enum LyricDocument {

    static func insertingUntranscribedGaps(into lines: [LyricLine], timeMap: AudioTimeMap) -> [LyricLine] {
        guard !lines.isEmpty, !timeMap.isIdentity else { return lines }
        let transcriptEndMs = lines.reduce(0) { max($0, max($1.startMilliseconds, $1.endMilliseconds ?? $1.startMilliseconds)) }
        let excluded = timeMap.transcriptOnlyRanges(transcriptEndMs: transcriptEndMs)
        let visible: [LyricLine]
        if excluded.isEmpty {
            visible = lines
        } else {
            var filtered: [LyricLine] = []
            var pendingSpacer: LyricLine?
            for line in lines {
                if line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if !filtered.isEmpty,
                       timeMap.includesTranscriptLine(startMs: line.startMilliseconds, endMs: line.endMilliseconds, excluding: excluded) {
                        pendingSpacer = line
                    }
                    continue
                }
                guard timeMap.includesTranscriptLine(startMs: line.startMilliseconds, endMs: line.endMilliseconds, excluding: excluded) else {
                    pendingSpacer = nil
                    continue
                }
                if let spacer = pendingSpacer {
                    filtered.append(spacer)
                    pendingSpacer = nil
                }
                filtered.append(line)
            }
            visible = filtered.isEmpty ? lines : filtered
        }
        guard !timeMap.gaps.isEmpty else { return visible }
        var rendered: [LyricLine] = []
        var cursor = 0
        for gap in timeMap.gaps {
            while cursor < visible.count, gap.placement != .leading {
                let line = visible[cursor]
                if gap.placement == .between, !line.text.isEmpty, line.startMilliseconds >= gap.transcriptAnchorMs { break }
                rendered.append(line)
                cursor += 1
            }
            rendered.append(LyricLine(startMilliseconds: gap.transcriptAnchorMs, text: "···", translation: nil,
                                      isUntranscribedGap: true, gapIndex: gap.id))
        }
        rendered.append(contentsOf: visible[cursor...])
        return rendered
    }

    static func parse(mainLRC: String, translationLRC: String?) -> [LyricLine] {
        let translationMap = extractTranslationMap(translationLRC)

        var lines: [LyricLine] = []
        for rawLine in mainLRC.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            if Self.isIDTagLine(rawLine) { continue }
            guard let extracted = extractStamps(rawLine) else { continue }
            for milliseconds in extracted.stamps {
                lines.append(LyricLine(
                    startMilliseconds: milliseconds,
                    text: extracted.text,
                    // A blank `[end]` spacer shares its stamp with the next
                    // line's start; it must not pick up that line's translation.
                    translation: extracted.text.isEmpty ? nil : translationMap[milliseconds]
                ))
            }
        }
        return lines.sorted { $0.startMilliseconds < $1.startMilliseconds }
    }

    /// Builds lyric lines directly from a V2 transcript payload, preserving
    /// Modal word-level timing spans when `payload.granularity == .word` and
    /// aligning translations by the same exact-ms LRC floor key.
    static func build(from payload: V2TranscriptPayload, translationLRC: String?) -> [LyricLine] {
        build(from: payload, translationSegments: nil, fallbackTranslationLRC: translationLRC)
    }

    /// Builds lyric lines from a V2 transcript with exact `segment_id`
    /// alignment: a translation line is matched to its transcript segment by
    /// id first, so drifting timestamps between the two payloads cannot
    /// misalign a bilingual pair. Timestamp matching (V2 translation segments
    /// or a legacy LRC string) is the fallback for legacy rows without ids.
    /// Word timings and segment ends are always taken from the transcript
    /// payload and never replaced by translation data.
    static func build(
        from payload: V2TranscriptPayload,
        translationSegments: [V2TranslationSegment]?,
        fallbackTranslationLRC: String? = nil
    ) -> [LyricLine] {
        var translationById: [Int: String] = [:]
        var translationByTimestamp: [Int: String] = extractTranslationMap(fallbackTranslationLRC)
        if let translationSegments {
            for segment in translationSegments {
                guard let text = Self.translationText(segment.text) else { continue }
                if let id = segment.id {
                    translationById[id] = text
                }
                // V2 segments win over a legacy LRC fallback at the same stamp.
                translationByTimestamp[floorMilliseconds(segment.start)] = text
            }
        }

        // Sort segments stably by start time upfront so each content line stays
        // ahead of its end spacer even when timestamps tie.
        let orderedSegments = payload.segments.enumerated().sorted { lhs, rhs in
            let lStart = floorMilliseconds(lhs.element.start)
            let rStart = floorMilliseconds(rhs.element.start)
            if lStart != rStart { return lStart < rStart }
            return lhs.offset < rhs.offset
        }.map(\.element)

        var lines: [LyricLine] = []
        lines.reserveCapacity(orderedSegments.count * 2)

        for (idx, segment) in orderedSegments.enumerated() {
            let startMs = floorMilliseconds(segment.start)
            let endMs = floorMilliseconds(segment.end)
            let text = segment.text
            let mappedWords: [LyricWord]?
            if payload.granularity == .word, let rawWords = segment.words, !rawWords.isEmpty {
                mappedWords = mapWords(rawWords, onto: text)
            } else {
                mappedWords = nil
            }
            let alignedTranslation: String?
            if text.isEmpty {
                alignedTranslation = nil
            } else if let id = segment.id, let byId = translationById[id] {
                alignedTranslation = byId
            } else {
                alignedTranslation = translationByTimestamp[startMs]
            }
            lines.append(LyricLine(
                startMilliseconds: startMs,
                endMilliseconds: endMs,
                text: text,
                translation: alignedTranslation,
                words: mappedWords
            ))
            // Keep a blank spacer after the segment only when there is a real
            // pause before the next segment (or after the final segment), so
            // long silences don't leave the previous line stuck highlighted.
            let nextStartMs = idx + 1 < orderedSegments.count
                ? floorMilliseconds(orderedSegments[idx + 1].start)
                : nil
            if nextStartMs == nil || (nextStartMs! - endMs) > 500 {
                lines.append(LyricLine(
                    startMilliseconds: endMs,
                    text: "",
                    translation: nil
                ))
            }
        }
        return lines
    }

    /// `""` and `"//"` translations are treated as absent (`//` marks a
    /// deliberately skipped line in the LRC contract).
    private static func translationText(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "//" else { return nil }
        return raw
    }

    /// Computes how many `Character`s of `line.text` have been spoken at
    /// `positionMilliseconds`. Uses real word timestamps when present
    /// (`granularity == "word"`) and degrades to linear line-duration
    /// estimation when `line.words` is nil (`granularity == "line"`).
    static func spokenCharacterCount(
        for line: LyricLine,
        positionMilliseconds: Int,
        nextLineStartMilliseconds: Int?
    ) -> Int {
        if let words = line.words, !words.isEmpty {
            if positionMilliseconds < words[0].startMilliseconds {
                return 0
            }
            var low = 0
            var high = words.count - 1
            var matched = 0
            while low <= high {
                let mid = low + ((high - low) >> 1)
                if words[mid].startMilliseconds <= positionMilliseconds {
                    matched = mid
                    low = mid + 1
                } else {
                    high = mid - 1
                }
            }
            return min(words[matched].endCharacterCount, line.text.count)
        }

        let fallbackEnd = line.endMilliseconds
            ?? nextLineStartMilliseconds
            ?? (line.startMilliseconds + 4_000)
        let span = Double(max(300, fallbackEnd - line.startMilliseconds))
        let progress = min(1, max(0, Double(positionMilliseconds - line.startMilliseconds) / span))
        let characters = Array(line.text)
        var count = min(characters.count, Int(Double(characters.count) * progress) + 1)
        while count < characters.count, characters[count] != " " { count += 1 }
        return count
    }

    /// Matches `LRC.formatTime`'s floored millisecond stamp so exact-ms
    /// translation lookups stay aligned between V1 LRC and V2 JSON payloads.
    private static func floorMilliseconds(_ seconds: Double) -> Int {
        guard seconds.isFinite, seconds > 0 else { return 0 }
        let minutes = Int((seconds / 60).rounded(.down))
        let wholeSeconds = Int(seconds.truncatingRemainder(dividingBy: 60).rounded(.down))
        let millis = Int((seconds * 1000).truncatingRemainder(dividingBy: 1000).rounded(.down))
        return minutes * 60_000 + wholeSeconds * 1_000 + millis
    }

    /// Aligns Modal's compact word tokens (`{w, s, e, p?, lp?}`) sequentially
    /// onto `segment.text` character offsets. Works for both spaced scripts
    /// (English, etc.) and unspaced CJK text; returns nil if alignment fails.
    static func mapWords(_ rawWords: [V2TranscriptWord], onto text: String) -> [LyricWord]? {
        guard !rawWords.isEmpty, !text.isEmpty else { return nil }
        var cursor = text.startIndex
        var mapped: [LyricWord] = []
        mapped.reserveCapacity(rawWords.count)

        for word in rawWords {
            let core = word.w
            guard !core.isEmpty else { continue }
            if let range = text.range(of: core, range: cursor..<text.endIndex) {
                var endIndex = range.upperBound
                if let trailingPunct = word.p, !trailingPunct.isEmpty,
                   text[endIndex...].hasPrefix(trailingPunct) {
                    endIndex = text.index(endIndex, offsetBy: trailingPunct.count)
                }
                cursor = endIndex
                let charCount = text.distance(from: text.startIndex, to: cursor)
                mapped.append(LyricWord(
                    startMilliseconds: floorMilliseconds(word.s),
                    endMilliseconds: floorMilliseconds(word.e),
                    endCharacterCount: charCount
                ))
            } else {
                // Defensive fallback: if the word list diverges from segment
                // text, degrade cleanly to line-level estimation.
                return nil
            }
        }
        guard !mapped.isEmpty else { return nil }
        if mapped[mapped.count - 1].endCharacterCount < text.count {
            let last = mapped[mapped.count - 1]
            mapped[mapped.count - 1] = LyricWord(
                startMilliseconds: last.startMilliseconds,
                endMilliseconds: last.endMilliseconds,
                endCharacterCount: text.count
            )
        }
        return mapped
    }

    /// `getIndexByProgress`: binary search for the last line whose start is
    /// <= position; before the first line (or empty model) the answer is 0.
    static func activeLineIndex(lines: [LyricLine], positionMilliseconds: Int) -> Int {
        guard !lines.isEmpty else { return 0 }
        var left = 0
        var right = lines.count - 1
        var result = -1
        while left <= right {
            let mid = left + ((right - left) >> 1)
            let start = lines[mid].startMilliseconds
            if positionMilliseconds == start {
                return mid
            } else if positionMilliseconds < start {
                right = mid - 1
            } else {
                result = mid
                left = mid + 1
            }
        }
        return result < 0 ? 0 : result
    }

    /// Resolves a target timestamp (ms) to the spoken (non-blank) line index
    /// to anchor on load. Blank `[end]` spacer rows are ignored even when they
    /// share a timestamp with the following spoken line.
    static func targetLineIndex(lines: [LyricLine], targetMilliseconds: Int) -> Int? {
        var firstSpoken: Int?
        var lastAtOrBefore: Int?
        for (index, line) in lines.enumerated() {
            guard !line.isUntranscribedGap, !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }
            if firstSpoken == nil {
                firstSpoken = index
            }
            if line.startMilliseconds == targetMilliseconds {
                return index
            }
            if line.startMilliseconds <= targetMilliseconds {
                lastAtOrBefore = index
            }
        }
        return lastAtOrBefore ?? firstSpoken
    }

    /// Plain text of the transcript for "Copy transcript": blank spacer
    /// lines dropped, and each line rendered in the active display mode.
    /// Missing translations always fall back to the original text, so a mono
    /// transcript or translation only on a subset of lines never produces a
    /// blank row.
    static func plainText(
        lines: [LyricLine],
        display: TranscriptDisplayPreferences = TranscriptDisplayPreferences()
    ) -> String {
        let rendered = lines.compactMap { line -> String? in
            guard !line.isUntranscribedGap else { return nil }
            let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if text.isEmpty { return nil }
            guard line.hasTranslationText, let translation = line.translation else {
                return text
            }
            switch display.mode {
            case .original:
                return text
            case .translation:
                return translation
            case .bilingual:
                return display.translationFirst ? "\(translation)\n\(text)" : "\(text)\n\(translation)"
            }
        }
        let hasTranslation = display.mode != .original
            && lines.contains { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.hasTranslationText }
        return rendered.joined(separator: hasTranslation ? "\n\n" : "\n")
    }

    // MARK: - Parsing internals (Dart LrcParser)

    /// `^\[(\D*?):(.*?)\]` — a leading tag whose name holds no digits.
    private static func isIDTagLine(_ line: String) -> Bool {
        guard let tagExpression else { return false }
        return tagExpression.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil
    }

    /// `\[(\d{1,}):(\d{2})(?:\.(\d{1,}))?\]` — all stamps of one line.
    private static func extractStamps(_ line: String) -> (stamps: [Int], text: String)? {
        guard let regularExpression else { return nil }
        let nsLine = line as NSString
        let matches = regularExpression.matches(in: line, range: NSRange(location: 0, length: nsLine.length))
        guard !matches.isEmpty else { return nil }

        var stamps: [Int] = []
        var removedRanges: [NSRange] = []
        for match in matches {
            // Dart int.parse: minutes may exceed 59 (Duration overflows);
            // garbage would throw there and crash — here it drops the stamp.
            guard let minutes = Int(nsLine.substring(with: match.range(at: 1))),
                  let seconds = Int(nsLine.substring(with: match.range(at: 2)))
            else { continue }
            var fraction = match.range(at: 3).location == NSNotFound
                ? "0"
                : nsLine.substring(with: match.range(at: 3))
            if fraction.count > 3 { fraction = String(fraction.prefix(3)) }
            while fraction.count < 3 { fraction += "0" }
            let milliseconds = Int(fraction) ?? 0
            stamps.append(minutes * 60_000 + seconds * 1_000 + milliseconds)
            removedRanges.append(match.range)
        }
        guard !stamps.isEmpty else { return nil }

        var text = line
        // Dart removes each matched token via replaceAll — same set of
        // ranges, applied from the back to keep indices stable.
        for range in removedRanges.sorted(by: { $0.location > $1.location }) {
            if let swiftRange = Range(range, in: text) {
                text.removeSubrange(swiftRange)
            }
        }
        return (stamps, text)
    }

    /// `extractTranslationMap`: ms → text, skipping `""` and `"//"`.
    private static func extractTranslationMap(_ lrc: String?) -> [Int: String] {
        guard let lrc else { return [:] }
        var map: [Int: String] = [:]
        for rawLine in lrc.split(separator: "\n", omittingEmptySubsequences: false).map(String.init) {
            guard let extracted = extractStamps(rawLine) else { continue }
            guard !["", "//"].contains(extracted.text) else { continue }
            for stamp in extracted.stamps {
                map[stamp] = extracted.text
            }
        }
        return map
    }

    private static let tagExpression = try? NSRegularExpression(
        pattern: #"^\[(\D*?):(.*?)\]"#
    )

    private static let regularExpression = try? NSRegularExpression(
        pattern: #"\[(\d{1,}):(\d{2})(?:\.(\d{1,}))?\]"#
    )
}
