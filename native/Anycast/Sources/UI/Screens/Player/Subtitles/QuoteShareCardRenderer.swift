import AnycastKit
import CoreImage
import ImageIO
import UIKit

/// Bounded artwork loading: every decode is downsampled to at most 512 px on
/// its longest side via ImageIO so a full-resolution cover never sits in
/// memory during card rendering.
nonisolated enum QuoteShareArtworkLoader {
    static let maxPixelSize: CGFloat = 512
    /// Hard byte ceiling for a remote artwork download. The response is
    /// written to a temporary file and size-checked before ImageIO decodes a
    /// bounded thumbnail, so a huge or hostile image cannot buffer into app
    /// memory.
    static let maximumDownloadBytes: Int = 10 * 1024 * 1024

    static func downsample(data: Data, maxPixelSize: CGFloat = 512) -> UIImage? {
        guard !data.isEmpty else { return nil }
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage, scale: 1, orientation: .up)
    }

    static func downsample(image: UIImage, maxPixelSize: CGFloat = 512) -> UIImage {
        let pixelWidth = image.size.width * image.scale
        let pixelHeight = image.size.height * image.scale
        let longest = max(pixelWidth, pixelHeight)
        guard longest > maxPixelSize, longest > 0 else { return image }
        let ratio = maxPixelSize / longest
        let target = CGSize(
            width: max(1, (pixelWidth * ratio).rounded(.down)),
            height: max(1, (pixelHeight * ratio).rounded(.down))
        )
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = false
        return UIGraphicsImageRenderer(size: target, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: target))
        }
    }

    /// ImageIO thumbnail path for a file-backed download, capped at 512 px.
    static func downsample(fileURL: URL, maxPixelSize: CGFloat = 512) -> UIImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(
            fileURL as CFURL, sourceOptions as CFDictionary
        ) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage, scale: 1, orientation: .up)
    }

    /// Fetches and downsamples an artwork URL. Only http(s) URLs are loaded;
    /// the response streams into a temporary file through a bounded data
    /// delegate, cancelling and deleting the partial file as soon as the
    /// declared length or cumulative bytes exceed `maxBytes`. The completed
    /// file is decoded through ImageIO's bounded thumbnail path. Any failure
    /// returns nil so the renderer falls back to a monogram.
    static func load(
        urlString: String?,
        session: URLSession = .shared,
        maxBytes: Int = maximumDownloadBytes,
        temporaryDirectory: URL = FileManager.default.temporaryDirectory
    ) async -> UIImage? {
        guard maxBytes > 0,
              let raw = urlString?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        let downloader = QuoteShareArtworkDownloader(
            maxBytes: maxBytes,
            temporaryDirectory: temporaryDirectory,
            configuration: session.configuration
        )
        let fileURL: URL
        do {
            fileURL = try await downloader.download(request)
        } catch {
            return nil
        }
        defer { try? FileManager.default.removeItem(at: fileURL) }
        return downsample(fileURL: fileURL, maxPixelSize: maxPixelSize)
    }
}

