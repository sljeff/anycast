import Foundation

/// Single-line windowed excerpt around the first search match, ready for a
/// locked-height episode meta row.
nonisolated struct SearchSnippet: Equatable, Sendable {
    /// Windowed single-line text, prefixed with `"…"` when earlier context
    /// was trimmed.
    let text: String
    /// True when characters before the window were trimmed (`text` starts with `"…"`).
    let hasLeadingEllipsis: Bool
    /// Range of the first matched query inside `text`.
    let matchRange: Range<String.Index>
    /// Every range of the query inside `text`.
    let highlightRanges: [Range<String.Index>]
}

/// Shared local search matching and snippet windowing for transcript in-page
/// find and episode/show search rows.
///
/// Matching is a case-, diacritic- and width-insensitive substring search in
/// the current locale (`localizedStandardRange` does not fold fullwidth
/// forms), with no edit-distance fuzziness.
nonisolated enum TextSearch {

    private static let matchOptions: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]

    /// Minimum character thresholds for word/description scanning:
    /// CJK ≥ 1 character, Latin / other scripts ≥ 2 characters.
    static let cjkMinimumLength = 1
    static let latinMinimumLength = 2

    /// Pre-context targets before the matched word in one-line meta snippets.
    static let latinPreContextRange = 16...20
    static let cjkPreContextRange = 6...8

    /// Leading ellipsis prepended when pre-context is truncated.
    static let ellipsis = "…"

    private static let leadingPunctuation: Set<Character> = [
        "，", "。", "、", "；", "：", "！", "？", "）", "》", "”", "’", "】", "」", "』",
        ",", ".", ";", ":", "!", "?", ")", "]"
    ]

    // MARK: - Threshold & script detection

    /// Trims outer whitespace/newlines.
    static func normalizedQuery(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True when `query` (after trimming) meets the word-search threshold:
    /// ≥ 1 character if it contains any CJK character, ≥ 2 characters otherwise.
    static func meetsThreshold(_ query: String) -> Bool {
        let trimmed = normalizedQuery(query)
        guard !trimmed.isEmpty else { return false }
        if containsCJK(trimmed) {
            return trimmed.count >= cjkMinimumLength
        }
        return trimmed.count >= latinMinimumLength
    }

    /// True when `text` contains any Chinese, Japanese Kana, or Korean Hangul scalar.
    static func containsCJK(_ text: some StringProtocol) -> Bool {
        text.unicodeScalars.contains(where: isCJKScalar)
    }

    static func isCJKScalar(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x1100...0x11FF,   // Hangul Jamo
             0x2E80...0x2FDF,   // CJK Radicals / Kangxi
             0x3040...0x30FF,   // Hiragana & Katakana
             0x3100...0x312F,   // Bopomofo
             0x3130...0x318F,   // Hangul Compatibility Jamo
             0x31F0...0x31FF,   // Katakana Phonetic Extensions
             0x3400...0x4DBF,   // CJK Unified Ideographs Extension A
             0x4E00...0x9FFF,   // CJK Unified Ideographs
             0xAC00...0xD7AF,   // Hangul Syllables
             0xF900...0xFAFF,   // CJK Compatibility Ideographs
             0xFF66...0xFF9F,   // Halfwidth Katakana
             0x20000...0x2EBEF, // CJK Unified Ideographs Extensions B–I
             0x2F800...0x2FA1F, // CJK Compatibility Ideographs Supplement
             0x30000...0x323AF: // CJK Unified Ideographs Extensions G–H
            return true
        default:
            return false
        }
    }

    // MARK: - Matching

    /// True when `text` contains `query` under the shared match options.
    static func contains(_ query: String, in text: String) -> Bool {
        firstRange(of: query, in: text) != nil
    }

    /// First grapheme-aligned range of `query` in `text`, or `nil` when empty or unmatched.
    static func firstRange(of query: String, in text: String) -> Range<String.Index>? {
        let needle = normalizedQuery(query)
        guard !needle.isEmpty, !text.isEmpty else { return nil }
        guard let raw = text.range(of: needle, options: matchOptions, locale: .current), !raw.isEmpty else {
            return nil
        }
        return text.rangeOfComposedCharacterSequences(for: raw)
    }

    /// All non-overlapping, grapheme-aligned ranges of `query` in `text`.
    static func allRanges(of query: String, in text: String) -> [Range<String.Index>] {
        let needle = normalizedQuery(query)
        guard !needle.isEmpty, !text.isEmpty else { return [] }
        var ranges: [Range<String.Index>] = []
        var searchStart = text.startIndex
        while searchStart < text.endIndex {
            guard let raw = text.range(of: needle, options: matchOptions, range: searchStart..<text.endIndex, locale: .current) else {
                break
            }
            if raw.isEmpty {
                guard raw.upperBound < text.endIndex else { break }
                searchStart = text.index(after: raw.upperBound)
                continue
            }
            let aligned = text.rangeOfComposedCharacterSequences(for: raw)
            ranges.append(aligned)
            if aligned.upperBound > searchStart {
                searchStart = aligned.upperBound
            } else {
                guard searchStart < text.endIndex else { break }
                searchStart = text.index(after: searchStart)
            }
        }
        return ranges
    }

    /// All non-overlapping, grapheme-aligned UTF-16 `NSRange`s of `query` in `text`.
    static func allNSRanges(of query: String, in text: String) -> [NSRange] {
        allRanges(of: query, in: text).compactMap { range in
            let nsRange = NSRange(range, in: text)
            return nsRange.location != NSNotFound && nsRange.length > 0 ? nsRange : nil
        }
    }

    // MARK: - One-line snippet windowing

    /// Builds a single-line snippet around the first occurrence of `query` in `rawText`:
    /// - Collapses internal newlines/whitespace runs to single spaces;
    /// - Expands the matched range to the whole enclosing word so the matched
    ///   word is never cut;
    /// - Keeps 16–20 characters of Latin pre-context snapped to a word boundary,
    ///   or 6–8 characters of CJK pre-context;
    /// - Prepends `"…"` whenever earlier characters were trimmed.
    static func snippet(for query: String, in rawText: String) -> SearchSnippet? {
        let needle = normalizedQuery(query)
        guard !needle.isEmpty else { return nil }
        let text = rawText.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard let hitRange = firstRange(of: needle, in: text) else { return nil }

        let wordStart = enclosingWordRange(for: hitRange, in: text).lowerBound
        let preSampleStart = text.index(
            wordStart, offsetBy: -latinPreContextRange.lowerBound, limitedBy: text.startIndex
        ) ?? text.startIndex
        let preContextSample = text[preSampleStart..<wordStart]
        let usesCJKWindow = containsCJK(preContextSample)
            || (preContextSample.isEmpty && containsCJK(needle))

        let windowStart = usesCJKWindow
            ? cjkWindowStart(before: wordStart, in: text)
            : latinWindowStart(before: wordStart, in: text)

        let hasEllipsis = windowStart > text.startIndex
        let snippetText = (hasEllipsis ? ellipsis : "") + text[windowStart...]
        let matchOffset = text.distance(from: windowStart, to: hitRange.lowerBound)
            + (hasEllipsis ? ellipsis.count : 0)
        let matchLength = text.distance(from: hitRange.lowerBound, to: hitRange.upperBound)
        let matchStart = snippetText.index(snippetText.startIndex, offsetBy: matchOffset)
        let matchEnd = snippetText.index(matchStart, offsetBy: matchLength)
        let matchRange = matchStart..<matchEnd

        var highlights = allRanges(of: needle, in: snippetText)
        if !highlights.contains(matchRange) {
            highlights.insert(matchRange, at: 0)
        }

        return SearchSnippet(
            text: snippetText,
            hasLeadingEllipsis: hasEllipsis,
            matchRange: matchRange,
            highlightRanges: highlights
        )
    }

    // MARK: - Windowing internals

    /// Expands `range` across contiguous non-CJK word characters so a substring
    /// hit (e.g. `"cipe"` inside `"recipes"`) never cuts its enclosing word.
    private static func enclosingWordRange(
        for range: Range<String.Index>,
        in text: String
    ) -> Range<String.Index> {
        var lower = range.lowerBound
        while lower > text.startIndex {
            let previous = text.index(before: lower)
            guard isNonCJKWordCharacter(text[previous]) else { break }
            lower = previous
        }
        var upper = range.upperBound
        while upper < text.endIndex {
            guard isNonCJKWordCharacter(text[upper]) else { break }
            upper = text.index(after: upper)
        }
        return lower..<upper
    }

    private static func isNonCJKWordCharacter(_ character: Character) -> Bool {
        if character.unicodeScalars.contains(where: isCJKScalar) {
            return false
        }
        return character.isLetter || character.isNumber || character == "'" || character == "\u{2019}"
    }

    /// CJK pre-context: keep 6–8 characters before `wordStart`, skipping leading
    /// punctuation/whitespace and avoiding slicing an embedded Latin word.
    private static func cjkWindowStart(
        before wordStart: String.Index,
        in text: String
    ) -> String.Index {
        guard text.index(wordStart, offsetBy: -(cjkPreContextRange.upperBound + 1), limitedBy: text.startIndex) != nil else {
            return text.startIndex
        }

        var start = text.index(wordStart, offsetBy: -cjkPreContextRange.upperBound)
        while start < wordStart, text[start].isWhitespace || leadingPunctuation.contains(text[start]) {
            start = text.index(after: start)
        }
        // If `start` landed inside an embedded Latin token, step past that partial token.
        if start > text.startIndex,
           isNonCJKWordCharacter(text[text.index(before: start)]),
           isNonCJKWordCharacter(text[start]) {
            while start < wordStart, isNonCJKWordCharacter(text[start]) {
                start = text.index(after: start)
            }
        }
        while start < wordStart, text[start].isWhitespace {
            start = text.index(after: start)
        }
        return start
    }

    /// Latin pre-context: keep 16–20 characters before `wordStart`, snapped to
    /// a clean word boundary (or the nearest subsequent word/compound boundary
    /// when a long word spans the 16–20 window).
    private static func latinWindowStart(
        before wordStart: String.Index,
        in text: String
    ) -> String.Index {
        guard text.index(wordStart, offsetBy: -(latinPreContextRange.upperBound + 1), limitedBy: text.startIndex) != nil else {
            return text.startIndex
        }

        let earliest = text.index(wordStart, offsetBy: -latinPreContextRange.upperBound)
        let latestInWindow = text.index(wordStart, offsetBy: -latinPreContextRange.lowerBound)

        var fallback: String.Index?
        var candidate = earliest
        while candidate <= wordStart {
            if isWordStartBoundary(at: candidate, in: text) {
                return candidate
            }
            if candidate > latestInWindow, fallback == nil {
                let previous = text[text.index(before: candidate)]
                if previous == "-" || previous == "–" || previous == "—" || previous == "/" {
                    fallback = candidate
                }
            }
            guard candidate < wordStart else { break }
            candidate = text.index(after: candidate)
        }
        return fallback ?? wordStart
    }

    private static func isWordStartBoundary(at index: String.Index, in text: String) -> Bool {
        guard index < text.endIndex, !text[index].isWhitespace else { return false }
        guard index > text.startIndex else { return true }
        return text[text.index(before: index)].isWhitespace
    }
}
