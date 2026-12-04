import UIKit
import AnycastKit

// MARK: - Content

/// What a Show card's single meta line says about the listener's relationship
/// with the episode. Pure value: the binder maps rows into it, the cell draws
/// it. Only these states exist (no "new" dot, no "played", no dimming).
struct ShowMeta: Hashable {
    enum Transcript: Hashable {
        case none
        case available
        case translated
    }

    /// Relative date ("4d ago"); empty when the feed gave no pubDate.
    var dateText = ""
    /// The duration ("30m"), or "12m left" while in progress; empty = unknown.
    var timeText = ""
    /// Played fraction (quantized to the 36 pt meter's pixels) while the
    /// episode is in progress, nil otherwise.
    var progress: Double?
    var inPlaylist = false
    var downloaded = false
    var transcript: Transcript = .none

    /// The line in words, whatever the card collapses to visually.
    func accessibilityLabel(nowPlaying: Bool) -> String {
        var parts: [String] = []
        if nowPlaying { parts.append("Now playing") }
        if !dateText.isEmpty { parts.append(dateText) }
        if !timeText.isEmpty { parts.append(ShowCardMetaMapper.spoken(timeText)) }
        if inPlaylist { parts.append("In playlist") }
        if downloaded { parts.append("Downloaded") }
        switch transcript {
        case .none: break
        case .available: parts.append("Transcript available")
        case .translated: parts.append("Translated transcript available")
        }
        return parts.joined(separator: ", ")
    }
}

// MARK: - Mapping rows to content

enum ShowCardMetaMapper {

    /// What the stores know about one episode, looked up by enclosure URL.
    struct Facts: Equatable {
        /// playlistEpisode.playedDuration when positive.
        var played: Int64?
        /// playlistEpisode.duration, used when the feed row has none.
        var storedDuration: Int64?
        var inPlaylist = false
        var downloaded = false
        var transcript: ShowMeta.Transcript = .none
    }

    /// Live playback of the current episode; ignored for other rows.
    struct Live: Equatable {
        var isCurrent = false
        var positionMilliseconds: Int64 = 0
        var durationMilliseconds: Int64 = 0
    }

    /// Below this played fraction the episode counts as not started.
    static let minimumFraction = 0.01
    /// From this played fraction the episode counts as finished.
    static let finishedFraction = 0.99
    /// The meter is 36 pt wide: finer fractions are invisible.
    static let meterSteps = 36.0

    static func facts(
        url: String,
        members: Set<String>,
        progress: [String: PlayedProgress],
        downloaded: Set<String>,
        transcripts: Set<String>,
        translations: Set<String>
    ) -> Facts {
        Facts(
            played: progress[url]?.playedMilliseconds,
            storedDuration: progress[url]?.durationMilliseconds,
            inPlaylist: members.contains(url),
            downloaded: downloaded.contains(url),
            transcript: translations.contains(url) ? .translated : (transcripts.contains(url) ? .available : .none)
        )
    }

    static func meta(
        pubDateMilliseconds: Int64?,
        feedDurationMilliseconds: Int64?,
        facts: Facts,
        live: Live,
        now: Date = Date()
    ) -> ShowMeta {
        var meta = ShowMeta(
            dateText: pubDateMilliseconds.map { RelativeTimeFormatter.format($0, now: now) } ?? "",
            inPlaylist: facts.inPlaylist,
            downloaded: facts.downloaded,
            transcript: facts.transcript
        )
        let knownDuration: Int64
        if let feed = feedDurationMilliseconds, feed > 0 { knownDuration = feed }
        else if let stored = facts.storedDuration, stored > 0 { knownDuration = stored }
        else { knownDuration = 0 }

        var played: Int64 = 0
        var duration: Int64 = 0
        if live.isCurrent, live.durationMilliseconds > 0, live.positionMilliseconds > 0 {
            played = live.positionMilliseconds
            duration = live.durationMilliseconds
        } else if let stored = facts.played, stored > 0 {
            played = stored
            duration = knownDuration
        }
        if duration > 0 {
            let fraction = Double(played) / Double(duration)
            let left = PlaylistCardDisplay.timeLeft(durationMilliseconds: duration, playedMilliseconds: played)
            if fraction >= minimumFraction, fraction < finishedFraction, left.hasSuffix(" left") {
                meta.progress = (fraction * meterSteps).rounded() / meterSteps
                meta.timeText = left
                return meta
            }
        }
        meta.timeText = knownDuration > 0 ? TimeFormats.formatDuration(knownDuration) : ""
        return meta
    }

