import Foundation

/// Renders kept Moments as portable UTF-8 Markdown grouped by show and
/// episode. The exporter is pure and UI-free: every user-controlled string
/// (titles, quote lines, translations, notes) is escaped so it cannot inject
/// Markdown structure, and quote lines are emitted as blockquotes.
public enum MomentMarkdownExporter {

    /// Characters that would otherwise open or alter Markdown structure when
    /// they appear in user text. Every ASCII punctuation escape is valid in
    /// CommonMark, so escaping conservatively keeps the rendered text intact.
    private static let escapable: Set<Character> = [
        "\\", "`", "*", "_", "{", "}", "[", "]", "(", ")", "#", "+", "-",
        "!", "|", ">", "<", "~", "=", "&",
    ]

    /// Escapes user-controlled text for safe inline or block Markdown use.
    public static func escape(_ text: String) -> String {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var result = ""
        result.reserveCapacity(normalized.count + 8)
        var atLineStart = true
        var leadingDigits = 0
        for character in normalized {
            if character == "\n" || character == "\r" {
                result.append(character)
                atLineStart = true
                leadingDigits = 0
                continue
            }
            if atLineStart {
                if character.isNumber {
                    leadingDigits += 1
                    result.append(character)
                    continue
                }
                if character == "." && leadingDigits > 0 {
                    result.append("\\.")
                    leadingDigits = 0
                    atLineStart = false
                    continue
                }
                if character == " " || character == "\t" {
                    result.append(character)
                    continue
                }
                atLineStart = false
            }
            if escapable.contains(character) {
                result.append("\\")
            }
            result.append(character)
        }
        return result
    }

    /// Alias with a descriptive name for link text and titles.
    public static func escapeMarkdown(_ text: String) -> String {
        escape(text)
    }

    /// Escapes link label text (the same conservative rule as body text).
    public static func escapeLinkText(_ text: String) -> String {
        escape(text)
    }

    /// Escapes a Markdown link destination so parentheses, angle brackets,
    /// backslashes, and whitespace cannot end the link early.
    public static func escapeLinkDestination(_ destination: String) -> String {
        let normalized = destination
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var result = ""
        result.reserveCapacity(normalized.count + 8)
        for character in normalized {
            switch character {
            case "\\", "(", ")", "<", ">":
                result.append("\\")
                result.append(character)
            case " ", "\n", "\t":
                result.append("%20")
            default:
                result.append(character)
            }
        }
        return result
    }

    /// Generates the escaped Markdown document for `moments`. An empty list
    /// produces an empty document.
    public static func markdown(for moments: [Moment]) -> String {
        guard !moments.isEmpty else { return "" }

        let grouped = Dictionary(grouping: moments) { moment in
            ShowEpisodeKey(
                show: moment.showTitle.trimmingCharacters(in: .whitespacesAndNewlines),
                episode: moment.episodeTitle.trimmingCharacters(in: .whitespacesAndNewlines),
                enclosureURL: moment.enclosureURL
            )
        }

        let shows = Dictionary(grouping: grouped.keys) { $0.show }
        var sections: [String] = ["# Moments\n"]

        for show in shows.keys.sorted(by: lessCaseInsensitive) {
            let flatShow = flattenedHeading(show)
            let showTitle = flatShow.isEmpty ? "Untitled Show" : flatShow
            sections.append("## \(escape(showTitle))\n")

            let episodes = shows[show] ?? []
            let sortedEpisodes = episodes.sorted { lhs, rhs in
                if lhs.episode.localizedCaseInsensitiveCompare(rhs.episode) != .orderedSame {
                    return lessCaseInsensitive(lhs.episode, rhs.episode)
                }
                return lessCaseInsensitive(lhs.enclosureURL, rhs.enclosureURL)
            }

            for episodeKey in sortedEpisodes {
                let flatEpisode = flattenedHeading(episodeKey.episode)
                let episodeTitle = flatEpisode.isEmpty ? "Untitled Episode" : flatEpisode
                sections.append("### \(escape(episodeTitle))\n")

                let episodeMoments = (grouped[episodeKey] ?? []).sorted { lhs, rhs in
                    if lhs.startMilliseconds != rhs.startMilliseconds {
                        return lhs.startMilliseconds < rhs.startMilliseconds
                    }
                    if lhs.endMilliseconds != rhs.endMilliseconds {
                        return lhs.endMilliseconds < rhs.endMilliseconds
                    }
                    return lhs.createdAt < rhs.createdAt
                }

                var blocks: [String] = []
                for moment in episodeMoments {
                    blocks.append(render(moment))
                }
                sections.append(blocks.joined(separator: "\n\n---\n\n") + "\n")
            }
        }

        return sections.joined(separator: "\n").trimmingCharacters(in: .newlines) + "\n"
    }

    /// Convenience aliases used by callers/tests.
    public static func export(_ moments: [Moment]) -> String {
        markdown(for: moments)
    }

    public static func export(moments: [Moment]) -> String {
        markdown(for: moments)
    }

    public static func markdown(from moments: [Moment]) -> String {
        markdown(for: moments)
    }

    public static func markdown(moments: [Moment]) -> String {
        markdown(for: moments)
    }

    /// UTF-8 encoded form of `markdown(for:)`.
    public static func data(for moments: [Moment]) -> Data {
        Data(markdown(for: moments).utf8)
    }

    // MARK: - Rendering

    private struct ShowEpisodeKey: Hashable {
        let show: String
        let episode: String
        let enclosureURL: String
    }

    private static func render(_ moment: Moment) -> String {
        var lines: [String] = []

        let start = timestamp(moment.startMilliseconds)
        if moment.endMilliseconds > moment.startMilliseconds {
            let end = timestamp(moment.endMilliseconds)
            lines.append("**\(start) – \(end)**")
        } else {
            lines.append("**\(start)**")
        }

        let quoteLines = moment.text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                let escaped = escape(String(line))
                return escaped.isEmpty ? ">" : "> \(escaped)"
            }
        if !quoteLines.isEmpty {
            lines.append(quoteLines.joined(separator: "\n"))
        }

        if let translation = moment.translation?.trimmingCharacters(in: .whitespacesAndNewlines),
           !translation.isEmpty {
            lines.append("*Translation:* \(escapeMultiline(translation))")
        }

        if let note = moment.note?.trimmingCharacters(in: .whitespacesAndNewlines),
           !note.isEmpty {
            lines.append("**Note:** \(escapeMultiline(note))")
        }

        return lines.joined(separator: "\n\n")
    }

    private static func escapeMultiline(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { escape(String($0)) }
            .joined(separator: "\n")
    }

    /// Flattens CR/LF and runs of whitespace so titles remain one heading
    /// line and cannot introduce extra Markdown blocks.
    private static func flattenedHeading(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    private static func lessCaseInsensitive(_ lhs: String, _ rhs: String) -> Bool {
        lhs.localizedCaseInsensitiveCompare(rhs) == .orderedAscending
    }

    /// `mm:ss` (or `h:mm:ss`) timestamp used inside the exported document.
    static func timestamp(_ milliseconds: Int) -> String {
        let total = max(milliseconds, 0) / 1_000
        let hours = total / 3_600
        let minutes = (total / 60) % 60
        let seconds = total % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
            : String(format: "%02d:%02d", minutes, seconds)
    }
}
