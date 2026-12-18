import AnycastKit
import CoreImage
import UIKit

/// One top-show entry shown on the bounded listening summary card.
struct ListeningSummaryTopShow {
    let key: String
    let title: String
    let artworkURL: String?
    var artwork: UIImage?
    let seconds: Int64
    let hoursText: String
}

/// Frozen content for one listening summary share card. Built from a
/// `ListeningStatsSnapshot` synchronously when the share sheet opens so
/// background sync updates can never mutate the open preview.
struct ListeningSummaryShareModel {
    var periodTitle: String
    var totalHoursText: String
    var episodeSummaryText: String
    var rhythmPeakText: String
    var hourlyTotals: [Int64]
    var topShows: [ListeningSummaryTopShow]
    var paletteRGB: UInt32
    var template: QuoteShareCardTemplate

    /// The public destination encoded into the QR code. Listening summaries
    /// never reference private feed URLs.
    var qrPayload: String {
        SharePrivacyFilter.fallbackURL.absoluteString
    }

    init(
        snapshot: ListeningStatsSnapshot,
        periodTitle: String,
        now: Date = Date(),
        calendar: Calendar = .current,
        timeZone: TimeZone? = nil,
        template: QuoteShareCardTemplate = .cover,
        paletteRGB: UInt32 = PaletteService.fallbackRGB
    ) {
        self.periodTitle = periodTitle
        self.totalHoursText = ListeningPageModel.hoursText(seconds: snapshot.totalAudibleSeconds)
        self.episodeSummaryText = ListeningPageModel.episodeSummaryText(snapshot: snapshot)
        self.rhythmPeakText = snapshot.rhythmLabel
        var hourly = snapshot.hourlyTotals
        if hourly.count < 24 {
            hourly.append(contentsOf: Array(repeating: Int64(0), count: 24 - hourly.count))
        } else if hourly.count > 24 {
            hourly = Array(hourly.prefix(24))
        }
        self.hourlyTotals = hourly
        self.topShows = snapshot.topShows.prefix(3).map { show in
            let title = show.title.trimmingCharacters(in: .whitespacesAndNewlines)
            return ListeningSummaryTopShow(
                key: show.key,
                title: title.isEmpty ? "Unknown Show" : title,
                artworkURL: show.artworkURL,
                artwork: nil,
                seconds: show.audibleSeconds,
                hoursText: ListeningPageModel.hoursText(seconds: show.audibleSeconds)
            )
        }
        self.template = template
        self.paletteRGB = paletteRGB
    }
}

/// What one render produced: the exact 1080x1350 physical-pixel image plus
/// the visible top-show rows (for tests and layout verification).
struct ListeningSummaryShareRenderResult {
    let image: UIImage
    let renderedShowCount: Int
    let renderedTitles: [String]
}

/// Off-screen renderer for the bounded 4:5 listening summary card: always
/// exactly `1080px × 1350px` in physical pixels, with a sharp QR code to the
/// public Anycast destination.
enum ListeningSummaryShareCardRenderer {
    static let pixelWidth: CGFloat = 1080
    static let pixelHeight: CGFloat = 1350
    static let maximumArtworkPixelSize: CGFloat = QuoteShareArtworkLoader.maxPixelSize
    static let maximumTopShows = 3
    static let quietZoneModules: Int = QuoteShareCardRenderer.quietZoneModules

    private enum Layout {
        static let horizontalInset: CGFloat = 72
        static let topInset: CGFloat = 72
        static let contentWidth = pixelWidth - 2 * horizontalInset
        static let periodHeight: CGFloat = 36
        static let totalTop: CGFloat = 116
        static let totalHeight: CGFloat = 126
        static let summaryTop: CGFloat = 252
        static let summaryHeight: CGFloat = 40
        static let rhythmHeaderTop: CGFloat = 322
        static let rhythmHeaderHeight: CGFloat = 28
        static let rhythmPeakTop: CGFloat = 354
        static let rhythmPeakHeight: CGFloat = 50
        static let rhythmBarsTop: CGFloat = 416
        static let rhythmBarsHeight: CGFloat = 44
        static let showsHeaderTop: CGFloat = 494
        static let showsHeaderHeight: CGFloat = 28
        static let showsTop: CGFloat = 536
        static let showRowHeight: CGFloat = 132
        static let showRowGap: CGFloat = 14
        static let artworkSide: CGFloat = 96
        static let artworkCorner: CGFloat = 20
        static let footerDividerY: CGFloat = 1010
        static let footerTop: CGFloat = 1042
        static let footerQRSize: CGFloat = 208
        static let footerBrandHeight: CGFloat = 44
    }

