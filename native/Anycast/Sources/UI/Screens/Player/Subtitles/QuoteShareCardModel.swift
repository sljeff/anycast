import AnycastKit
import UIKit

/// The three fixed visual templates for a rendered quote card.
enum QuoteShareCardTemplate: String, CaseIterable, Equatable, Sendable {
    case cover
    case paper
    case ink

    var title: String {
        switch self {
        case .cover: return "Cover"
        case .paper: return "Paper"
        case .ink: return "Ink"
        }
    }
}

/// How the quote body presents original and translated lines.
enum QuoteShareCardLanguageMode: String, CaseIterable, Equatable, Sendable {
    case original
    case bilingual
    case translation

    var title: String {
        switch self {
        case .original: return "Original"
        case .bilingual: return "Bilingual"
        case .translation: return "Translation"
        }
    }
}

/// One transcript-coordinate quote line with its optional translation.
struct QuoteShareCardLine: Equatable, Sendable {
    var original: String
    var translation: String?

    init(original: String, translation: String? = nil) {
        self.original = original
        self.translation = translation
    }

    var trimmedOriginal: String {
        original.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var trimmedTranslation: String? {
        let value = translation?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? nil : value
    }

    var hasTranslation: Bool { trimmedTranslation != nil }
}

/// Everything the renderer and preview sheet need for one card.
///
/// `includeNote` defaults to `false` even when `note` is present so a private
/// personal note is never exported unless the listener explicitly opts in.
struct QuoteShareCardModel {
    var showTitle: String
    var episodeTitle: String
    var artworkURL: String?
    var artwork: UIImage?
    /// RGB-packed dominant artwork color (0xRRGGBB), used by the Cover
    /// template. Falls back to `PaletteService.fallbackRGB`.
    var paletteRGB: UInt32 = PaletteService.fallbackRGB
    var lines: [QuoteShareCardLine]
    var note: String?
    var includeNote: Bool = false
    var languageMode: QuoteShareCardLanguageMode = .original
    /// Bilingual order matching `TranscriptDisplayPreferences.translationFirst`.
    var translationFirst: Bool = false
    var startMilliseconds: Int?
    var endMilliseconds: Int?
    var rssFeedURL: String?
    var enclosureURL: String?
    /// The resolved public short link, or nil while unresolved/private.
    var resolvedShortLink: URL?
    var template: QuoteShareCardTemplate = .cover

    init(
        showTitle: String,
        episodeTitle: String,
        artworkURL: String? = nil,
        artwork: UIImage? = nil,
        paletteRGB: UInt32 = PaletteService.fallbackRGB,
        lines: [QuoteShareCardLine],
        note: String? = nil,
        includeNote: Bool = false,
        languageMode: QuoteShareCardLanguageMode = .original,
        translationFirst: Bool = false,
        startMilliseconds: Int? = nil,
        endMilliseconds: Int? = nil,
        rssFeedURL: String? = nil,
        enclosureURL: String? = nil,
        resolvedShortLink: URL? = nil,
        template: QuoteShareCardTemplate = .cover
    ) {
        self.showTitle = showTitle
        self.episodeTitle = episodeTitle
        self.artworkURL = artworkURL
        self.artwork = artwork
        self.paletteRGB = paletteRGB
        self.lines = lines
        self.note = note
        self.includeNote = includeNote
        self.languageMode = languageMode
        self.translationFirst = translationFirst
        self.startMilliseconds = startMilliseconds
        self.endMilliseconds = endMilliseconds
        self.rssFeedURL = rssFeedURL
        self.enclosureURL = enclosureURL
        self.resolvedShortLink = resolvedShortLink
        self.template = template
    }

    // MARK: - Derived presentation

    var hasTranslation: Bool {
        lines.contains(where: \.hasTranslation)
    }

    var trimmedNote: String? {
        let value = note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? nil : value
    }

    var hasNote: Bool { trimmedNote != nil }

    /// The effective mode: a sheet with no translation across any quote line
    /// always presents the original text, regardless of stored preference.
    var effectiveLanguageMode: QuoteShareCardLanguageMode {
        hasTranslation ? languageMode : .original
    }

    /// `12:11` for a single start or `12:11 – 12:34` for a range.
    var timestampBadgeText: String? {
        guard let startMilliseconds else { return nil }
        let start = max(0, startMilliseconds)
        let startText = LyricsTimestamp.string(milliseconds: start)
        guard let endMilliseconds else { return startText }
        let end = max(start, endMilliseconds)
        guard end > start else { return startText }
        return "\(startText) – \(LyricsTimestamp.string(milliseconds: end))"
    }