/// Streaming file-backed download that enforces a strict byte ceiling while
/// data arrives, cancelling the task and removing its partial file
/// immediately on overflow or failure.
nonisolated final class QuoteShareArtworkDownloader: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private struct ByteLimitExceeded: Error {}
    private struct InvalidResponse: Error {}

    private let maxBytes: Int
    private let fileURL: URL
    private let configuration: URLSessionConfiguration
    private let io = DispatchQueue(label: "anycast.quote-share.artwork-download")

    private var writer: FileHandle?
    private var transfer: URLSessionDataTask?
    private var session: URLSession?
    private var continuation: CheckedContinuation<URL, Error>?
    private var receivedBytes: Int64 = 0
    private var finished = false
    private var cancelRequested = false

    init(
        maxBytes: Int,
        temporaryDirectory: URL,
        configuration: URLSessionConfiguration
    ) {
        self.maxBytes = maxBytes
        let directory = FileManager.default.fileExists(atPath: temporaryDirectory.path)
            ? temporaryDirectory
            : FileManager.default.temporaryDirectory
        self.fileURL = directory.appendingPathComponent(
            "quote-share-artwork-\(UUID().uuidString).tmp"
        )
        self.configuration = configuration
    }

    func download(_ request: URLRequest) async throws -> URL {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                io.async {
                    self.begin(request: request, continuation: continuation)
                }
            }
        } onCancel: {
            io.async {
                self.cancelFromTask()
            }
        }
    }

    private func begin(
        request: URLRequest,
        continuation: CheckedContinuation<URL, Error>
    ) {
        self.continuation = continuation
        if cancelRequested {
            fail(CancellationError())
            return
        }
        guard FileManager.default.createFile(atPath: fileURL.path, contents: nil) else {
            fail(InvalidResponse())
            return
        }
        do {
            writer = try FileHandle(forWritingTo: fileURL)
        } catch {
            fail(error)
            return
        }
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.underlyingQueue = io
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
        let task = session.dataTask(with: request)
        self.session = session
        transfer = task
        task.resume()
        session.finishTasksAndInvalidate()
    }

    private func cancelFromTask() {
        if continuation == nil && !finished {
            cancelRequested = true
        } else {
            fail(CancellationError())
        }
    }

    private func fail(_ error: Error) {
        guard !finished else { return }
        finished = true
        transfer?.cancel()
        transfer = nil
        try? writer?.close()
        writer = nil
        try? FileManager.default.removeItem(at: fileURL)
        session = nil
        let continuation = self.continuation
        self.continuation = nil
        continuation?.resume(throwing: error)
    }

    private func succeed() {
        guard !finished else { return }
        finished = true
        do {
            try writer?.close()
        } catch {
            writer = nil
            session = nil
            try? FileManager.default.removeItem(at: fileURL)
            let continuation = self.continuation
            self.continuation = nil
            continuation?.resume(throwing: error)
            return
        }
        writer = nil
        transfer = nil
        session = nil
        let url = fileURL
        let continuation = self.continuation
        self.continuation = nil
        continuation?.resume(returning: url)
    }

    // MARK: - URLSessionDataDelegate

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard !finished else {
            completionHandler(.cancel)
            return
        }
        guard let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode)
        else {
            completionHandler(.cancel)
            fail(InvalidResponse())
            return
        }
        if http.expectedContentLength > Int64(maxBytes) {
            completionHandler(.cancel)
            fail(ByteLimitExceeded())
            return
        }
        completionHandler(.allow)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive data: Data
    ) {
        guard !finished, let writer else { return }
        let nextTotal = receivedBytes + Int64(data.count)
        if nextTotal > Int64(maxBytes) {
            fail(ByteLimitExceeded())
            return
        }
        do {
            try writer.write(contentsOf: data)
            receivedBytes = nextTotal
        } catch {
            fail(error)
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard !finished else { return }
        if let error {
            fail(error)
            return
        }
        if let http = task.response as? HTTPURLResponse,
           !(200...299).contains(http.statusCode) {
            fail(InvalidResponse())
            return
        }
        succeed()
    }
}

/// The result of rendering one quote card: the exact `1080px` physical-width
/// image plus whether text had to be trimmed to stay under the height cap.
struct QuoteShareCardRenderResult {
    let image: UIImage
    let wasTruncated: Bool
    /// Visible body text after layout, including the trailing ellipsis when
    /// the passage was trimmed to fit.
    let renderedBodyText: String
}

/// Layout measurements used to verify the height-budget boundary without
/// conflating trailing note padding with omitted text.
struct QuoteShareCardLayoutProbe {
    let naturalBodyHeight: CGFloat
    let paddedNaturalBodyHeight: CGFloat
    let maxBodyHeight: CGFloat
    let wasTruncated: Bool
    let renderedBodyText: String
}

/// Off-screen quote card renderer. Every card is exactly `1080px` wide in
/// physical pixels (`scale = 1` on a 1080pt canvas), at least `1350px` tall
/// (4:5 floor), and never taller than `2400px`; oversized text truncates
/// cleanly with an ellipsis and reports `wasTruncated = true`.
enum QuoteShareCardRenderer {
    static let pixelWidth: CGFloat = 1080
    static let minimumPixelHeight: CGFloat = 1350
    static let maximumPixelHeight: CGFloat = 2400
    static let maximumArtworkPixelSize: CGFloat = QuoteShareArtworkLoader.maxPixelSize
    static let quietZoneModules: Int = 4

    private enum Layout {
        static let horizontalInset: CGFloat = 72
        static let topInset: CGFloat = 64
        static let bottomInset: CGFloat = 64
        static let blockGap: CGFloat = 44
        static let contentWidth = pixelWidth - 2 * horizontalInset // 936
        static let artworkSide: CGFloat = 168
        static let artworkCorner: CGFloat = 28
        static let artworkGap: CGFloat = 32
        static let showTitleHeight: CGFloat = 30
        static let episodeLineHeight: CGFloat = 40
        static let episodeMaxLines = 2
        static let badgeHeight: CGFloat = 42
        static let footerQRSize: CGFloat = 216
        static let noteInset: CGFloat = 24
        static let noteTopPadding: CGFloat = 20
        static let noteBottomPadding: CGFloat = 20
        static let quoteOriginalSize: CGFloat = 46
        static let quoteTranslationSize: CGFloat = 34
        static let noteLabelSize: CGFloat = 22
        static let noteBodySize: CGFloat = 30
    }

    // MARK: - Public entry point

    private struct PreparedCard {
        let style: CardStyle
        let header: HeaderLayout
        let naturalBody: BodyLayout
        let maxBodyHeight: CGFloat
        let finalHeight: CGFloat
        let bodyLayout: BodyLayout
        let willTruncate: Bool
        let wasTruncated: Bool
    }