    /// "1h 5m left" → "1 hour 5 minutes left"; "30m" → "30 minutes".
    static func spoken(_ text: String) -> String {
        text.split(separator: " ").map { word -> String in
            guard let unit = word.last, unit == "h" || unit == "m",
                  let value = Int(word.dropLast()) else { return String(word) }
            let name = unit == "h" ? "hour" : "minute"
            return "\(value) \(name)\(value == 1 ? "" : "s")"
        }.joined(separator: " ")
    }
}

// MARK: - Fitting (pure)

/// Decides which parts of the meta line stay when the card is too narrow. The
/// date never goes; everything else collapses from the RIGHT: the labelled
/// "In playlist" becomes its icon, then the trailing icons drop right to left
/// (transcript, downloaded, in-playlist), and the duration / time left goes last.
enum ShowMetaFit {

    enum Item: Equatable {
        case date, time, inPlaylistLabel, inPlaylistIcon, downloaded, transcript

        /// Text tokens join with " · ", icon-only tokens with a small gap.
        var isText: Bool {
            switch self {
            case .date, .time, .inPlaylistLabel: return true
            case .inPlaylistIcon, .downloaded, .transcript: return false
            }
        }
    }

    /// Measured widths of each token (nil = the token does not exist).
    struct Widths: Equatable {
        var date: CGFloat?
        /// Meter (when in progress) plus the time text.
        var time: CGFloat?
        var inPlaylistLabel: CGFloat?
        var inPlaylistIcon: CGFloat?
        var downloaded: CGFloat?
        var transcript: CGFloat?
        var separator: CGFloat = 0
        var iconGap: CGFloat = 0

        func width(of item: Item) -> CGFloat? {
            switch item {
            case .date: return date
            case .time: return time
            case .inPlaylistLabel: return inPlaylistLabel
            case .inPlaylistIcon: return inPlaylistIcon
            case .downloaded: return downloaded
            case .transcript: return transcript
            }
        }
    }

    enum InPlaylist: Equatable {
        case hidden, icon, label
    }

    struct Visibility: Equatable {
        var time: Bool
        var inPlaylist: InPlaylist
        var downloaded: Bool
        var transcript: Bool

        /// The visible items, in line order.
        var items: [Item] {
            var result: [Item] = [.date]
            if time { result.append(.time) }
            switch inPlaylist {
            case .hidden: break
            case .icon: result.append(.inPlaylistIcon)
            case .label: result.append(.inPlaylistLabel)
            }
            if downloaded { result.append(.downloaded) }
            if transcript { result.append(.transcript) }
            return result
        }
    }

    static func fullest(_ widths: Widths) -> Visibility {
        Visibility(
            time: widths.time != nil,
            inPlaylist: widths.inPlaylistLabel != nil ? .label : (widths.inPlaylistIcon != nil ? .icon : .hidden),
            downloaded: widths.downloaded != nil,
            transcript: widths.transcript != nil
        )
    }

    /// Whether a join (separator or gap) precedes the item that follows
    /// `soFar` of content — nothing precedes the first visible token.
    static func join(before item: Item, widths: Widths, soFar: CGFloat) -> CGFloat {
        guard soFar > 0 else { return 0 }
        return item.isText ? widths.separator : widths.iconGap
    }

    static func width(_ widths: Widths, _ visibility: Visibility) -> CGFloat {
        var total: CGFloat = 0
        for item in visibility.items {
            guard let itemWidth = widths.width(of: item) else { continue }
            total += join(before: item, widths: widths, soFar: total) + itemWidth
        }
        return total
    }

    static func fit(_ widths: Widths, available: CGFloat) -> Visibility {
        func fits(_ visibility: Visibility) -> Bool { width(widths, visibility) <= available }
        var visibility = fullest(widths)
        if fits(visibility) { return visibility }
        if visibility.inPlaylist == .label, widths.inPlaylistIcon != nil {
            visibility.inPlaylist = .icon
            if fits(visibility) { return visibility }
        }
        if visibility.transcript {
            visibility.transcript = false
            if fits(visibility) { return visibility }
        }
        if visibility.downloaded {
            visibility.downloaded = false
            if fits(visibility) { return visibility }
        }
        if visibility.inPlaylist != .hidden {
            visibility.inPlaylist = .hidden
            if fits(visibility) { return visibility }
        }
        visibility.time = false
        return visibility
    }
}