    private struct CardStyle {
        let backgroundTop: UIColor
        let backgroundBottom: UIColor
        let primaryText: UIColor
        let secondaryText: UIColor
        let accent: UIColor
        let placeholder: UIColor
        let divider: UIColor
        let track: UIColor
    }

    // MARK: - Public entry points

    static func render(_ model: ListeningSummaryShareModel) -> UIImage {
        renderResult(model).image
    }

    static func pngData(_ model: ListeningSummaryShareModel) -> Data? {
        render(model).pngData()
    }

    static func renderPNGData(_ model: ListeningSummaryShareModel) -> Data? {
        render(model).pngData()
    }

    static func renderResult(_ model: ListeningSummaryShareModel) -> ListeningSummaryShareRenderResult {
        let style = style(for: model)
        let shows = Array(model.topShows.prefix(maximumTopShows))
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let size = CGSize(width: pixelWidth, height: pixelHeight)
        let image = UIGraphicsImageRenderer(size: size, format: format).image { context in
            drawBackground(style: style, size: size, in: context.cgContext)
            drawHeader(model: model, style: style)
            drawRhythm(model: model, style: style)
            drawTopShows(shows, style: style)
            drawFooter(style: style)
        }
        return ListeningSummaryShareRenderResult(
            image: image,
            renderedShowCount: shows.count,
            renderedTitles: shows.map(\.title)
        )
    }

    // MARK: - Style

    private static func style(for model: ListeningSummaryShareModel) -> CardStyle {
        let colors = paletteColors(for: model)
        switch model.template {
        case .cover:
            return CardStyle(
                backgroundTop: colors.top,
                backgroundBottom: colors.bottom,
                primaryText: UIColor(white: 0.96, alpha: 1), // preflight:allow fixed export card palette
                secondaryText: UIColor(white: 0.95, alpha: 0.72), // preflight:allow fixed export card palette
                accent: UIColor(red: 0.86, green: 0.70, blue: 0.40, alpha: 1), // preflight:allow fixed export card palette
                placeholder: UIColor(white: 1, alpha: 0.10), // preflight:allow fixed export card palette
                divider: UIColor(white: 1, alpha: 0.16), // preflight:allow fixed export card palette
                track: UIColor(white: 1, alpha: 0.14) // preflight:allow fixed export card palette
            )
        case .paper:
            return CardStyle(
                backgroundTop: color(hex: 0xF6F2EA),
                backgroundBottom: color(hex: 0xEFE9DC),
                primaryText: color(hex: 0x1E1B16),
                secondaryText: color(hex: 0x6E6558),
                accent: color(hex: 0x9B6A25),
                placeholder: color(hex: 0xDDD2BE),
                divider: color(hex: 0xD8CEBC),
                track: color(hex: 0xE1D7C5)
            )
        case .ink:
            return CardStyle(
                backgroundTop: color(hex: 0x171614),
                backgroundBottom: color(hex: 0x0C0C0B),
                primaryText: color(hex: 0xF2F0E9),
                secondaryText: color(hex: 0x9E9A92),
                accent: color(hex: 0xD0A85A),
                placeholder: color(hex: 0x262521),
                divider: color(hex: 0x2D2B26),
                track: color(hex: 0x2A2824)
            )
        }
    }

    private static func paletteColors(for model: ListeningSummaryShareModel) -> (top: UIColor, bottom: UIColor) {
        let base = color(fromRGB: model.paletteRGB)
        var hue: CGFloat = 0
        var saturation: CGFloat = 0
        var brightness: CGFloat = 0
        var alpha: CGFloat = 0
        base.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        let top = UIColor(
            hue: hue,
            saturation: min(max(saturation * 0.85, 0.12), 0.55),
            brightness: min(max(brightness * 0.55, 0.12), 0.30),
            alpha: 1
        )
        let bottom = UIColor(
            hue: hue,
            saturation: min(max(saturation * 0.75, 0.10), 0.45),
            brightness: 0.055,
            alpha: 1
        )
        return (top, bottom)
    }

