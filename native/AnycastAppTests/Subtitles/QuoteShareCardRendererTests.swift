import CoreImage
import Darwin
import Foundation
import Testing
import UIKit
import AnycastKit
@testable import Anycast

/// Requirement-derived checks for the bounded 1080px quote card renderer:
/// exact physical width, 4:5 floor and 2400px ceiling, clean truncation with
/// an ellipsis, QR decodability on all templates, missing-artwork fallback,
/// artwork decode bound, and opt-in notes.
@MainActor
struct QuoteShareCardRendererTests {

    nonisolated final class ArtworkStubProtocol: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) static var responder: (@Sendable (URLRequest) -> (Int, [String: String], Data))?

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let (status, headers, data) = Self.responder?(request) ?? (500, [:], Data())
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    nonisolated final class LocalChunkedHTTPServer: @unchecked Sendable {
        private let lock = NSLock()
        private let firstChunk: Data
        private let secondChunk: Data
        private let delay: TimeInterval
        private let listenFD: Int32
        private var clientFD: Int32 = -1
        private var active = true
        private var secondChunkSent = false
        private let acceptQueue = DispatchQueue(label: "quote-share.test.http.accept")
        private let delayQueue = DispatchQueue(label: "quote-share.test.http.delay")
        let port: UInt16

        init(firstChunk: Data, secondChunk: Data, delay: TimeInterval) throws {
            self.firstChunk = firstChunk
            self.secondChunk = secondChunk
            self.delay = delay
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            var yes: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = 0
            address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bound == 0, listen(fd, 1) == 0 else {
                Darwin.close(fd)
                throw POSIXError(.EIO)
            }
            var actual = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let named = withUnsafeMutablePointer(to: &actual) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getsockname(fd, $0, &length)
                }
            }
            guard named == 0 else {
                Darwin.close(fd)
                throw POSIXError(.EIO)
            }
            self.listenFD = fd
            self.port = UInt16(bigEndian: actual.sin_port)
        }

        func start() -> UInt16 {
            acceptQueue.async { [weak self] in self?.serve() }
            return port
        }

        var snapshot: (secondSent: Bool, active: Bool) {
            lock.lock()
            defer { lock.unlock() }
            return (secondChunkSent, active)
        }

        func stop() {
            lock.lock()
            active = false
            let accepted = clientFD
            clientFD = -1
            lock.unlock()
            if accepted >= 0 {
                shutdown(accepted, SHUT_RDWR)
                Darwin.close(accepted)
            }
            shutdown(listenFD, SHUT_RDWR)
            Darwin.close(listenFD)
        }

        private func serve() {
            let fd = accept(listenFD, nil, nil)
            guard fd >= 0 else { return }
            var noSigPipe: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            lock.lock()
            guard active else {
                lock.unlock()
                Darwin.close(fd)
                return
            }
            clientFD = fd
            lock.unlock()

            var buffer = [UInt8](repeating: 0, count: 4096)
            _ = recv(fd, &buffer, buffer.count, 0)
            let header = "HTTP/1.1 200 OK\r\nContent-Type: image/png\r\nTransfer-Encoding: chunked\r\n\r\n"
            let first = Data(header.utf8) + Self.chunkFrame(firstChunk)
            Self.sendAll(fd, first)

            DispatchQueue.global().async { [weak self] in
                var byte: UInt8 = 0
                let received = recv(fd, &byte, 1, 0)
                if received <= 0 {
                    self?.markInactive()
                }
            }

            delayQueue.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self else { return }
                self.lock.lock()
                let shouldSend = self.active
                if shouldSend { self.secondChunkSent = true }
                self.lock.unlock()
                guard shouldSend else { return }
                let tail = Self.chunkFrame(self.secondChunk) + Data("0\r\n\r\n".utf8)
                Self.sendAll(fd, tail)
                Darwin.close(fd)
                self.lock.lock()
                if self.clientFD == fd { self.clientFD = -1 }
                self.lock.unlock()
            }
        }

        private func markInactive() {
            lock.lock()
            active = false
            lock.unlock()
        }

        private static func chunkFrame(_ data: Data) -> Data {
            var frame = Data("\(String(data.count, radix: 16))\r\n".utf8)
            frame.append(data)
            frame.append(Data("\r\n".utf8))
            return frame
        }

        private static func sendAll(_ fd: Int32, _ data: Data) {
            data.withUnsafeBytes { raw in
                guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
                var offset = 0
                while offset < raw.count {
                    let sent = send(fd, base + offset, raw.count - offset, 0)
                    offset += sent
                }
            }
        }
    }

    private static let fallbackPayload = "https://anycast.website"

    private func makeModel(
        template: QuoteShareCardTemplate = .cover,
        lines: [QuoteShareCardLine]? = nil,
        languageMode: QuoteShareCardLanguageMode = .original,
        note: String? = nil,
        includeNote: Bool = false,
        artwork: UIImage? = nil,
        artworkURL: String? = "https://cdn.example.com/art.jpg",
        resolvedShortLink: URL? = nil,
        startMilliseconds: Int? = 731_000,
        endMilliseconds: Int? = 731_000
    ) -> QuoteShareCardModel {
        QuoteShareCardModel(
            showTitle: "The Long Show",
            episodeTitle: "A Conversation About Quiet Systems",
            artworkURL: artworkURL,
            artwork: artwork,
            paletteRGB: 0x335577,
            lines: lines ?? [QuoteShareCardLine(original: "A single crisp line.")],
            note: note,
            includeNote: includeNote,
            languageMode: languageMode,
            startMilliseconds: startMilliseconds,
            endMilliseconds: endMilliseconds,
            rssFeedURL: "https://example.com/feed.xml",
            enclosureURL: "https://cdn.example.com/ep.mp3",
            resolvedShortLink: resolvedShortLink,
            template: template
        )
    }

    private func longBilingualLines() -> [QuoteShareCardLine] {
        let original = String(
            repeating: "This passage keeps going with enough detail to wrap across several lines on a phone-sized card. ",
            count: 3
        )
        let translation = String(
            repeating: "这段文字足够长，会在卡片上换行成很多行，用来验证高度上限和省略号截断行为。",
            count: 4
        )
        return (0..<8).map { index in
            QuoteShareCardLine(
                original: "Line \(index + 1): \(original)",
                translation: "译文 \(index + 1)：\(translation)"
            )
        }
    }

    private func qrMessages(in image: UIImage) -> [String] {
        guard let cgImage = image.cgImage else { return [] }
        let detector = CIDetector(
            ofType: CIDetectorTypeQRCode,
            context: nil,
            options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]
        )
        let features = detector?.features(in: CIImage(cgImage: cgImage)) ?? []
        return features.compactMap { ($0 as? CIQRCodeFeature)?.messageString }
    }

    private func solidImage(size: CGSize, color: UIColor) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            color.setFill()
            UIRectFill(CGRect(origin: .zero, size: size))
        }
    }

    private func pixelRGBA(_ image: UIImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8, a: UInt8)? {
        guard let cg = image.cgImage,
              x >= 0, y >= 0, x < cg.width, y < cg.height
        else { return nil }
        var pixels = [UInt8](repeating: 0, count: cg.width * cg.height * 4)
        guard let context = CGContext(
            data: &pixels,
            width: cg.width,
            height: cg.height,
            bitsPerComponent: 8,
            bytesPerRow: cg.width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
        let index = (y * cg.width + x) * 4
        return (pixels[index], pixels[index + 1], pixels[index + 2], pixels[index + 3])
    }

    // MARK: - Dimensions

    @Test("All three templates render at exact 1080px physical width with heights inside [1350, 2400]")
    func exactWidthAndBoundedHeightAcrossTemplates() throws {
        for template in QuoteShareCardTemplate.allCases {
            let result = QuoteShareCardRenderer.render(makeModel(template: template))
            let cg = try #require(result.image.cgImage)
            #expect(cg.width == 1080, "\(template.title) physical width must be exactly 1080px")
            #expect(result.image.scale == 1, "cards render at scale 1")
            #expect(cg.height == Int(result.image.size.height))
            #expect(cg.height >= 1350, "\(template.title) must stay at or above the 4:5 floor")
            #expect(cg.height <= 2400, "\(template.title) must stay under the 2400px ceiling")
            #expect(result.wasTruncated == false)
        }
    }

    @Test("A short one-line quote rests at the 1350px 4:5 floor")
    func shortQuoteUsesMinimumHeightFloor() throws {
        let result = QuoteShareCardRenderer.render(makeModel(
            lines: [QuoteShareCardLine(original: "One short line.")]
        ))
        let cg = try #require(result.image.cgImage)
        #expect(cg.height == 1350)
        #expect(result.wasTruncated == false)
    }

    @Test("Oversized 8-line bilingual quote caps at 2400px, truncates with an ellipsis, and reports it")
    func oversizedBilingualQuoteTruncatesAtCeiling() throws {
        let result = QuoteShareCardRenderer.render(makeModel(
            template: .paper,
            lines: longBilingualLines(),
            languageMode: .bilingual
        ))
        let cg = try #require(result.image.cgImage)
        #expect(cg.width == 1080)
        #expect(cg.height == 2400)
        #expect(result.wasTruncated == true)
        #expect(result.renderedBodyText.hasSuffix("…"), "truncation must end with an ellipsis")
        #expect(result.renderedBodyText.contains("Line 1:"))
        #expect(!result.renderedBodyText.contains("Line 8:"), "later lines are dropped once the cap is reached")
    }

    @Test("An eight-line bilingual selection that fits stays untruncated")
    func shorterBilingualQuoteStaysUntruncated() {
        let lines = (0..<8).map { index in
            QuoteShareCardLine(original: "短句 \(index + 1)", translation: "Short line \(index + 1)")
        }
        let result = QuoteShareCardRenderer.render(makeModel(
            template: .ink,
            lines: lines,
            languageMode: .bilingual
        ))
        #expect(result.wasTruncated == false)
        #expect(result.image.cgImage?.height ?? 0 >= 1350)
        #expect(result.image.cgImage?.height ?? 0 <= 2400)
    }

    // MARK: - QR

    @Test("CIDetector decodes the exact resolved payload from Canvas QR on Cover, Paper, and Ink")
    func qrReadableOnAllTemplatesWithResolvedPayload() throws {
        let payload = "https://anycast-share.com/abc123"
        let link = try #require(URL(string: payload))
        for template in QuoteShareCardTemplate.allCases {
            let result = QuoteShareCardRenderer.render(makeModel(
                template: template,
                resolvedShortLink: link
            ))
            let messages = qrMessages(in: result.image)
            #expect(
                messages.contains(payload),
                "\(template.title) QR must decode to the exact public short link; got \(messages)"
            )
        }
    }

    @Test("QR falls back to https://anycast.website when no short link is resolved")
    func qrFallbackPayloadDecodes() throws {
        let result = QuoteShareCardRenderer.render(makeModel(
            template: .cover,
            resolvedShortLink: nil
        ))
        let messages = qrMessages(in: result.image)
        #expect(messages.contains(Self.fallbackPayload))
    }

    @Test("QR tile has a high-contrast quiet zone and integer module edges")
    func qrQuietZoneAndContrast() throws {
        #expect(QuoteShareCardRenderer.quietZoneModules >= 4)
        let image = try #require(QuoteShareQRCode.image(payload: "https://anycast.website", side: 216))
        let cg = try #require(image.cgImage)
        #expect(cg.width == 216 && cg.height == 216)
        // Corners and the outer border are white quiet-zone modules.
        for (x, y) in [(0, 0), (10, 10), (215, 0), (0, 215), (215, 215), (108, 2), (2, 108)] {
            let pixel = try #require(pixelRGBA(image, x: x, y: y))
            #expect(pixel.r > 245 && pixel.g > 245 && pixel.b > 245, "quiet zone at (\(x),\(y)) must be white")
        }
        let messages = qrMessages(in: image)
        #expect(messages.contains("https://anycast.website"))
    }

    @Test("Footer never renders private feed URLs as the public short link")
    func footerNeverDisplaysPrivateFeedURL() {
        var model = makeModel(resolvedShortLink: nil)
        model.rssFeedURL = "https://private.example.com/feed.xml?token=secret"
        model.enclosureURL = "https://private.example.com/ep.mp3?token=secret"
        #expect(model.footerLinkText == "anycast.website")
        #expect(!model.footerLinkText.contains("private.example.com"))
        #expect(model.qrPayload == Self.fallbackPayload)
        #expect(model.qrPayload.contains("private.example.com") == false)
    }

    @Test("Wrong destinations and prefilled links on private sources fall back in QR and footer")
    func wrongShareDestinationsRejectedWithQRDecode() throws {
        let wrongDestinations = [
            "https://evil.example.com/short",
            "https://private.example.com/feed.xml?token=secret",
            "https://notanycast-share.com/abc",
            "https://anycast-share.com.evil.example/abc",
            "https://user:pass@anycast-share.com/abc",
        ]
        for raw in wrongDestinations {
            let destination = try #require(URL(string: raw))
            let model = makeModel(template: .ink, resolvedShortLink: destination)
            #expect(model.validResolvedShortLink == nil, "\(raw) must not be accepted")
            #expect(model.footerLinkText == "anycast.website")
            #expect(model.qrPayload == Self.fallbackPayload)
            let result = QuoteShareCardRenderer.render(model)
            let messages = qrMessages(in: result.image)
            #expect(
                messages.contains(Self.fallbackPayload),
                "\(raw): QR must encode the generic fallback; got \(messages)"
            )
            #expect(!messages.contains(raw))
        }

        // Even an approved destination prefilled on a private source pair is
        // ignored for both footer and QR.
        var privateModel = makeModel(
            template: .cover,
            resolvedShortLink: URL(string: "https://anycast-share.com/abc123")
        )
        privateModel.rssFeedURL = "https://example.com/feed.xml?token=secret"
        #expect(privateModel.validResolvedShortLink == nil)
        #expect(privateModel.qrPayload == Self.fallbackPayload)
        let result = QuoteShareCardRenderer.render(privateModel)
        let messages = qrMessages(in: result.image)
        #expect(messages.contains(Self.fallbackPayload))
        #expect(!messages.contains("https://anycast-share.com/abc123"))
    }

    // MARK: - Artwork and notes

    @Test("Missing artwork renders a monogram placeholder without failing")
    func missingArtworkFallback() throws {
        let missing = QuoteShareCardRenderer.render(makeModel(
            template: .cover,
            artwork: nil,
            artworkURL: nil
        ))
        let withArtwork = QuoteShareCardRenderer.render(makeModel(
            template: .cover,
            artwork: solidImage(size: CGSize(width: 300, height: 300), color: .systemRed),
            artworkURL: nil
        ))
        #expect(missing.image.cgImage?.width == 1080)
        #expect(missing.image.cgImage?.height == 1350)
        #expect(missing.wasTruncated == false)
        #expect(missing.image.pngData() != withArtwork.image.pngData())
    }

    @Test("Artwork decoding is bounded to at most 512px on the longest side")
    func artworkDecodeIsDownsampled() throws {
        let large = solidImage(size: CGSize(width: 1024, height: 768), color: .systemBlue)
        let png = try #require(large.pngData())
        let downsampled = try #require(QuoteShareArtworkLoader.downsample(data: png, maxPixelSize: 512))
        let cg = try #require(downsampled.cgImage)
        #expect(max(cg.width, cg.height) <= 512)
        #expect(cg.width > cg.height, "aspect ratio stays intact")
        #expect(QuoteShareArtworkLoader.maxPixelSize == 512)

        let fromImage = QuoteShareArtworkLoader.downsample(image: large, maxPixelSize: 512)
        let imageCG = try #require(fromImage.cgImage)
        #expect(max(imageCG.width, imageCG.height) <= 512)
    }

    @Test("Remote artwork download is byte-bounded and file-backed before thumbnail decoding")
    func remoteArtworkDownloadIsBounded() async throws {
        let image = solidImage(size: CGSize(width: 640, height: 480), color: .systemGreen)
        let png = try #require(image.pngData())
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ArtworkStubProtocol.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        ArtworkStubProtocol.responder = { _ in
            (200, ["Content-Type": "image/png"], png)
        }

        let rejected = await QuoteShareArtworkLoader.load(
            urlString: "https://cdn.example.com/art.png",
            session: session,
            maxBytes: max(1, png.count / 2)
        )
        #expect(rejected == nil, "downloads over the byte cap must be rejected")

        let loaded = await QuoteShareArtworkLoader.load(
            urlString: "https://cdn.example.com/art.png",
            session: session,
            maxBytes: png.count + 1024
        )
        let cg = try #require(loaded?.cgImage)
        #expect(max(cg.width, cg.height) <= 512)
        #expect(QuoteShareArtworkLoader.maximumDownloadBytes == 10 * 1024 * 1024)
    }

    @Test("Chunked artwork transfer is cancelled early once the cap is exceeded with no partial file")
    func chunkedArtworkDownloadCancelsEarly() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("quote-artwork-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let firstChunk = Data(repeating: 0x41, count: 64 * 1024)
        let secondChunk = Data(repeating: 0x42, count: 512 * 1024)
        let server = try LocalChunkedHTTPServer(
            firstChunk: firstChunk,
            secondChunk: secondChunk,
            delay: 0.6
        )
        let port = server.start()
        defer { server.stop() }
        let configuration = URLSessionConfiguration.ephemeral
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }

        let start = Date()
        let loaded = await QuoteShareArtworkLoader.load(
            urlString: "http://127.0.0.1:\(port)/chunked.png",
            session: session,
            maxBytes: 32 * 1024,
            temporaryDirectory: directory
        )
        let elapsed = Date().timeIntervalSince(start)
        #expect(loaded == nil)
        #expect(elapsed < 0.45, "must cancel before the delayed remainder is sent")

        // Give the server a brief turn to observe the closed connection; the
        // delayed remainder would not arrive for well over half a second.
        try await Task.sleep(for: .milliseconds(80))
        let state = server.snapshot
        #expect(state.secondSent == false, "the remaining transfer must never be sent")
        #expect(state.active == false, "client cancellation must close the streamed connection")
        let remaining = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(remaining.isEmpty, "partial temporary file must be removed immediately")
    }

    @Test("Personal notes are excluded by default and included only when includeNote is true")
    func notesAreOptIn() throws {
        let note = "A private note that must stay off the card by default."
        let withoutNote = QuoteShareCardRenderer.render(makeModel(note: nil, includeNote: false))
        let defaultOff = QuoteShareCardRenderer.render(makeModel(note: note, includeNote: false))
        let included = QuoteShareCardRenderer.render(makeModel(note: note, includeNote: true))

        #expect(defaultOff.renderedBodyText == withoutNote.renderedBodyText)
        #expect(defaultOff.image.pngData() == withoutNote.image.pngData())
        #expect(!defaultOff.renderedBodyText.contains(note))
        #expect(included.renderedBodyText.contains(note))
        #expect(included.image.pngData() != defaultOff.image.pngData())
    }

    @Test("Trailing note padding alone does not mark a card truncated")
    func trailingNotePaddingDoesNotTriggerTruncation() {
        let longEpisode = "An episode title long enough that it wraps onto a second line when measured in the header column."
        var found = false
        var checked = 0
        outer: for episodeTitle in ["Short", longEpisode] {
            for quoteLineCount in 0...3 {
                for lineCount in 1...160 {
                    let note = (1...lineCount)
                        .map { "Private note line \($0)" }
                        .joined(separator: "\n")
                    var model = makeModel(
                        template: .paper,
                        lines: Array(
                            repeating: QuoteShareCardLine(original: "Quote line"),
                            count: quoteLineCount
                        ),
                        note: note,
                        includeNote: true
                    )
                    model.episodeTitle = episodeTitle
                    let probe = QuoteShareCardRenderer.layoutProbe(for: model)
                    checked += 1
                    if probe.naturalBodyHeight <= probe.maxBodyHeight + 0.01,
                       probe.paddedNaturalBodyHeight > probe.maxBodyHeight + 0.01 {
                        let result = QuoteShareCardRenderer.render(model)
                        #expect(probe.wasTruncated == false)
                        #expect(result.wasTruncated == false,
                                "trailing note padding alone must not report truncation")
                        #expect(result.renderedBodyText.contains(note))
                        #expect(!result.renderedBodyText.hasSuffix("…"))
                        found = true
                        break outer
                    }
                }
            }
        }
        #expect(found, "expected a trailing-padding boundary model (checked \(checked))")

        let oversizedNote = (1...120)
            .map { "A very long private note line number \($0) that will not fit." }
            .joined(separator: "\n")
        let truncated = QuoteShareCardRenderer.render(makeModel(
            template: .paper,
            note: oversizedNote,
            includeNote: true
        ))
        #expect(truncated.wasTruncated == true, "omitted note text must still report truncation")
        #expect(truncated.renderedBodyText.hasSuffix("…"))
    }

    @Test("Model derives transcript-coordinate timestamps, listener prompts, and line pairs")
    func modelDerivedCopy() {
        var model = makeModel(startMilliseconds: 731_000, endMilliseconds: 754_000)
        #expect(model.timestampBadgeText == "12:11 – 12:34")
        #expect(model.listenerPrompt == "Listen at 12:11")
        model.startMilliseconds = 731_000
        model.endMilliseconds = 731_000
        #expect(model.timestampBadgeText == "12:11")
        model.startMilliseconds = 0
        model.endMilliseconds = 0
        #expect(model.listenerPrompt == "Listen on Anycast")
        model.startMilliseconds = nil
        model.endMilliseconds = nil
        #expect(model.timestampBadgeText == nil)
        #expect(model.listenerPrompt == "Listen on Anycast")

        let paired = QuoteShareCardModel.lines(
            original: "Line one\nLine two",
            translation: "第一行\n第二行"
        )
        #expect(paired.count == 2)
        #expect(paired[0] == QuoteShareCardLine(original: "Line one", translation: "第一行"))
        #expect(paired[1] == QuoteShareCardLine(original: "Line two", translation: "第二行"))
        #expect(model.hasTranslation == false)
    }
}