// MARK: - Drawing

/// Builds the meta line as ONE attributed string (icons and the meter are
/// text attachments sized to the meta font), so the line is a single label
/// that cannot wrap.
@MainActor
enum ShowMetaComposer {

    struct Fragments {
        var date: NSAttributedString?
        var time: NSAttributedString?
        var inPlaylistLabel: NSAttributedString?
        var inPlaylistIcon: NSAttributedString?
        var downloaded: NSAttributedString?
        var transcript: NSAttributedString?
        var separator = NSAttributedString()
        var iconGap = NSAttributedString()

        func fragment(_ item: ShowMetaFit.Item) -> NSAttributedString? {
            switch item {
            case .date: return date
            case .time: return time
            case .inPlaylistLabel: return inPlaylistLabel
            case .inPlaylistIcon: return inPlaylistIcon
            case .downloaded: return downloaded
            case .transcript: return transcript
            }
        }
    }

    static let meterSize = CGSize(width: 36, height: 4)

    static func fragments(for meta: ShowMeta, traits: UITraitCollection) -> Fragments {
        let font = TypographyV2.meta.font(traits: traits)
        let textAttributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: TypographyV2.meta.color]
        let tint = Theme.onSurfaceVariant
        var result = Fragments()
        result.separator = NSAttributedString(string: " · ", attributes: textAttributes)
        result.iconGap = NSAttributedString(string: "\u{2002}", attributes: textAttributes)
        if !meta.dateText.isEmpty {
            result.date = NSAttributedString(string: meta.dateText, attributes: textAttributes)
        }
        if !meta.timeText.isEmpty {
            let line = NSMutableAttributedString()
            var timeAttributes = textAttributes
            timeAttributes[.font] = font.monospacedDigits()
            if let progress = meta.progress {
                line.append(meter(progress, font: font, traits: traits))
                line.append(NSAttributedString(string: "\u{2002}", attributes: textAttributes))
                timeAttributes[.foregroundColor] = Theme.onSurface
            }
            line.append(NSAttributedString(string: meta.timeText, attributes: timeAttributes))
            result.time = line
        }
        if meta.inPlaylist {
            let icon = iconFragment(AppIcons.addedToList, font: font, tint: tint, traits: traits)
            result.inPlaylistIcon = icon
            let label = NSMutableAttributedString(attributedString: icon)
            label.append(NSAttributedString(string: " In playlist", attributes: textAttributes))
            result.inPlaylistLabel = label
        }
        if meta.downloaded {
            result.downloaded = iconFragment(AppIcons.downloadDone, font: font, tint: tint, traits: traits)
        }
        switch meta.transcript {
        case .none: break
        case .available:
            result.transcript = iconFragment(AppIcons.aiTranscript, font: font, tint: tint, traits: traits)
        case .translated:
            result.transcript = iconFragment(AppIcons.bilingual, font: font, tint: tint, traits: traits)
        }
        return result
    }

    static func widths(of fragments: Fragments) -> ShowMetaFit.Widths {
        func measure(_ text: NSAttributedString?) -> CGFloat? {
            text.map { ceil($0.size().width) }
        }
        return ShowMetaFit.Widths(
            date: measure(fragments.date),
            time: measure(fragments.time),
            inPlaylistLabel: measure(fragments.inPlaylistLabel),
            inPlaylistIcon: measure(fragments.inPlaylistIcon),
            downloaded: measure(fragments.downloaded),
            transcript: measure(fragments.transcript),
            separator: ceil(fragments.separator.size().width),
            iconGap: ceil(fragments.iconGap.size().width)
        )
    }

    static func compose(_ fragments: Fragments, _ visibility: ShowMetaFit.Visibility) -> NSAttributedString {
        let line = NSMutableAttributedString()
        for item in visibility.items {
            guard let fragment = fragments.fragment(item) else { continue }
            if line.length > 0 { line.append(item.isText ? fragments.separator : fragments.iconGap) }
            line.append(fragment)
        }
        return line
    }

    /// The line for `available` points. `fit` results are cached per
    /// (width, content size category, content) so scrolling re-measures
    /// nothing.
    static func line(meta: ShowMeta, available: CGFloat?, traits: UITraitCollection) -> NSAttributedString {
        let built = builtFragments(for: meta, traits: traits)
        guard let available, available > 0 else {
            return compose(built.fragments, ShowMetaFit.fullest(built.widths))
        }
        let key = FitKey(
            width: Int(available.rounded(.down)),
            category: traits.preferredContentSizeCategory.rawValue,
            style: traits.userInterfaceStyle.rawValue,
            meta: meta
        )
        if let cached = fitCache[key] { return compose(built.fragments, cached) }
        // One point of slack: attachment bounds and string kerning differ
        // from the sum of the parts by a fraction.
        let visibility = ShowMetaFit.fit(built.widths, available: available - 1)
        if fitCache.count > 512 { fitCache.removeAll() }
        fitCache[key] = visibility
        return compose(built.fragments, visibility)
    }

    /// The built fragments and their measured widths, cached per
    /// (meta, content size category, user interface style) so a dequeue
    /// rebuilds no attributed strings or images.
    private static func builtFragments(
        for meta: ShowMeta, traits: UITraitCollection
    ) -> (fragments: Fragments, widths: ShowMetaFit.Widths) {
        let key = BuiltKey(
            category: traits.preferredContentSizeCategory.rawValue,
            style: traits.userInterfaceStyle.rawValue,
            meta: meta
        )
        if let cached = builtCache[key] { return cached }
        let fragments = fragments(for: meta, traits: traits)
        let built = (fragments: fragments, widths: widths(of: fragments))
        if builtCache.count > 512 { builtCache.removeAll() }
        builtCache[key] = built
        return built
    }

    private struct BuiltKey: Hashable {
        var category: String
        var style: Int
        var meta: ShowMeta
    }

    private struct FitKey: Hashable {
        var width: Int
        var category: String
        var style: Int
        var meta: ShowMeta
    }

    private struct MeterKey: Hashable {
        var step: Int
        var style: Int
    }

    private static var builtCache: [BuiltKey: (fragments: Fragments, widths: ShowMetaFit.Widths)] = [:]
    private static var fitCache: [FitKey: ShowMetaFit.Visibility] = [:]
    private static var meterImages: [MeterKey: UIImage] = [:]

    // MARK: Parts

    private static func iconFragment(
        _ image: UIImage, font: UIFont, tint: UIColor, traits: UITraitCollection
    ) -> NSAttributedString {
        let configuration = UIImage.SymbolConfiguration(font: font, scale: .small)
        let sized = image.applyingSymbolConfiguration(configuration) ?? image
        let tinted = sized.withTintColor(tint.resolvedColor(with: traits), renderingMode: .alwaysOriginal)
        let attachment = NSTextAttachment()
        attachment.image = tinted
        attachment.bounds = CGRect(
            x: 0, y: (font.capHeight - tinted.size.height) / 2,
            width: tinted.size.width, height: tinted.size.height
        )
        let text = NSMutableAttributedString(attachment: attachment)
        text.addAttribute(.font, value: font, range: NSRange(location: 0, length: text.length))
        return text
    }

    /// The card meter: the same track, fill, 2 pt radius and 3 pt minimum
    /// fill the Playlist card draws, as an inline image.
    private static func meter(_ fraction: Double, font: UIFont, traits: UITraitCollection) -> NSAttributedString {
        let size = meterSize
        // The fraction is already quantized to meter steps: one image per
        // (step, appearance).
        let key = MeterKey(step: Int((fraction * ShowCardMetaMapper.meterSteps).rounded()), style: traits.userInterfaceStyle.rawValue)
        let image: UIImage
        if let cached = meterImages[key] {
            image = cached
        } else {
            let renderer = UIGraphicsImageRenderer(size: size)
            let track = AnycastColor.sandAlpha4.resolvedColor(with: traits)
            let fill = Theme.primary.resolvedColor(with: traits)
            image = renderer.image { _ in
                let bounds = CGRect(origin: .zero, size: size)
                track.setFill()
                UIBezierPath(roundedRect: bounds, cornerRadius: 2).fill()
                let width = max(3, size.width * CGFloat(min(max(fraction, 0), 1)))
                fill.setFill()
                UIBezierPath(roundedRect: CGRect(x: 0, y: 0, width: width, height: size.height), cornerRadius: 2).fill()
            }
            meterImages[key] = image
        }
        let attachment = NSTextAttachment()
        attachment.image = image
        attachment.bounds = CGRect(x: 0, y: (font.capHeight - size.height) / 2, width: size.width, height: size.height)
        let text = NSMutableAttributedString(attachment: attachment)
        text.addAttribute(.font, value: font, range: NSRange(location: 0, length: text.length))
        return text
    }
}
