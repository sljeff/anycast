import Foundation
import Testing
import UIKit
import AnycastKit
@testable import Anycast

/// Summary sheet Moments behavior across UID transitions: kept state clears
/// immediately and disables Keep/Remove while reloading, then rebinds to the
/// verified new `(ownerScope, authGeneration)` session.
@MainActor
struct EpisodeSummarySheetReviewTests {

    private static func allViews(in view: UIView) -> [UIView] {
        view.subviews.flatMap { [$0] + allViews(in: $0) }
    }

    private static func keepButton(in view: UIView, label: String) -> UIButton? {
        allViews(in: view).compactMap { $0 as? UIButton }
            .first { $0.accessibilityLabel == label }
    }

    private static func shareButton(in view: UIView, label: String) -> UIButton? {
        allViews(in: view).compactMap { $0 as? UIButton }
            .first { $0.accessibilityLabel == label }
    }

    private static func waitUntil(
        timeout: TimeInterval = 4,
        _ condition: @escaping () async throws -> Bool
    ) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(try await condition())
    }

    @Test("Signing in while the summary is open clears kept state, disables Keep, then rebinds so Keep/Remove succeed")
    func signInFromOpenSummaryRebindsAndKeeps() async throws {
        let fixture = try await MomentsTestContextFixture.make(uid: nil)
        defer { fixture.cleanUp() }

        let url = "https://example.test/summary-review.mp3"
        let store = EpisodeSummaryStore(
            directory: fixture.directory.appendingPathComponent("summary-cache", isDirectory: true)
        )
        let payload = V2SummaryPayload(
            episodeKey: APIClient.episodeKey(forEnclosureURL: url),
            language: "en",
            sourceLanguage: "en",
            model: "test",
            promptVersion: 1,
            generatedAt: "2026-12-12T00:00:00.000Z",
            tldr: "A short take.",
            overview: "An overview.",
            chapters: [],
            takeaways: [],
            quotes: [
                V2SummaryQuote(text: "Quote to keep", originalText: nil, timestampSeconds: 45)
            ]
        )
        try await store.save(payload, forEnclosureURL: url, language: "en")
        let viewModel = EpisodeSummaryViewModel(
            transport: APIClientSummaryTransport(api: fixture.context.api),
            store: store,
            enclosureURL: url,
            targetLanguage: { "en" },
            detectedLanguage: { "en" }
        )
        let episode = EpisodeSummaryEpisode(
            enclosureURL: url,
            rssFeedURL: nil,
            title: "Episode",
            showTitle: "Show",
            artworkURL: nil,
            detectedLanguage: "en"
        )
        let sheet = EpisodeSummarySheetViewController(
            context: fixture.context,
            episode: episode,
            momentRepository: fixture.repository,
            momentWriteQueue: fixture.writeQueue,
            viewModel: viewModel
        )
        let scene = try #require(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }
        )
        let window = UIWindow(windowScene: scene)
        window.rootViewController = sheet
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        sheet.loadViewIfNeeded()
        sheet.view.layoutIfNeeded()

        // Wait for the cached quote row and the initial signed-out Moments load.
        try await Self.waitUntil {
            Self.keepButton(in: sheet.view, label: "Keep this moment")?.isEnabled == true
        }
        let keepButton = try #require(Self.keepButton(in: sheet.view, label: "Keep this moment"))

        // Signing in immediately invalidates the old session and disables the
        // control while the new scope reloads.
        fixture.auth.setCurrentUID("uid-A")
        #expect(keepButton.isEnabled == false)

        try await Self.waitUntil { keepButton.isEnabled }
        #expect(keepButton.accessibilityLabel == "Keep this moment")
        keepButton.sendActions(for: .touchUpInside)
        try await Self.waitUntil {
            try await fixture.repository.listActive(ownerScope: "uid-A").count == 1
        }
        let kept = try #require(try await fixture.repository.listActive(ownerScope: "uid-A").first)
        #expect(kept.quoteText == "Quote to keep")
        #expect(kept.startMilliseconds == 45_000)
        #expect(kept.source == "summary_quote")
        try await Self.waitUntil {
            keepButton.accessibilityLabel == "Moment kept" && keepButton.isEnabled
        }

        // Remove also succeeds under the validated new session.
        keepButton.sendActions(for: .touchUpInside)
        try await Self.waitUntil {
            try await fixture.repository.listActive(ownerScope: "uid-A").isEmpty
        }
        try await Self.waitUntil {
            keepButton.accessibilityLabel == "Keep this moment" && keepButton.isEnabled
        }

        // A direct A -> B switch also disables during reload and rebinds to B.
        let bMoment = try #require(
            EpisodeSummaryMomentFactory.moment(for: payload.quotes[0], episode: episode)
        )
        #expect(try await fixture.repository.add(bMoment, ownerScope: "uid-B") == .added)
        fixture.auth.setCurrentUID("uid-B")
        #expect(keepButton.isEnabled == false)
        try await Self.waitUntil {
            keepButton.isEnabled && keepButton.accessibilityLabel == "Moment kept"
        }
        keepButton.sendActions(for: .touchUpInside)
        try await Self.waitUntil {
            try await fixture.repository.listActive(ownerScope: "uid-B").isEmpty
        }
        try await Self.waitUntil {
            keepButton.accessibilityLabel == "Keep this moment" && keepButton.isEnabled
        }
        #expect(try await fixture.repository.listActive(ownerScope: "uid-A").isEmpty)
    }

    @Test("Notable Quote Share opens the shared quote card sheet with the quote and timestamp")
    func shareNotableQuoteOpensQuoteCardSheet() async throws {
        let fixture = try await MomentsTestContextFixture.make()
        defer { fixture.cleanUp() }
        let url = "https://example.test/summary-share.mp3"
        let store = EpisodeSummaryStore(
            directory: fixture.directory.appendingPathComponent("summary-cache", isDirectory: true)
        )
        let payload = V2SummaryPayload(
            episodeKey: APIClient.episodeKey(forEnclosureURL: url),
            language: "zh",
            sourceLanguage: "en",
            model: "test",
            promptVersion: 1,
            generatedAt: "2026-12-12T00:00:00.000Z",
            tldr: "A short take.",
            overview: "An overview.",
            chapters: [],
            takeaways: [],
            quotes: [
                V2SummaryQuote(
                    text: "翻译后的引用",
                    originalText: "The original quote text.",
                    timestampSeconds: 45
                )
            ]
        )
        try await store.save(payload, forEnclosureURL: url, language: "zh")
        let viewModel = EpisodeSummaryViewModel(
            transport: APIClientSummaryTransport(api: fixture.context.api),
            store: store,
            enclosureURL: url,
            targetLanguage: { "zh" },
            detectedLanguage: { "en" }
        )
        let episode = EpisodeSummaryEpisode(
            enclosureURL: url,
            rssFeedURL: nil,
            title: "Episode Title",
            showTitle: "Show Title",
            artworkURL: nil,
            detectedLanguage: "en"
        )
        let sheet = EpisodeSummarySheetViewController(
            context: fixture.context,
            episode: episode,
            momentRepository: fixture.repository,
            momentWriteQueue: fixture.writeQueue,
            viewModel: viewModel
        )
        let scene = try #require(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }
        )
        let window = UIWindow(windowScene: scene)
        window.rootViewController = sheet
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        sheet.loadViewIfNeeded()
        sheet.view.layoutIfNeeded()
        try await Self.waitUntil {
            Self.shareButton(in: sheet.view, label: "Share") != nil
        }
        let share = try #require(Self.shareButton(in: sheet.view, label: "Share"))
        share.sendActions(for: .touchUpInside)
        try await Self.waitUntil {
            sheet.presentedViewController is QuoteShareSheetViewController
        }
        let cardSheet = try #require(sheet.presentedViewController as? QuoteShareSheetViewController)
        cardSheet.loadViewIfNeeded()
        let model = try #require(cardSheet.lastRenderedModel)
        #expect(model.showTitle == "Show Title")
        #expect(model.episodeTitle == "Episode Title")
        #expect(model.startMilliseconds == 45_000)
        #expect(model.endMilliseconds == 45_000)
        #expect(model.lines == [QuoteShareCardLine(original: "The original quote text.", translation: "翻译后的引用")])
        #expect(model.hasTranslation == true)
        #expect(cardSheet.noteToggleRow.isHidden == true)
        #expect(cardSheet.shareResolutionCallCount == 0)
    }
}
