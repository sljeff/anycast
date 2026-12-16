import CoreImage
import Foundation
import Testing
import UIKit
import AnycastKit
@testable import Anycast

/// Requirement-derived checks for the bounded listening summary card:
/// exact 1080×1350 physical pixels on all templates, sharp QR decoding to the
/// public Anycast destination, and graceful 0/1/2/3+ top-show layouts.
@MainActor
struct ListeningSummaryShareCardRendererTests {

    private func makeModel(
        template: QuoteShareCardTemplate = .cover,
        shows: [ListeningSummaryTopShow] = [],
        totalSeconds: Int64 = 88_560,
        sessions: Int = 31,
        periodTitle: String = "December 2026"
    ) -> ListeningSummaryShareModel {
        let snapshot = ListeningTestSupport.snapshot(
            totalSeconds: totalSeconds,
            sessions: sessions,
            dailyAverageSeconds: 2_880,
            topShows: shows.map {
                ListeningTopShow(
                    key: $0.key, title: $0.title, audibleSeconds: $0.seconds,
                    artworkURL: $0.artworkURL
                )
            }
        )
        return ListeningSummaryShareModel(
            snapshot: snapshot,
            periodTitle: periodTitle,
            template: template
        )
    }

    private func show(
        _ key: String,
        _ title: String,
        seconds: Int64 = 3_600,
        artworkURL: String? = nil,
        artwork: UIImage? = nil
    ) -> ListeningSummaryTopShow {
        ListeningSummaryTopShow(
            key: key,
            title: title,
            artworkURL: artworkURL,
            artwork: artwork,
            seconds: seconds,
            hoursText: ListeningPageModel.hoursText(seconds: seconds)
        )
    }

    @Test("All three templates render at exact 1080×1350 physical pixels with decodable QR")
    func exactDimensionsAndQRAcrossTemplates() throws {
        for template in QuoteShareCardTemplate.allCases {
            let model = makeModel(template: template, shows: [show("a", "Show")])
            let result = ListeningSummaryShareCardRenderer.renderResult(model)
            let cg = try #require(result.image.cgImage)
            #expect(cg.width == 1080, "\(template.title) width must be exactly 1080px")
            #expect(cg.height == 1350, "\(template.title) height must be exactly 1350px")
            #expect(result.image.scale == 1)
            let png = try #require(result.image.pngData())
            let decoded = try #require(UIImage(data: png))
            #expect(decoded.cgImage?.width == 1080)
            #expect(decoded.cgImage?.height == 1350)

            let messages = ListeningTestSupport.qrMessages(in: result.image)
            #expect(
                messages.contains("https://anycast.website"),
                "\(template.title) QR must decode to the public Anycast destination; got \(messages)"
            )
        }
    }

    @Test("QR always encodes https://anycast.website even with private feed-like artwork URLs")
    func qrAlwaysPublicDestination() throws {
        let model = makeModel(
            template: .ink,
            shows: [
                show(
                    "private",
                    "Private Feed Show",
                    artworkURL: "https://private.example.com/feed.xml?token=secret"
                ),
            ]
        )
        #expect(model.qrPayload == "https://anycast.website")
        let image = ListeningSummaryShareCardRenderer.render(model)
        let messages = ListeningTestSupport.qrMessages(in: image)
        #expect(messages.contains("https://anycast.website"))
        #expect(!messages.contains { $0.contains("private.example.com") })
        #expect(!messages.contains { $0.contains("token=") })
    }

    @Test("Zero, one, two and three-plus top shows render cleanly with long titles and missing artwork")
    func showCountsAndLongTitles() throws {
        let longTitle = String(
            repeating: "An Extremely Long Podcast Show Title That Must Truncate Cleanly ",
            count: 4
        ).trimmingCharacters(in: .whitespaces)

        // 0 shows
        let zero = ListeningSummaryShareCardRenderer.renderResult(makeModel(shows: []))
        #expect(zero.renderedShowCount == 0)
        #expect(zero.image.cgImage?.width == 1080)
        #expect(zero.image.cgImage?.height == 1350)
        #expect(ListeningTestSupport.qrMessages(in: zero.image).contains("https://anycast.website"))

        // 1 show, long title, missing artwork
        let one = ListeningSummaryShareCardRenderer.renderResult(
            makeModel(shows: [show("one", longTitle)])
        )
        #expect(one.renderedShowCount == 1)
        #expect(one.renderedTitles == [longTitle])
        #expect(one.image.cgImage?.width == 1080)
        #expect(one.image.cgImage?.height == 1350)

        // 2 shows, one with artwork and one without
        let artwork = ListeningTestSupport.solidImage(
            size: CGSize(width: 1200, height: 1200), color: .systemRed
        )
        let two = ListeningSummaryShareCardRenderer.renderResult(
            makeModel(shows: [
                show("a", longTitle, artwork: artwork),
                show("b", "Second Show"),
            ])
        )
        #expect(two.renderedShowCount == 2)
        #expect(two.image.cgImage?.width == 1080)
        #expect(two.image.cgImage?.height == 1350)

        // 4 shows are bounded to the top 3
        let many = ListeningSummaryShareCardRenderer.renderResult(
            makeModel(shows: [
                show("a", "Show One"),
                show("b", "Show Two"),
                show("c", "Show Three"),
                show("d", "Show Four"),
            ])
        )
        #expect(many.renderedShowCount == 3)
        #expect(many.renderedTitles == ["Show One", "Show Two", "Show Three"])
        #expect(many.image.cgImage?.width == 1080)
        #expect(many.image.cgImage?.height == 1350)
        #expect(ListeningTestSupport.qrMessages(in: many.image).contains("https://anycast.website"))

        // Zero-session summary renders a clean 4:5 card too.
        let empty = ListeningSummaryShareCardRenderer.renderResult(
            makeModel(shows: [], totalSeconds: 0, sessions: 0, periodTitle: "Last 7 Days")
        )
        #expect(empty.image.cgImage?.width == 1080)
        #expect(empty.image.cgImage?.height == 1350)
        #expect(ListeningTestSupport.qrMessages(in: empty.image).contains("https://anycast.website"))
    }

    @Test("Artwork decoding stays bounded to 512 px on the longest side")
    func artworkDecodeBoundShared() throws {
        #expect(ListeningSummaryShareCardRenderer.maximumArtworkPixelSize == 512)
        #expect(QuoteShareArtworkLoader.maximumDownloadBytes <= 10 * 1024 * 1024)
        let large = ListeningTestSupport.solidImage(
            size: CGSize(width: 1024, height: 768), color: .systemBlue
        )
        let downsampled = QuoteShareArtworkLoader.downsample(image: large, maxPixelSize: 512)
        let cg = try #require(downsampled.cgImage)
        #expect(max(cg.width, cg.height) <= 512)
    }

    @Test("Share card episode summary counts distinct played episodes, not split rows")
    func shareCardUsesPlayedEpisodeCount() {
        let snapshot = ListeningTestSupport.snapshot(
            totalSeconds: 88_560,
            sessions: 9,
            dailyAverageSeconds: 2_880,
            played: 2
        )
        let model = ListeningSummaryShareModel(
            snapshot: snapshot,
            periodTitle: "December 2026"
        )
        #expect(model.episodeSummaryText == "2 episodes · avg 48 min/day")
    }
}