    private static func color(fromRGB rgb: UInt32) -> UIColor {
        UIColor(
            red: CGFloat((rgb >> 16) & 0xFF) / 255,
            green: CGFloat((rgb >> 8) & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255,
            alpha: 1
        )
    }

    private static func color(hex: UInt32) -> UIColor {
        color(fromRGB: hex)
    }

    // MARK: - Text helpers

    private static func attributedText(
        _ text: String,
        font: UIFont,
        color: UIColor,
        lineBreakMode: NSLineBreakMode = .byTruncatingTail,
        alignment: NSTextAlignment = .left
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = lineBreakMode
        paragraph.alignment = alignment
        return NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ])
    }

    private static func drawText(
        _ text: String,
        in rect: CGRect,
        font: UIFont,
        color: UIColor,
        alignment: NSTextAlignment = .left,
        lineBreakMode: NSLineBreakMode = .byTruncatingTail
    ) {
        let attr = attributedText(
            text, font: font, color: color, lineBreakMode: lineBreakMode, alignment: alignment
        )
        attr.draw(
            with: rect,
            options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine],
            context: nil
        )
    }

    private static func fittedFont(
        for text: String,
        startSize: CGFloat,
        minimumSize: CGFloat,
        weight: UIFont.Weight,
        width: CGFloat
    ) -> UIFont {
        var size = startSize
        while size > minimumSize {
            let font = UIFont.systemFont(ofSize: size, weight: weight)
            let measured = (text as NSString).size(withAttributes: [.font: font]).width
            if measured <= width { return font }
            size -= 4
        }
        return UIFont.systemFont(ofSize: minimumSize, weight: weight)
    }

    // MARK: - Sections

    private static func drawBackground(style: CardStyle, size: CGSize, in context: CGContext) {
        guard let gradient = CGGradient(
            colorsSpace: CGColorSpaceCreateDeviceRGB(),
            colors: [style.backgroundTop.cgColor, style.backgroundBottom.cgColor] as CFArray,
            locations: [0, 1]
        ) else {
            style.backgroundBottom.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            return
        }
        context.drawLinearGradient(
            gradient,
            start: .zero,
            end: CGPoint(x: size.width * 0.35, y: size.height),
            options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
        )
    }

    private static func drawHeader(model: ListeningSummaryShareModel, style: CardStyle) {
        drawText(
            model.periodTitle,
            in: CGRect(
                x: Layout.horizontalInset, y: Layout.topInset,
                width: Layout.contentWidth, height: Layout.periodHeight
            ),
            font: UIFont.systemFont(ofSize: 28, weight: .semibold),
            color: style.accent
        )

        let totalFont = fittedFont(
            for: model.totalHoursText,
            startSize: 104,
            minimumSize: 48,
            weight: .bold,
            width: Layout.contentWidth
        )
        drawText(
            model.totalHoursText,
            in: CGRect(
                x: Layout.horizontalInset, y: Layout.totalTop,
                width: Layout.contentWidth, height: Layout.totalHeight
            ),
            font: totalFont,
            color: style.primaryText
        )

        drawText(
            model.episodeSummaryText,
            in: CGRect(
                x: Layout.horizontalInset, y: Layout.summaryTop,
                width: Layout.contentWidth, height: Layout.summaryHeight
            ),
            font: UIFont.systemFont(ofSize: 30, weight: .regular),
            color: style.secondaryText
        )
    }

    private static func drawRhythm(model: ListeningSummaryShareModel, style: CardStyle) {
        drawText(
            "LISTENING RHYTHM",
            in: CGRect(
                x: Layout.horizontalInset, y: Layout.rhythmHeaderTop,
                width: Layout.contentWidth, height: Layout.rhythmHeaderHeight
            ),
            font: UIFont.systemFont(ofSize: 22, weight: .semibold),
            color: style.secondaryText
        )
        drawText(
            model.rhythmPeakText,
            in: CGRect(
                x: Layout.horizontalInset, y: Layout.rhythmPeakTop,
                width: Layout.contentWidth, height: Layout.rhythmPeakHeight
            ),
            font: UIFont.systemFont(ofSize: 38, weight: .semibold),
            color: style.primaryText
        )

        let barCount = max(1, model.hourlyTotals.count)
        let maxValue = model.hourlyTotals.max() ?? 0
        let gap: CGFloat = 6
        let barWidth = (Layout.contentWidth - CGFloat(barCount - 1) * gap) / CGFloat(barCount)
        let barsBottom = Layout.rhythmBarsTop + Layout.rhythmBarsHeight
        for (index, seconds) in model.hourlyTotals.enumerated() {
            let fraction = maxValue > 0 ? CGFloat(seconds) / CGFloat(maxValue) : 0
            let height = max(3, Layout.rhythmBarsHeight * fraction)
            let rect = CGRect(
                x: Layout.horizontalInset + CGFloat(index) * (barWidth + gap),
                y: barsBottom - height,
                width: max(1, barWidth),
                height: height
            )
            style.track.setFill()
            UIBezierPath(roundedRect: rect, cornerRadius: 3).fill()
        }
    }

    private static func drawTopShows(_ shows: [ListeningSummaryTopShow], style: CardStyle) {
        drawText(
            "TOP SHOWS",
            in: CGRect(
                x: Layout.horizontalInset, y: Layout.showsHeaderTop,
                width: Layout.contentWidth, height: Layout.showsHeaderHeight
            ),
            font: UIFont.systemFont(ofSize: 22, weight: .semibold),
            color: style.secondaryText
        )

        guard !shows.isEmpty else {
            drawText(
                "Play an episode to see your top shows.",
                in: CGRect(
                    x: Layout.horizontalInset,
                    y: Layout.showsTop + (Layout.showRowHeight - 44) / 2,
                    width: Layout.contentWidth,
                    height: 44
                ),
                font: UIFont.systemFont(ofSize: 28, weight: .regular),
                color: style.secondaryText
            )
            return
        }

        let maxSeconds = max(1, shows.map(\.seconds).max() ?? 1)
        for (index, show) in shows.enumerated() {
            let rowY = Layout.showsTop
                + CGFloat(index) * (Layout.showRowHeight + Layout.showRowGap)
            let artworkRect = CGRect(
                x: Layout.horizontalInset,
                y: rowY + (Layout.showRowHeight - Layout.artworkSide) / 2,
                width: Layout.artworkSide,
                height: Layout.artworkSide
            )
            drawArtwork(show, in: artworkRect, style: style)

            let textX = artworkRect.maxX + 24
            let rightEdge = Layout.horizontalInset + Layout.contentWidth
            let hoursWidth: CGFloat = 160
            let titleWidth = max(0, rightEdge - textX - hoursWidth - 16)
            drawText(
                show.title,
                in: CGRect(x: textX, y: rowY + 34, width: titleWidth, height: 46),
                font: UIFont.systemFont(ofSize: 34, weight: .semibold),
                color: style.primaryText
            )
            drawText(
                show.hoursText,
                in: CGRect(
                    x: rightEdge - hoursWidth, y: rowY + 38,
                    width: hoursWidth, height: 38
                ),
                font: UIFont.systemFont(ofSize: 26, weight: .medium),
                color: style.secondaryText,
                alignment: .right
            )

            let trackRect = CGRect(x: textX, y: rowY + 94, width: rightEdge - textX, height: 10)
            style.track.setFill()
            UIBezierPath(roundedRect: trackRect, cornerRadius: 5).fill()
            let fraction = min(1, max(0, CGFloat(show.seconds) / CGFloat(maxSeconds)))
            let fillWidth = max(fraction > 0 ? 10 : 0, trackRect.width * fraction)
            if fillWidth > 0 {
                let fillRect = CGRect(
                    x: trackRect.minX, y: trackRect.minY,
                    width: fillWidth, height: trackRect.height
                )
                style.accent.setFill()
                UIBezierPath(roundedRect: fillRect, cornerRadius: 5).fill()
            }
        }
    }

    private static func drawArtwork(
        _ show: ListeningSummaryTopShow,
        in rect: CGRect,
        style: CardStyle
    ) {
        let path = UIBezierPath(roundedRect: rect, cornerRadius: Layout.artworkCorner)
        if let raw = show.artwork {
            let image = QuoteShareArtworkLoader.downsample(
                image: raw, maxPixelSize: maximumArtworkPixelSize
            )
            if let context = UIGraphicsGetCurrentContext(),
               image.size.width > 0, image.size.height > 0 {
                context.saveGState()
                path.addClip()
                let scale = max(rect.width / image.size.width, rect.height / image.size.height)
                let size = CGSize(
                    width: image.size.width * scale,
                    height: image.size.height * scale
                )
                let drawRect = CGRect(
                    x: rect.midX - size.width / 2,
                    y: rect.midY - size.height / 2,
                    width: size.width,
                    height: size.height
                )
                image.draw(in: drawRect)
                context.restoreGState()
                return
            }
        }
        style.placeholder.setFill()
        path.fill()
        let initial = show.title
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .first
            .map { String($0).localizedUppercase } ?? "A"
        let attr = NSAttributedString(string: initial, attributes: [
            .font: UIFont.systemFont(ofSize: 44, weight: .bold),
            .foregroundColor: style.primaryText.withAlphaComponent(0.78),
        ])
        let size = attr.size()
        attr.draw(at: CGPoint(
            x: rect.midX - size.width / 2,
            y: rect.midY - size.height / 2
        ))
    }

    private static func drawFooter(style: CardStyle) {
        let divider = CGRect(
            x: Layout.horizontalInset,
            y: Layout.footerDividerY,
            width: Layout.contentWidth,
            height: 2
        )
        style.divider.setFill()
        UIBezierPath(roundedRect: divider, cornerRadius: 1).fill()

        let qrRect = CGRect(
            x: ListeningSummaryShareCardRenderer.pixelWidth - Layout.horizontalInset - Layout.footerQRSize,
            y: Layout.footerTop,
            width: Layout.footerQRSize,
            height: Layout.footerQRSize
        )
        let payload = SharePrivacyFilter.fallbackURL.absoluteString
        if let qrImage = QuoteShareQRCode.image(payload: payload, side: Layout.footerQRSize) {
            qrImage.draw(in: qrRect)
        } else {
            UIColor.white.setFill()
            UIBezierPath(roundedRect: qrRect, cornerRadius: 18).fill()
        }

        let leftX = Layout.horizontalInset
        let leftWidth = qrRect.minX - 32 - leftX
        let markRect = CGRect(
            x: leftX,
            y: Layout.footerTop + 34,
            width: Layout.footerBrandHeight,
            height: Layout.footerBrandHeight
        )
        style.accent.setFill()
        UIBezierPath(roundedRect: markRect, cornerRadius: 12).fill()
        let triangle = UIBezierPath()
        triangle.move(to: CGPoint(x: markRect.minX + 17, y: markRect.minY + 11))
        triangle.addLine(to: CGPoint(x: markRect.minX + 17, y: markRect.maxY - 11))
        triangle.addLine(to: CGPoint(x: markRect.maxX - 13, y: markRect.midY))
        triangle.close()
        style.backgroundBottom.setFill()
        triangle.fill()

        let brandFont = UIFont.systemFont(ofSize: 36, weight: .bold)
        drawText(
            "Anycast",
            in: CGRect(
                x: markRect.maxX + 14,
                y: markRect.minY + (Layout.footerBrandHeight - 42) / 2,
                width: max(0, leftWidth - markRect.width - 14),
                height: 42
            ),
            font: brandFont,
            color: style.primaryText
        )

        drawText(
            "Listening summary",
            in: CGRect(
                x: leftX,
                y: Layout.footerTop + 102,
                width: leftWidth,
                height: 38
            ),
            font: UIFont.systemFont(ofSize: 28, weight: .semibold),
            color: style.primaryText
        )
        drawText(
            "anycast.website",
            in: CGRect(
                x: leftX,
                y: Layout.footerTop + 146,
                width: leftWidth,
                height: 32
            ),
            font: UIFont.systemFont(ofSize: 24, weight: .medium),
            color: style.secondaryText
        )
    }
}
