import Foundation

/// Per-line highlight UTF-16 ranges recomputed directly against the rendered
/// `LyricLine` so stale `String.Index` values can never cross transcript reloads.
struct TranscriptLineHighlight: Equatable {
    let textRanges: [NSRange]
    let translationRanges: [NSRange]
    let isCurrentMatch: Bool
}

/// One matching transcript line index in `TranscriptFindState`.
struct TranscriptFindMatch: Equatable {
    let lineIndex: Int
}

/// Pure in-page find model for the transcript page: indexes matches across
/// the text the active display mode actually shows, tracks the focused match
/// ("2 of 5"), and steps forward/backward with wrap.
struct TranscriptFindState: Equatable {

    static let noMatchesMessage = "No matches"

    private(set) var query: String = ""
    private(set) var display = TranscriptDisplayPreferences()
    private(set) var matches: [TranscriptFindMatch] = []
    private(set) var selectedMatchIndex: Int = 0
    private struct MatchKey: Equatable {
        let startMilliseconds: Int
        let text: String
    }

    private var matchedKeys: [MatchKey] = []

    /// True once the query meets the script threshold (CJK ≥ 1, Latin ≥ 2).
    var isActive: Bool {
        TextSearch.meetsThreshold(query)
    }

    var selectedMatch: TranscriptFindMatch? {
        guard matches.indices.contains(selectedMatchIndex) else { return nil }
        return matches[selectedMatchIndex]
    }

    var selectedLineIndex: Int? {
        selectedMatch?.lineIndex
    }

    /// `"2 of 5"` when active with matches, `nil` otherwise.
    var countText: String? {
        guard isActive, !matches.isEmpty else { return nil }
        return "\(selectedMatchIndex + 1) of \(matches.count)"
    }

    /// VoiceOver label with match semantics, e.g. `"Match 2 of 5"`.
    var accessibilityCountText: String? {
        guard isActive, !matches.isEmpty else { return nil }
        return "Match \(selectedMatchIndex + 1) of \(matches.count)"
    }

    /// True when the query is active (meets threshold) and matched zero lines.
    var showsNoMatches: Bool {
        isActive && matches.isEmpty
    }

    /// Rebuilds matches against `lines` for the active display mode.
    /// `preferredLineIndex` anchors the initial selection when opening from a
    /// target timestamp; otherwise an already-selected line stays selected if
    /// it still matches.
    mutating func update(
        lines: [LyricLine],
        query: String,
        display: TranscriptDisplayPreferences,
        preferredLineIndex: Int? = nil
    ) {
        let normalized = TextSearch.normalizedQuery(query)
        guard !normalized.isEmpty else {
            clear()
            return
        }

        let wasActive = isActive
        let previousKey = matchedKeys.indices.contains(selectedMatchIndex) ? matchedKeys[selectedMatchIndex] : nil
        matchedKeys.removeAll(keepingCapacity: true)

        self.query = normalized
        self.display = display
        self.matches.removeAll(keepingCapacity: true)

        guard TextSearch.meetsThreshold(normalized) else {
            selectedMatchIndex = 0
            return
        }

        for (index, line) in lines.enumerated() where !line.isUntranscribedGap {
            guard !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                continue
            }
            let matched = line.searchableTexts(display)
                .contains { TextSearch.contains(normalized, in: $0) }
            guard matched else { continue }
            matches.append(TranscriptFindMatch(lineIndex: index))
            matchedKeys.append(MatchKey(startMilliseconds: line.startMilliseconds, text: line.text))
        }

        guard !matches.isEmpty else {
            selectedMatchIndex = 0
            return
        }

        if let anchor = preferredLineIndex {
            selectedMatchIndex = matches.firstIndex(where: { $0.lineIndex >= anchor }) ?? 0
        } else if wasActive, let previousKey,
                  let kept = matchedKeys.firstIndex(of: previousKey) {
            selectedMatchIndex = kept
        } else {
            selectedMatchIndex = 0
        }
    }

    /// Steps to the next matching line (wrapping from the last to the first)
    /// and returns that line's index.
    @discardableResult
    mutating func stepNext() -> Int? {
        guard !matches.isEmpty else { return nil }
        selectedMatchIndex = (selectedMatchIndex + 1) % matches.count
        return matches[selectedMatchIndex].lineIndex
    }

    /// Steps to the previous matching line (wrapping from the first to the last)
    /// and returns that line's index.
    @discardableResult
    mutating func stepPrevious() -> Int? {
        guard !matches.isEmpty else { return nil }
        selectedMatchIndex = (selectedMatchIndex - 1 + matches.count) % matches.count
        return matches[selectedMatchIndex].lineIndex
    }

    /// Computes UTF-16 highlight ranges directly against `line` at cell
    /// configuration time so no cached `String.Index` can outlive its text.
    /// Ranges follow the same mode rules as the search: original only,
    /// both (bilingual), or translation with an original fallback.
    func highlight(forLine lineIndex: Int, line: LyricLine) -> TranscriptLineHighlight? {
        guard isActive,
              let matchIdx = matches.firstIndex(where: { $0.lineIndex == lineIndex })
        else {
            return nil
        }
        let textRanges: [NSRange]
        let translationRanges: [NSRange]
        let hasTranslation = line.hasTranslationText && line.translation != nil
        switch display.mode {
        case .original:
            textRanges = TextSearch.allNSRanges(of: query, in: line.text)
            translationRanges = []
        case .bilingual:
            textRanges = TextSearch.allNSRanges(of: query, in: line.text)
            translationRanges = hasTranslation
                ? TextSearch.allNSRanges(of: query, in: line.translation ?? "")
                : []
        case .translation:
            if hasTranslation {
                textRanges = []
                translationRanges = TextSearch.allNSRanges(of: query, in: line.translation ?? "")
            } else {
                textRanges = TextSearch.allNSRanges(of: query, in: line.text)
                translationRanges = []
            }
        }
        guard !textRanges.isEmpty || !translationRanges.isEmpty else { return nil }
        return TranscriptLineHighlight(
            textRanges: textRanges,
            translationRanges: translationRanges,
            isCurrentMatch: matchIdx == selectedMatchIndex
        )
    }

    mutating func clear() {
        self = TranscriptFindState()
    }
}