    private static func prepare(_ model: QuoteShareCardModel) -> PreparedCard {
        let style = style(for: model)
        let header = measureHeader(model: model, style: style)
        let footerHeight = Layout.footerQRSize
        let fixedHeight = Layout.topInset + header.height
            + Layout.blockGap + Layout.blockGap
            + footerHeight + Layout.bottomInset
        let maxBodyHeight = max(0, maximumPixelHeight - fixedHeight)

        let entries = makeEntries(model: model)
        let naturalBody = layoutEntries(
            entries, width: Layout.contentWidth, maxHeight: nil, style: style
        )
        let willTruncate = naturalBody.height > maxBodyHeight + 0.5

        let finalHeight: CGFloat
        let bodyLayout: BodyLayout
        if willTruncate {
            finalHeight = maximumPixelHeight
            bodyLayout = layoutEntries(
                entries, width: Layout.contentWidth, maxHeight: maxBodyHeight, style: style
            )
        } else {
            finalHeight = min(
                maximumPixelHeight,
                max(minimumPixelHeight, fixedHeight + naturalBody.height)
            )
            bodyLayout = naturalBody
        }
        // The flag reflects actual omitted text (an entry trimmed/ellipsized),
        // never trailing layout padding alone.
        let wasTruncated = bodyLayout.truncated
        return PreparedCard(
            style: style,
            header: header,
            naturalBody: naturalBody,
            maxBodyHeight: maxBodyHeight,
            finalHeight: finalHeight,
            bodyLayout: bodyLayout,
            willTruncate: willTruncate,
            wasTruncated: wasTruncated
        )
    }

    static func layoutProbe(for model: QuoteShareCardModel) -> QuoteShareCardLayoutProbe {
        let prepared = prepare(model)
        let notePadding = (model.includeNote && model.trimmedNote != nil)
            ? Layout.noteBottomPadding
            : 0
        let rendered = prepared.bodyLayout.entries.map(\.text.string).joined(separator: "\n")
        return QuoteShareCardLayoutProbe(
            naturalBodyHeight: prepared.naturalBody.height,
            paddedNaturalBodyHeight: prepared.naturalBody.height + notePadding,
            maxBodyHeight: prepared.maxBodyHeight,
            wasTruncated: prepared.wasTruncated,
            renderedBodyText: rendered
        )
    }

    static func render(_ model: QuoteShareCardModel) -> QuoteShareCardRenderResult {
        let prepared = prepare(model)
        let style = prepared.style
        let header = prepared.header
        let bodyLayout = prepared.bodyLayout
        let finalHeight = prepared.finalHeight
        let wasTruncated = prepared.wasTruncated
        let renderedBodyText = bodyLayout.entries.map(\.text.string).joined(separator: "\n")

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        format.preferredRange = .standard
        let canvasSize = CGSize(width: pixelWidth, height: finalHeight)
        let image = UIGraphicsImageRenderer(size: canvasSize, format: format).image { context in
            let cg = context.cgContext
            drawBackground(style: style, size: canvasSize, in: cg)
            drawHeader(header, model: model, style: style)
            drawBody(
                bodyLayout,
                top: Layout.topInset + header.height + Layout.blockGap,
                style: style
            )
            drawFooter(
                model: model,
                style: style,
                footerTop: finalHeight - Layout.bottomInset - Layout.footerQRSize
            )
        }
        return QuoteShareCardRenderResult(
            image: image,
            wasTruncated: wasTruncated,
            renderedBodyText: renderedBodyText
        )
    }

    // MARK: - Style

    private struct CardStyle {
        let backgroundTop: UIColor
        let backgroundBottom: UIColor
        let primaryText: UIColor
        let secondaryText: UIColor
        let accent: UIColor
        let badgeBackground: UIColor
        let badgeText: UIColor
        let noteBackground: UIColor
        let artworkPlaceholder: UIColor
    }