    /// English listener prompt: a positive transcript start becomes
    /// `Listen at 12:11`; otherwise the generic `Listen on Anycast`.
    var listenerPrompt: String {
        guard let startMilliseconds, startMilliseconds > 0 else {
            return "Listen on Anycast"
        }
        return "Listen at \(LyricsTimestamp.string(milliseconds: startMilliseconds))"
    }

    /// A valid resolved public short link, or nil when only the generic
    /// fallback should be used. Requires both an eligible public source URL
    /// pair and an approved Anycast public share destination; a raw feed URL,
    /// arbitrary host, or prefilled link on a private model is never used.
    var validResolvedShortLink: URL? {
        guard SharePrivacyFilter.allowsPublicShare(
            rssFeedURL: rssFeedURL,
            enclosureURL: enclosureURL
        ),
        let resolvedShortLink,
        SharePrivacyFilter.isApprovedPublicShareDestination(resolvedShortLink)
        else { return nil }
        return resolvedShortLink
    }

    /// Payload encoded into the QR code. Never contains a feed URL or a
    /// personal note.
    var qrPayload: String {
        validResolvedShortLink?.absoluteString ?? SharePrivacyFilter.fallbackURL.absoluteString
    }

    /// Text shown beside the brand mark. Public short link when resolved;
    /// otherwise the generic Anycast destination — never a raw feed URL.
    var footerLinkText: String {
        validResolvedShortLink?.absoluteString ?? "anycast.website"
    }

    /// Display entries in reading order for the current mode.
    func displayEntries() -> [QuoteShareDisplayEntry] {
        var result: [QuoteShareDisplayEntry] = []
        let mode = effectiveLanguageMode
        for line in lines {
            let original = line.trimmedOriginal
            let translation = line.trimmedTranslation
            switch mode {
            case .original:
                if !original.isEmpty {
                    result.append(QuoteShareDisplayEntry(kind: .original, text: original))
                }
            case .translation:
                if let translation {
                    result.append(QuoteShareDisplayEntry(kind: .translationPrimary, text: translation))
                } else if !original.isEmpty {
                    result.append(QuoteShareDisplayEntry(kind: .original, text: original))
                }
            case .bilingual:
                let originalEntry = original.isEmpty
                    ? nil
                    : QuoteShareDisplayEntry(kind: .original, text: original)
                let translationEntry = translation.map {
                    QuoteShareDisplayEntry(kind: .translation, text: $0)
                }
                if translationFirst {
                    if let translationEntry { result.append(translationEntry) }
                    if let originalEntry { result.append(originalEntry) }
                } else {
                    if let originalEntry { result.append(originalEntry) }
                    if let translationEntry { result.append(translationEntry) }
                }
            }
        }
        return result
    }

    // MARK: - Line building helpers

    /// Splits a quote and its optional translation into paired lines. Equal
    /// line counts pair line-for-line; otherwise the values stay together in
    /// a single block so no text is dropped.
    static func lines(original: String, translation: String?) -> [QuoteShareCardLine] {
        let originalLines = normalizedLines(original)
        let translationLines = normalizedLines(translation ?? "")
        if originalLines.isEmpty && translationLines.isEmpty { return [] }
        if translationLines.isEmpty {
            return originalLines.map { QuoteShareCardLine(original: $0) }
        }
        if originalLines.isEmpty {
            return translationLines.map { QuoteShareCardLine(original: $0) }
        }
        if originalLines.count == translationLines.count {
            return zip(originalLines, translationLines).map {
                QuoteShareCardLine(original: $0.0, translation: $0.1)
            }
        }
        if originalLines.count == 1 {
            return [QuoteShareCardLine(
                original: originalLines[0],
                translation: translationLines.joined(separator: "\n")
            )]
        }
        if translationLines.count == 1 {
            return [QuoteShareCardLine(
                original: originalLines.joined(separator: "\n"),
                translation: translationLines[0]
            )]
        }
        return [QuoteShareCardLine(
            original: originalLines.joined(separator: "\n"),
            translation: translationLines.joined(separator: "\n")
        )]
    }

    private static func normalizedLines(_ raw: String) -> [String] {
        raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }
}

/// One styled entry produced by `QuoteShareCardModel.displayEntries()`.
struct QuoteShareDisplayEntry: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        case original
        case translation
        case translationPrimary
    }

    let kind: Kind
    let text: String
}
