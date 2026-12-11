import Foundation

/// How transcript lines present their optional translation. The value only
/// affects rendering, find and copy/export — `LyricLine` always keeps both
/// strings and its word timings untouched.
enum TranscriptDisplayMode: String, CaseIterable, Equatable, Sendable {
    case original
    case bilingual
    case translation
}

struct TranscriptDisplayPreferences: Equatable, Sendable {
    var mode: TranscriptDisplayMode = .bilingual
    /// Only meaningful for `.bilingual`: the translation sits above the
    /// original line.
    var translationFirst: Bool = false
}

/// UserDefaults-backed persistence for the transcript display choice.
/// Injectable so tests can use an isolated suite and never touch the user's
/// real preference.
struct TranscriptDisplayPreferencesStore {

    private enum Key {
        static let mode = "transcript.display.mode"
        static let translationFirst = "transcript.display.translationFirst"
    }

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func load() -> TranscriptDisplayPreferences {
        let mode = defaults.string(forKey: Key.mode)
            .flatMap(TranscriptDisplayMode.init(rawValue:)) ?? .bilingual
        return TranscriptDisplayPreferences(
            mode: mode,
            translationFirst: defaults.bool(forKey: Key.translationFirst)
        )
    }

    func save(_ preferences: TranscriptDisplayPreferences) {
        defaults.set(preferences.mode.rawValue, forKey: Key.mode)
        defaults.set(preferences.translationFirst, forKey: Key.translationFirst)
    }
}

// MARK: - Line presentation helpers

extension LyricLine {

    /// Whitespace-only translations are treated as absent everywhere so a
    /// mode can never render a blank line where the original exists.
    var hasTranslationText: Bool {
        !(translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// The line's text as the given display mode presents it, with the
    /// original as the fallback when no translation is available.
    func displayedText(_ display: TranscriptDisplayPreferences) -> String {
        guard hasTranslationText, let translation else { return text }
        switch display.mode {
        case .original:
            return text
        case .translation:
            return translation
        case .bilingual:
            return display.translationFirst ? "\(translation)\n\(text)" : "\(text)\n\(translation)"
        }
    }

    /// The strings a find query scans for this display mode. Bilingual scans
    /// both; translation-only falls back to the original when the line has no
    /// translation.
    func searchableTexts(_ display: TranscriptDisplayPreferences) -> [String] {
        guard hasTranslationText, let translation else { return [text] }
        switch display.mode {
        case .original:
            return [text]
        case .translation:
            return [translation]
        case .bilingual:
            return [text, translation]
        }
    }
}