    private static func style(for model: QuoteShareCardModel) -> CardStyle {
        switch model.template {
        case .cover:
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
            return CardStyle(
                backgroundTop: top,
                backgroundBottom: bottom,
                primaryText: UIColor(white: 0.96, alpha: 1), // preflight:allow fixed export card palette
                secondaryText: UIColor(white: 0.95, alpha: 0.72), // preflight:allow fixed export card palette
                accent: UIColor(red: 0.86, green: 0.70, blue: 0.40, alpha: 1), // preflight:allow fixed export card palette
                badgeBackground: UIColor(white: 1, alpha: 0.14), // preflight:allow fixed export card palette
                badgeText: UIColor(white: 0.96, alpha: 1), // preflight:allow fixed export card palette
                noteBackground: UIColor(white: 1, alpha: 0.10), // preflight:allow fixed export card palette
                artworkPlaceholder: UIColor(white: 1, alpha: 0.10) // preflight:allow fixed export card palette
            )
        case .paper:
            return CardStyle(
                backgroundTop: color(hex: 0xF6F2EA),
                backgroundBottom: color(hex: 0xEFE9DC),
                primaryText: color(hex: 0x1E1B16),
                secondaryText: color(hex: 0x6E6558),
                accent: color(hex: 0x9B6A25),
                badgeBackground: color(hex: 0xE8DFCF),
                badgeText: color(hex: 0x6F4B18),
                noteBackground: color(hex: 0xEAE2D2),
                artworkPlaceholder: color(hex: 0xDDD2BE)
            )
        case .ink:
            return CardStyle(
                backgroundTop: color(hex: 0x171614),
                backgroundBottom: color(hex: 0x0C0C0B),
                primaryText: color(hex: 0xF2F0E9),
                secondaryText: color(hex: 0x9E9A92),
                accent: color(hex: 0xD0A85A),
                badgeBackground: color(hex: 0x262521),
                badgeText: color(hex: 0xE7D5AE),
                noteBackground: color(hex: 0x1C1B18),
                artworkPlaceholder: color(hex: 0x262521)
            )
        }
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

    // MARK: - Fonts and attributed text

    private static func quoteFont(_ size: CGFloat, weight: UIFont.Weight) -> UIFont {
        UIFont.systemFont(ofSize: size, weight: weight)
    }

    private static func attributedText(
        _ text: String,
        font: UIFont,
        color: UIColor,
        lineSpacing: CGFloat,
        lineBreakMode: NSLineBreakMode = .byWordWrapping,
        alignment: NSTextAlignment = .left
    ) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        paragraph.lineBreakMode = lineBreakMode
        paragraph.alignment = alignment
        return NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: paragraph,
        ])
    }

    private static func textHeight(_ text: NSAttributedString, width: CGFloat) -> CGFloat {
        guard !text.string.isEmpty, width > 0 else { return 0 }
        let rect = text.boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            context: nil
        )
        return ceil(rect.height)
    }

    // MARK: - Header

    private struct HeaderLayout {
        let height: CGFloat
        let columnHeight: CGFloat
        let showTitle: NSAttributedString
        let episodeTitle: NSAttributedString
        let episodeHeight: CGFloat
        let timestamp: NSAttributedString?
        let timestampWidth: CGFloat
    }

    private static func measureHeader(
        model: QuoteShareCardModel,
        style: CardStyle
    ) -> HeaderLayout {
        let showRaw = model.showTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let show = showRaw.isEmpty ? "Podcast" : showRaw
        let showTitle = attributedText(
            show,
            font: UIFont.systemFont(ofSize: 24, weight: .semibold),
            color: style.secondaryText,
            lineSpacing: 0,
            lineBreakMode: .byTruncatingTail
        )
        let showHeight = Layout.showTitleHeight

        let episodeRaw = model.episodeTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let episode = episodeRaw.isEmpty ? "Untitled episode" : episodeRaw
        let episodeTitle = attributedText(
            episode,
            font: UIFont.systemFont(ofSize: 34, weight: .semibold),
            color: style.primaryText,
            lineSpacing: 4,
            lineBreakMode: .byTruncatingTail
        )
        let columnWidth = Layout.contentWidth - Layout.artworkSide - Layout.artworkGap
        let naturalEpisodeHeight = textHeight(episodeTitle, width: columnWidth)
        let maxEpisodeHeight = Layout.episodeLineHeight * CGFloat(Layout.episodeMaxLines)
        let episodeHeight = min(naturalEpisodeHeight, maxEpisodeHeight)

        var timestamp: NSAttributedString?
        var timestampWidth: CGFloat = 0
        if let badge = model.timestampBadgeText {
            let attr = attributedText(
                badge,
                font: UIFont.monospacedDigitSystemFont(ofSize: 24, weight: .semibold),
                color: style.badgeText,
                lineSpacing: 0,
                lineBreakMode: .byClipping
            )
            timestamp = attr
            let textWidth = ceil(attr.size().width)
            timestampWidth = min(columnWidth, textWidth + 36)
        }

        var columnHeight = showHeight + 8 + episodeHeight
        if timestamp != nil {
            columnHeight += 14 + Layout.badgeHeight
        }
        let headerHeight = max(Layout.artworkSide, columnHeight)
        return HeaderLayout(
            height: headerHeight,
            columnHeight: columnHeight,
            showTitle: showTitle,
            episodeTitle: episodeTitle,
            episodeHeight: episodeHeight,
            timestamp: timestamp,
            timestampWidth: timestampWidth
        )
    }

    private static func drawHeader(
        _ header: HeaderLayout,
        model: QuoteShareCardModel,
        style: CardStyle
    ) {
        let artworkRect = CGRect(
            x: Layout.horizontalInset,
            y: Layout.topInset,
            width: Layout.artworkSide,
            height: Layout.artworkSide
        )
        drawArtwork(
            model.artwork,
            title: model.showTitle,
            in: artworkRect,
            style: style,
            template: model.template
        )

        let columnX = Layout.horizontalInset + Layout.artworkSide + Layout.artworkGap
        let columnWidth = Layout.contentWidth - Layout.artworkSide - Layout.artworkGap
        var y = Layout.topInset + max(0, (header.height - header.columnHeight) / 2)

        let showRect = CGRect(
            x: columnX,
            y: y,
            width: columnWidth,
            height: Layout.showTitleHeight
        )
        header.showTitle.draw(
            with: showRect,
            options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine],
            context: nil
        )
        y += Layout.showTitleHeight + 8

        let episodeRect = CGRect(
            x: columnX,
            y: y,
            width: columnWidth,
            height: max(header.episodeHeight, Layout.episodeLineHeight)
        )
        header.episodeTitle.draw(
            with: episodeRect,
            options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine],
            context: nil
        )
        y += header.episodeHeight

        if let timestamp = header.timestamp {
            y += 14
            let badgeRect = CGRect(
                x: columnX,
                y: y,
                width: max(header.timestampWidth, 64),
                height: Layout.badgeHeight
            )
            style.badgeBackground.setFill()
            UIBezierPath(
                roundedRect: badgeRect,
                cornerRadius: Layout.badgeHeight / 2
            ).fill()
            let textHeight = ceil(timestamp.size().height)
            let textRect = CGRect(
                x: badgeRect.minX + 18,
                y: badgeRect.midY - textHeight / 2,
                width: badgeRect.width - 36,
                height: textHeight
            )
            timestamp.draw(
                with: textRect,
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                context: nil
            )
        }
    }

    private static func drawArtwork(
        _ rawImage: UIImage?,
        title: String,
        in rect: CGRect,
        style: CardStyle,
        template: QuoteShareCardTemplate
    ) {
        let path = UIBezierPath(roundedRect: rect, cornerRadius: Layout.artworkCorner)
        if let rawImage {
            let downsampled = QuoteShareArtworkLoader.downsample(
                image: rawImage, maxPixelSize: maximumArtworkPixelSize
            )
            guard let context = UIGraphicsGetCurrentContext() else { return }
            context.saveGState()
            path.addClip()
            let imageSize = downsampled.size
            guard imageSize.width > 0, imageSize.height > 0 else {
                context.restoreGState()
                return
            }
            let scale = max(rect.width / imageSize.width, rect.height / imageSize.height)
            let drawSize = CGSize(width: imageSize.width * scale, height: imageSize.height * scale)
            let drawRect = CGRect(
                x: rect.midX - drawSize.width / 2,
                y: rect.midY - drawSize.height / 2,
                width: drawSize.width,
                height: drawSize.height
            )
            downsampled.draw(in: drawRect)
            context.restoreGState()
        } else {
            style.artworkPlaceholder.setFill()
            path.fill()
            let initial = title
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .first
                .map { String($0).localizedUppercase } ?? "A"
            let font = UIFont.systemFont(ofSize: 76, weight: .bold)
            let attr = NSAttributedString(string: initial, attributes: [
                .font: font,
                .foregroundColor: style.primaryText.withAlphaComponent(0.78),
            ])
            let size = attr.size()
            attr.draw(at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
        }
    }

    // MARK: - Body layout and truncation

    private enum EntryKind {
        case quoteOriginal
        case quoteTranslation
        case noteLabel
        case noteBody
    }

    private struct StyledEntry {
        let kind: EntryKind
        let text: String
        let spacingBefore: CGFloat
        let spacingAfter: CGFloat
    }

    private struct PlacedEntry {
        let entry: StyledEntry
        let text: NSAttributedString
        let rect: CGRect
    }

    private struct BodyLayout {
        let entries: [PlacedEntry]
        let height: CGFloat
        let truncated: Bool
    }

    private static func makeEntries(model: QuoteShareCardModel) -> [StyledEntry] {
        var entries: [StyledEntry] = []
        var previousQuoteKind: QuoteShareDisplayEntry.Kind?
        for display in model.displayEntries() {
            let kind: EntryKind
            let spacingBefore: CGFloat
            switch display.kind {
            case .original:
                kind = .quoteOriginal
                if previousQuoteKind == .translation {
                    spacingBefore = 30
                } else if previousQuoteKind != nil {
                    spacingBefore = 22
                } else {
                    spacingBefore = 0
                }
            case .translation:
                kind = .quoteTranslation
                spacingBefore = previousQuoteKind == nil ? 0 : 10
            case .translationPrimary:
                kind = .quoteOriginal
                if previousQuoteKind == .translation {
                    spacingBefore = 30
                } else if previousQuoteKind != nil {
                    spacingBefore = 22
                } else {
                    spacingBefore = 0
                }
            }
            entries.append(StyledEntry(
                kind: kind,
                text: display.text,
                spacingBefore: spacingBefore,
                spacingAfter: 0
            ))
            previousQuoteKind = display.kind
        }

        if model.includeNote, let note = model.trimmedNote {
            let hasQuote = !entries.isEmpty
            entries.append(StyledEntry(
                kind: .noteLabel,
                text: "Note",
                spacingBefore: hasQuote ? 44 : 0,
                spacingAfter: 0
            ))
            entries.append(StyledEntry(
                kind: .noteBody,
                text: note,
                spacingBefore: 10,
                spacingAfter: Layout.noteBottomPadding
            ))
        }
        return entries
    }

    private static func attributed(for entry: StyledEntry, style: CardStyle) -> NSAttributedString {
        switch entry.kind {
        case .quoteOriginal:
            return attributedText(
                entry.text,
                font: quoteFont(Layout.quoteOriginalSize, weight: .semibold),
                color: style.primaryText,
                lineSpacing: 10
            )
        case .quoteTranslation:
            return attributedText(
                entry.text,
                font: quoteFont(Layout.quoteTranslationSize, weight: .regular),
                color: style.secondaryText,
                lineSpacing: 6
            )
        case .noteLabel:
            return attributedText(
                entry.text,
                font: UIFont.systemFont(ofSize: Layout.noteLabelSize, weight: .semibold),
                color: style.accent,
                lineSpacing: 0
            )
        case .noteBody:
            return attributedText(
                entry.text,
                font: UIFont.systemFont(ofSize: Layout.noteBodySize, weight: .regular),
                color: style.primaryText.withAlphaComponent(0.88),
                lineSpacing: 6
            )
        }
    }

    private static func layoutEntries(
        _ entries: [StyledEntry],
        width: CGFloat,
        maxHeight: CGFloat?,
        style: CardStyle
    ) -> BodyLayout {
        guard !entries.isEmpty else {
            return BodyLayout(entries: [], height: 0, truncated: false)
        }

        guard let maxHeight else {
            var y: CGFloat = 0
            var placed: [PlacedEntry] = []
            for (index, entry) in entries.enumerated() {
                if index > 0 { y += entry.spacingBefore }
                let attr = attributed(for: entry, style: style)
                let height = textHeight(attr, width: width)
                placed.append(PlacedEntry(
                    entry: entry,
                    text: attr,
                    rect: CGRect(x: 0, y: y, width: width, height: height)
                ))
                y += height
                if index < entries.count - 1, entry.spacingAfter > 0 {
                    y += entry.spacingAfter
                }
            }
            return BodyLayout(entries: placed, height: y, truncated: false)
        }

        var y: CGFloat = 0
        var placed: [PlacedEntry] = []
        var truncated = false
        for (index, entry) in entries.enumerated() {
            if index > 0 { y += entry.spacingBefore }
            let attr = attributed(for: entry, style: style)
            let fullHeight = textHeight(attr, width: width)
            let remaining = maxHeight - y
            if fullHeight <= remaining + 0.5 {
                placed.append(PlacedEntry(
                    entry: entry,
                    text: attr,
                    rect: CGRect(x: 0, y: y, width: width, height: fullHeight)
                ))
                y += fullHeight
                if index < entries.count - 1, entry.spacingAfter > 0 {
                    y += entry.spacingAfter
                }
                continue
            }

            truncated = true
            if remaining > 0,
               let fitted = truncatedText(entry: entry, width: width, maxHeight: remaining, style: style) {
                let fittedHeight = textHeight(fitted, width: width)
                placed.append(PlacedEntry(
                    entry: entry,
                    text: fitted,
                    rect: CGRect(x: 0, y: y, width: width, height: fittedHeight)
                ))
                y += fittedHeight
            } else if let last = placed.last,
                      let updated = appendEllipsisToLast(last, width: width, style: style) {
                placed[placed.count - 1] = updated
            } else {
                let ellipsisEntry = StyledEntry(
                    kind: .quoteOriginal,
                    text: "…",
                    spacingBefore: 0,
                    spacingAfter: 0
                )
                let attr = attributed(for: ellipsisEntry, style: style)
                let height = textHeight(attr, width: width)
                if height > 0, height <= maxHeight - y {
                    placed.append(PlacedEntry(
                        entry: ellipsisEntry,
                        text: attr,
                        rect: CGRect(x: 0, y: y, width: width, height: height)
                    ))
                    y += height
                }
            }
            break
        }
        return BodyLayout(entries: placed, height: y, truncated: truncated)
    }

    private static func trimmedPrefix(_ text: String, count: Int) -> String {
        guard count > 0 else { return "" }
        var prefix = String(text.prefix(count))
        while let last = prefix.last, last.isWhitespace {
            prefix.removeLast()
        }
        return prefix
    }

    private static func truncatedText(
        entry: StyledEntry,
        width: CGFloat,
        maxHeight: CGFloat,
        style: CardStyle
    ) -> NSAttributedString? {
        let ellipsis = "…"
        let ellipsisAttr = attributedText(
            ellipsis,
            font: font(for: entry.kind),
            color: textColor(for: entry.kind, style: style),
            lineSpacing: lineSpacing(for: entry.kind)
        )
        let ellipsisHeight = textHeight(ellipsisAttr, width: width)
        guard ellipsisHeight > 0, ellipsisHeight <= maxHeight + 0.5 else { return nil }

        var low = 0
        var high = entry.text.count
        var best = ellipsis
        while low <= high {
            let mid = (low + high) / 2
            let candidate = trimmedPrefix(entry.text, count: mid) + ellipsis
            let attr = attributedText(
                candidate,
                font: font(for: entry.kind),
                color: textColor(for: entry.kind, style: style),
                lineSpacing: lineSpacing(for: entry.kind)
            )
            if textHeight(attr, width: width) <= maxHeight + 0.5 {
                best = candidate
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return attributedText(
            best,
            font: font(for: entry.kind),
            color: textColor(for: entry.kind, style: style),
            lineSpacing: lineSpacing(for: entry.kind)
        )
    }

    private static func appendEllipsisToLast(
        _ last: PlacedEntry,
        width: CGFloat,
        style: CardStyle
    ) -> PlacedEntry? {
        let ellipsis = "…"
        let limit = max(1, last.rect.height)
        var low = 0
        var high = last.entry.text.count
        var best: String?
        while low <= high {
            let mid = (low + high) / 2
            let candidate = trimmedPrefix(last.entry.text, count: mid) + ellipsis
            let attr = attributedText(
                candidate,
                font: font(for: last.entry.kind),
                color: textColor(for: last.entry.kind, style: style),
                lineSpacing: lineSpacing(for: last.entry.kind)
            )
            if textHeight(attr, width: width) <= limit + 0.5 {
                best = candidate
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        guard let best else { return nil }
        let attr = attributedText(
            best,
            font: font(for: last.entry.kind),
            color: textColor(for: last.entry.kind, style: style),
            lineSpacing: lineSpacing(for: last.entry.kind)
        )
        return PlacedEntry(entry: last.entry, text: attr, rect: last.rect)
    }

    private static func font(for kind: EntryKind) -> UIFont {
        switch kind {
        case .quoteOriginal:
            return quoteFont(Layout.quoteOriginalSize, weight: .semibold)
        case .quoteTranslation:
            return quoteFont(Layout.quoteTranslationSize, weight: .regular)
        case .noteLabel:
            return UIFont.systemFont(ofSize: Layout.noteLabelSize, weight: .semibold)
        case .noteBody:
            return UIFont.systemFont(ofSize: Layout.noteBodySize, weight: .regular)
        }
    }

    private static func textColor(for kind: EntryKind, style: CardStyle) -> UIColor {
        switch kind {
        case .quoteOriginal:
            return style.primaryText
        case .quoteTranslation:
            return style.secondaryText
        case .noteLabel:
            return style.accent
        case .noteBody:
            return style.primaryText.withAlphaComponent(0.88)
        }
    }

    private static func lineSpacing(for kind: EntryKind) -> CGFloat {
        switch kind {
        case .quoteOriginal: return 10
        case .quoteTranslation: return 6
        case .noteLabel: return 0
        case .noteBody: return 6
        }
    }

    private static func drawBody(_ layout: BodyLayout, top: CGFloat, style: CardStyle) {
        let noteEntries = layout.entries.filter {
            $0.entry.kind == .noteLabel || $0.entry.kind == .noteBody
        }
        if let first = noteEntries.first, let last = noteEntries.last {
            let minY = noteEntries.map(\.rect.minY).min() ?? first.rect.minY
            let maxY = noteEntries.map(\.rect.maxY).max() ?? last.rect.maxY
            let backgroundRect = CGRect(
                x: Layout.horizontalInset - Layout.noteInset,
                y: top + minY - Layout.noteTopPadding,
                width: Layout.contentWidth + 2 * Layout.noteInset,
                height: (maxY - minY) + Layout.noteTopPadding + Layout.noteBottomPadding
            )
            style.noteBackground.setFill()
            UIBezierPath(roundedRect: backgroundRect, cornerRadius: 20).fill()
        }
        for placed in layout.entries {
            let rect = placed.rect.offsetBy(dx: Layout.horizontalInset, dy: top)
            placed.text.draw(
                with: rect,
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                context: nil
            )
        }
    }

    // MARK: - Background and footer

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

    private static func drawFooter(
        model: QuoteShareCardModel,
        style: CardStyle,
        footerTop: CGFloat
    ) {
        let qrSize = Layout.footerQRSize
        let qrRect = CGRect(
            x: pixelWidth - Layout.horizontalInset - qrSize,
            y: footerTop,
            width: qrSize,
            height: qrSize
        )
        if let qrImage = QuoteShareQRCode.image(payload: model.qrPayload, side: qrSize) {
            qrImage.draw(in: qrRect)
        } else {
            UIColor.white.setFill()
            UIBezierPath(roundedRect: qrRect, cornerRadius: 18).fill()
        }

        let leftX = Layout.horizontalInset
        let leftWidth = qrRect.minX - 32 - leftX
        let brandHeight: CGFloat = 36
        let promptHeight: CGFloat = 36
        let linkHeight: CGFloat = 28
        let totalHeight = brandHeight + 14 + promptHeight + 8 + linkHeight
        let startY = footerTop + max(0, (qrSize - totalHeight) / 2)

        // Brand mark + wordmark.
        let markRect = CGRect(x: leftX, y: startY + 1, width: 34, height: 34)
        style.accent.setFill()
        UIBezierPath(roundedRect: markRect, cornerRadius: 10).fill()
        let triangle = UIBezierPath()
        triangle.move(to: CGPoint(x: markRect.minX + 13, y: markRect.minY + 9))
        triangle.addLine(to: CGPoint(x: markRect.minX + 13, y: markRect.maxY - 9))
        triangle.addLine(to: CGPoint(x: markRect.maxX - 10, y: markRect.midY))
        triangle.close()
        style.backgroundBottom.setFill()
        triangle.fill()

        let brand = attributedText(
            "Anycast",
            font: UIFont.systemFont(ofSize: 30, weight: .bold),
            color: style.primaryText,
            lineSpacing: 0,
            lineBreakMode: .byTruncatingTail
        )
        let brandRect = CGRect(
            x: markRect.maxX + 12,
            y: startY + (brandHeight - ceil(brand.size().height)) / 2,
            width: max(0, leftWidth - markRect.width - 12),
            height: ceil(brand.size().height)
        )
        brand.draw(with: brandRect, options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil)

        var y = startY + brandHeight + 14
        let prompt = attributedText(
            model.listenerPrompt,
            font: UIFont.systemFont(ofSize: 28, weight: .semibold),
            color: style.primaryText,
            lineSpacing: 0,
            lineBreakMode: .byTruncatingTail
        )
        prompt.draw(
            with: CGRect(x: leftX, y: y, width: leftWidth, height: promptHeight),
            options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine],
            context: nil
        )
        y += promptHeight + 8

        let link = attributedText(
            model.footerLinkText,
            font: UIFont.systemFont(ofSize: 22, weight: .medium),
            color: style.secondaryText,
            lineSpacing: 0,
            lineBreakMode: .byTruncatingTail
        )
        link.draw(
            with: CGRect(x: leftX, y: y, width: leftWidth, height: linkHeight),
            options: [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine],
            context: nil
        )
    }
}

// MARK: - QR code

/// Generates a sharp, nearest-neighbor CoreImage QR code with a >= 4-module
/// quiet zone on a high-contrast white tile.
enum QuoteShareQRCode {
    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private static let quietZoneModules = QuoteShareCardRenderer.quietZoneModules

    static func image(payload: String, side: CGFloat) -> UIImage? {
        guard side > 0,
              let data = payload.data(using: .utf8),
              !data.isEmpty,
              let filter = CIFilter(name: "CIQRCodeGenerator")
        else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let extent = output.extent.integral
        let modulesW = Int(extent.width)
        let modulesH = Int(extent.height)
        guard modulesW > 0, modulesH > 0, modulesW <= 177, modulesH <= 177 else { return nil }

        var pixels = [UInt8](repeating: 255, count: modulesW * modulesH * 4)
        pixels.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            ciContext.render(
                output,
                toBitmap: base,
                rowBytes: modulesW * 4,
                bounds: extent,
                format: .RGBA8,
                colorSpace: CGColorSpaceCreateDeviceRGB()
            )
        }

        let maxModules = max(modulesW, modulesH)
        let totalModules = maxModules + quietZoneModules * 2
        let scale = max(1, floor(side / CGFloat(totalModules)))
        let tileSide = CGFloat(totalModules) * scale
        let origin = floor((side - tileSide) / 2)
        let qrOriginX = origin + (CGFloat(totalModules - modulesW) / 2) * scale
        let qrOriginY = origin + (CGFloat(totalModules - modulesH) / 2) * scale

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(
            size: CGSize(width: side, height: side),
            format: format
        ).image { context in
            let cg = context.cgContext
            UIColor.white.setFill()
            cg.fill(CGRect(x: 0, y: 0, width: side, height: side))
            // Each module is an exact integer-aligned square: crisp, nearest-
            // neighbor output with no interpolation blurring.
            cg.setFillColor(CGColor(gray: 0, alpha: 1))
            for y in 0..<modulesH {
                for x in 0..<modulesW {
                    let idx = (y * modulesW + x) * 4
                    let red = pixels[idx]
                    let green = pixels[idx + 1]
                    let blue = pixels[idx + 2]
                    let luminance = 0.299 * Double(red) + 0.587 * Double(green) + 0.114 * Double(blue)
                    if luminance < 128 {
                        let rect = CGRect(
                            x: qrOriginX + CGFloat(x) * scale,
                            y: qrOriginY + CGFloat(y) * scale,
                            width: scale,
                            height: scale
                        )
                        cg.fill(rect)
                    }
                }
            }
        }
    }
}
