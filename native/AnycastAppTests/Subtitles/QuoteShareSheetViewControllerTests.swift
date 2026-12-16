import CoreImage
import Foundation
import Photos
import Testing
import UIKit
import AnycastKit
@testable import Anycast

/// Hosted checks for the reusable quote share sheet: default-off notes,
/// conditional controls, privacy-filtered short-link resolution, live preview
/// upgrade, frozen export snapshots, Photos permission denial, and
/// account-switch dismissal for Moments.
@MainActor
struct QuoteShareSheetViewControllerTests {

    @MainActor
    final class ResolverProbe {
        struct Call: Equatable {
            let rssFeedURL: String
            let enclosureURL: String
            let startSeconds: Int?
        }

        private(set) var calls: [Call] = []
        var result: URL?
        var isGated = false
        private var gate: CheckedContinuation<URL?, Never>?
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func resolve(
            _ rssFeedURL: String,
            _ enclosureURL: String,
            _ startSeconds: Int?
        ) async -> URL? {
            calls.append(Call(
                rssFeedURL: rssFeedURL,
                enclosureURL: enclosureURL,
                startSeconds: startSeconds
            ))
            let pending = waiters
            waiters.removeAll()
            pending.forEach { $0.resume() }
            if isGated {
                return await withCheckedContinuation { continuation in
                    gate = continuation
                }
            }
            return result
        }

        func waitForCall() async {
            if !calls.isEmpty { return }
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }

        func release(_ url: URL?) {
            isGated = false
            let pending = gate
            gate = nil
            pending?.resume(returning: url)
        }
    }

    @MainActor
    final class PhotoProbe {
        var status: PHAuthorizationStatus = .denied
        var requestedStatus: PHAuthorizationStatus = .denied
        var requestCount = 0
        var saveCalls = 0
        var openSettingsCalls = 0
        var savedImages: [UIImage] = []
        var blockRequests = false
        var requestGate: CheckedContinuation<PHAuthorizationStatus, Never>?
        var waitForRequestGate: CheckedContinuation<Void, Never>?
        var blockSaves = false
        var saveGate: CheckedContinuation<Void, Never>?
        var waitForSaveGate: CheckedContinuation<Void, Never>?

        func access() -> QuoteSharePhotoAccess {
            QuoteSharePhotoAccess(
                authorizationStatus: { [weak self] in self?.status ?? .denied },
                requestAuthorization: { [weak self] in
                    guard let self else { return .denied }
                    self.requestCount += 1
                    if self.blockRequests {
                        return await withCheckedContinuation { continuation in
                            self.requestGate = continuation
                            let waiter = self.waitForRequestGate
                            self.waitForRequestGate = nil
                            waiter?.resume()
                        }
                    }
                    return self.requestedStatus
                },
                saveImage: { [weak self] image in
                    guard let self else { return false }
                    self.saveCalls += 1
                    self.savedImages.append(image)
                    if self.blockSaves {
                        await withCheckedContinuation { continuation in
                            self.saveGate = continuation
                            let waiter = self.waitForSaveGate
                            self.waitForSaveGate = nil
                            waiter?.resume()
                        }
                    }
                    return true
                },
                openSettings: { [weak self] in self?.openSettingsCalls += 1 }
            )
        }

        func waitUntilSaveStarted() async {
            if saveGate != nil { return }
            await withCheckedContinuation { continuation in
                waitForSaveGate = continuation
            }
        }

        func releaseSave() {
            let gate = saveGate
            saveGate = nil
            gate?.resume()
        }

        func waitUntilRequestStarted() async {
            if requestGate != nil { return }
            await withCheckedContinuation { continuation in
                waitForRequestGate = continuation
            }
        }

        func releaseRequest() {
            let gate = requestGate
            requestGate = nil
            gate?.resume(returning: requestedStatus)
        }
    }

    @MainActor
    final class ArtworkLoaderProbe {
        var calls = 0
        private var gate: CheckedContinuation<UIImage?, Never>?
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func load(_ url: String) async -> UIImage? {
            calls += 1
            let pending = waiters
            waiters.removeAll()
            pending.forEach { $0.resume() }
            return await withCheckedContinuation { continuation in
                gate = continuation
            }
        }

        func waitForCall() async {
            if gate != nil { return }
            await withCheckedContinuation { continuation in
                waiters.append(continuation)
            }
        }

        func release(_ image: UIImage?) {
            let pending = gate
            gate = nil
            pending?.resume(returning: image)
        }
    }

    // MARK: - Helpers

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

    private static func makeWindow(root: UIViewController) throws -> UIWindow {
        let scene = try #require(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }
        )
        let window = UIWindow(windowScene: scene)
        window.rootViewController = root
        window.isHidden = false
        root.view.layoutIfNeeded()
        return window
    }

    private static func allViews(in view: UIView) -> [UIView] {
        view.subviews.flatMap { [$0] + allViews(in: $0) }
    }

    private static func qrMessages(in image: UIImage) -> [String] {
        guard let cgImage = image.cgImage else { return [] }
        let detector = CIDetector(
            ofType: CIDetectorTypeQRCode,
            context: nil,
            options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]
        )
        let features = detector?.features(in: CIImage(cgImage: cgImage)) ?? []
        return features.compactMap { ($0 as? CIQRCodeFeature)?.messageString }
    }

    private static func solidImage(size: CGSize, color: UIColor) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: size, format: format).image { _ in
            color.setFill()
            UIRectFill(CGRect(origin: .zero, size: size))
        }
    }

    private static func model(
        rssFeedURL: String? = "https://example.com/feed.xml",
        enclosureURL: String? = "https://cdn.example.com/episode.mp3",
        lines: [QuoteShareCardLine]? = nil,
        note: String? = nil,
        startMilliseconds: Int? = 731_900,
        endMilliseconds: Int? = 731_900,
        languageMode: QuoteShareCardLanguageMode = .original
    ) -> QuoteShareCardModel {
        QuoteShareCardModel(
            showTitle: "Show",
            episodeTitle: "Episode",
            lines: lines ?? [
                QuoteShareCardLine(
                    original: "The original line.",
                    translation: "翻译文本"
                )
            ],
            note: note,
            includeNote: false,
            languageMode: languageMode,
            startMilliseconds: startMilliseconds,
            endMilliseconds: endMilliseconds,
            rssFeedURL: rssFeedURL,
            enclosureURL: enclosureURL,
            resolvedShortLink: nil,
            template: .cover
        )
    }

    private static func presentSheet(
        context: UIContext,
        model: QuoteShareCardModel,
        dismissOnAuthChange: Bool = false,
        probe: ResolverProbe? = nil,
        photoProbe: PhotoProbe? = nil,
        artworkLoader: ((String) async -> UIImage?)? = nil
    ) async throws -> (host: UIViewController, window: UIWindow, sheet: QuoteShareSheetViewController) {
        let host = UIViewController()
        let window = try makeWindow(root: host)
        let resolver: (String, String, Int?) async -> URL?
        if let probe {
            resolver = { rss, enclosure, start in
                await probe.resolve(rss, enclosure, start)
            }
        } else {
            resolver = { _, _, _ in nil }
        }
        let sheet = QuoteShareSheetViewController(
            context: context,
            model: model,
            dismissOnAuthChange: dismissOnAuthChange,
            shareResolver: resolver,
            artworkLoader: artworkLoader ?? { _ in nil },
            photoAccess: photoProbe?.access()
        )
        host.present(sheet, animated: false)
        try await waitUntil { host.presentedViewController === sheet }
        sheet.loadViewIfNeeded()
        sheet.view.layoutIfNeeded()
        return (host, window, sheet)
    }

    private static func closeMount(host: UIViewController, window: UIWindow) {
        host.presentedViewController?.dismiss(animated: false)
        host.dismiss(animated: false)
        window.isHidden = true
        window.rootViewController = nil
    }

    private static func tearDown(
        host: UIViewController,
        window: UIWindow,
        fixture: MomentsTestContextFixture
    ) {
        closeMount(host: host, window: window)
        fixture.cleanUp()
    }

    // MARK: - Controls and opt-in note

    @Test("Include note defaults off, appears only with a non-empty note, and toggles card content")
    func includeNoteDefaultOffAndConditionalVisibility() async throws {
        let fixture = try await MomentsTestContextFixture.make()
        defer { fixture.cleanUp() }

        let note = "A private personal note."
        let mounted = try await Self.presentSheet(
            context: fixture.context,
            model: Self.model(note: note, languageMode: .original),
            photoProbe: PhotoProbe()
        )
        defer { Self.tearDown(host: mounted.host, window: mounted.window, fixture: fixture) }
        let sheet = mounted.sheet

        #expect(sheet.includeNoteSwitch.isOn == false, "Include note must default off even when note exists")
        #expect(sheet.noteToggleRow.isHidden == false)
        #expect(sheet.languageControl.isHidden == false, "translation exists so language toggle is visible")
        #expect(sheet.lastRenderedModel?.includeNote == false)
        #expect(sheet.latestRenderResult?.renderedBodyText.contains(note) == false)

        sheet.includeNoteSwitch.setOn(true, animated: false)
        sheet.includeNoteSwitch.sendActions(for: .valueChanged)
        #expect(sheet.lastRenderedModel?.includeNote == true)
        #expect(sheet.latestRenderResult?.renderedBodyText.contains(note) == true)

        // Three template swatches exist and switching updates the preview.
        #expect(sheet.templateButtons.count == 3)
        #expect(sheet.templateButtons[.cover]?.accessibilityLabel == "Cover")
        #expect(sheet.templateButtons[.paper]?.accessibilityLabel == "Paper")
        #expect(sheet.templateButtons[.ink]?.accessibilityLabel == "Ink")
        let coverPNG = sheet.latestRenderResult?.image.pngData()
        sheet.templateButtons[.paper]?.sendActions(for: .touchUpInside)
        #expect(sheet.lastRenderedModel?.template == .paper)
        #expect(sheet.latestRenderResult?.image.pngData() != coverPNG)

        let noNote = try await Self.presentSheet(
            context: fixture.context,
            model: Self.model(
                lines: [QuoteShareCardLine(original: "No translation here")],
                note: "   "
            ),
            photoProbe: PhotoProbe()
        )
        let noNoteSheet = noNote.sheet
        #expect(noNoteSheet.noteToggleRow.isHidden == true, "toggle hidden without a non-empty note")
        #expect(noNoteSheet.languageControl.isHidden == true, "language toggle hidden without translation")
        #expect(noNoteSheet.lastRenderedModel?.effectiveLanguageMode == .original)
        Self.tearDown(host: noNote.host, window: noNote.window, fixture: fixture)
    }

    // MARK: - Short-link resolution

    @Test("Private or tokenized feeds in either URL field skip share resolution")
    func privateFeedSkipsShareResolution() async throws {
        let fixture = try await MomentsTestContextFixture.make()
        defer { fixture.cleanUp() }
        let blockedModels: [(String, QuoteShareCardModel)] = [
            ("tokenized feed", Self.model(
                rssFeedURL: "https://example.com/feed.xml?token=secret",
                enclosureURL: "https://cdn.example.com/episode.mp3"
            )),
            ("tokenized enclosure", Self.model(
                rssFeedURL: "https://example.com/feed.xml",
                enclosureURL: "https://cdn.example.com/episode.mp3?accessToken=secret"
            )),
            ("camelCase feed token", Self.model(
                rssFeedURL: "https://example.com/feed.xml?authToken=secret",
                enclosureURL: "https://cdn.example.com/episode.mp3"
            )),
            ("camelCase enclosure key", Self.model(
                rssFeedURL: "https://example.com/feed.xml",
                enclosureURL: "https://cdn.example.com/episode.mp3?apiKey=secret"
            )),
            ("credentialed feed", Self.model(
                rssFeedURL: "https://user:pass@example.com/feed.xml",
                enclosureURL: "https://cdn.example.com/episode.mp3"
            )),
            ("private enclosure host", Self.model(
                rssFeedURL: "https://example.com/feed.xml",
                enclosureURL: "https://127.0.0.1/episode.mp3"
            )),
            ("private feed host", Self.model(
                rssFeedURL: "https://192.168.1.5/feed.xml",
                enclosureURL: "https://cdn.example.com/episode.mp3"
            )),
            ("localhost enclosure", Self.model(
                rssFeedURL: "https://example.com/feed.xml",
                enclosureURL: "https://localhost/episode.mp3"
            )),
            ("mixed-case feed token", Self.model(
                rssFeedURL: "https://example.com/feed.xml?ToKeN=secret",
                enclosureURL: "https://cdn.example.com/episode.mp3"
            )),
            ("mixed-case enclosure token", Self.model(
                rssFeedURL: "https://example.com/feed.xml",
                enclosureURL: "https://cdn.example.com/episode.mp3?ApI_kEy=secret"
            )),
        ]
        for (label, model) in blockedModels {
            let probe = ResolverProbe()
            let mounted = try await Self.presentSheet(
                context: fixture.context,
                model: model,
                probe: probe,
                photoProbe: PhotoProbe()
            )
            try await Task.sleep(for: .milliseconds(100))
            #expect(probe.calls.isEmpty, "\(label): privacy filter must skip the share resolver")
            #expect(mounted.sheet.shareResolutionCallCount == 0, "\(label): no resolver invocation")
            #expect(mounted.sheet.resolvedShortLinkForTests == nil)
            #expect(mounted.sheet.lastRenderedModel?.qrPayload == "https://anycast.website")
            #expect(mounted.sheet.lastRenderedModel?.footerLinkText == "anycast.website")
            Self.closeMount(host: mounted.host, window: mounted.window)
        }
    }

    @Test("Wrong resolver destinations and prefilled private links fall back in QR and footer")
    func wrongDestinationRejectedWithQRDecoding() async throws {
        let fixture = try await MomentsTestContextFixture.make()
        defer { fixture.cleanUp() }

        for rawDestination in [
            "https://evil.example.com/short",
            "https://private.example.com/feed.xml?token=secret",
            "https://notanycast-share.com/abc",
        ] {
            let probe = ResolverProbe()
            probe.result = URL(string: rawDestination)
            let mounted = try await Self.presentSheet(
                context: fixture.context,
                model: Self.model(),
                probe: probe,
                photoProbe: PhotoProbe()
            )
            try await Self.waitUntil { !probe.calls.isEmpty }
            try await Task.sleep(for: .milliseconds(80))
            let sheet = mounted.sheet
            #expect(sheet.resolvedShortLinkForTests == nil)
            #expect(sheet.lastRenderedModel?.qrPayload == "https://anycast.website")
            #expect(sheet.lastRenderedModel?.footerLinkText == "anycast.website")
            let result = try #require(sheet.latestRenderResult)
            let messages = Self.qrMessages(in: result.image)
            #expect(messages.contains("https://anycast.website"))
            #expect(!messages.contains(rawDestination))
            Self.closeMount(host: mounted.host, window: mounted.window)
        }

        var prefilled = Self.model(
            rssFeedURL: "https://example.com/feed.xml?token=secret",
            enclosureURL: "https://cdn.example.com/episode.mp3"
        )
        prefilled.resolvedShortLink = URL(string: "https://anycast-share.com/abc123")
        let prefilledMounted = try await Self.presentSheet(
            context: fixture.context,
            model: prefilled,
            probe: ResolverProbe(),
            photoProbe: PhotoProbe()
        )
        let prefilledSheet = prefilledMounted.sheet
        #expect(prefilledSheet.resolvedShortLinkForTests == nil)
        #expect(prefilledSheet.lastRenderedModel?.qrPayload == "https://anycast.website")
        let prefilledResult = try #require(prefilledSheet.latestRenderResult)
        let prefilledMessages = Self.qrMessages(in: prefilledResult.image)
        #expect(prefilledMessages.contains("https://anycast.website"))
        #expect(!prefilledMessages.contains("https://anycast-share.com/abc123"))
        Self.closeMount(host: prefilledMounted.host, window: prefilledMounted.window)
    }

    @Test("Public feeds render immediately, then upgrade live when the short link resolves")
    func publicFeedResolvesStartSecondsAndUpgradesPreview() async throws {
        let fixture = try await MomentsTestContextFixture.make()
        defer { fixture.cleanUp() }
        let probe = ResolverProbe()
        probe.isGated = true
        let mounted = try await Self.presentSheet(
            context: fixture.context,
            model: Self.model(startMilliseconds: 731_900, endMilliseconds: 754_000),
            probe: probe,
            photoProbe: PhotoProbe()
        )
        defer { Self.tearDown(host: mounted.host, window: mounted.window, fixture: fixture) }
        let sheet = mounted.sheet

        try await Self.waitUntil { !probe.calls.isEmpty }
        // Immediate render used the generic fallback without waiting for the network.
        #expect(sheet.lastRenderedModel?.qrPayload == "https://anycast.website")
        #expect(probe.calls == [
            ResolverProbe.Call(
                rssFeedURL: "https://example.com/feed.xml",
                enclosureURL: "https://cdn.example.com/episode.mp3",
                startSeconds: 731
            ),
        ], "start_s is floor(startMilliseconds / 1000) in canonical transcript coordinates")

        let fallbackPNG = sheet.latestRenderResult?.image.pngData()
        let shortLink = URL(string: "https://anycast-share.com/abc123")!
        probe.release(shortLink)
        try await Self.waitUntil { sheet.resolvedShortLinkForTests == shortLink }
        #expect(sheet.lastRenderedModel?.qrPayload == "https://anycast-share.com/abc123")
        #expect(sheet.lastRenderedModel?.footerLinkText == "https://anycast-share.com/abc123")
        #expect(sheet.latestRenderResult?.image.pngData() != fallbackPNG)
    }

    @Test("Zero start omits start_s and listener prompt falls back to Listen on Anycast")
    func zeroStartOmitsStartSeconds() async throws {
        let fixture = try await MomentsTestContextFixture.make()
        defer { fixture.cleanUp() }
        let probe = ResolverProbe()
        probe.result = URL(string: "https://anycast-share.com/zero")
        let mounted = try await Self.presentSheet(
            context: fixture.context,
            model: Self.model(startMilliseconds: 0, endMilliseconds: 0),
            probe: probe,
            photoProbe: PhotoProbe()
        )
        defer { Self.tearDown(host: mounted.host, window: mounted.window, fixture: fixture) }
        try await Self.waitUntil { mounted.sheet.resolvedShortLinkForTests != nil }
        #expect(probe.calls.first?.startSeconds == nil)
        #expect(mounted.sheet.lastRenderedModel?.listenerPrompt == "Listen on Anycast")
        #expect(mounted.sheet.truncationNoticeLabel.isHidden == true)
    }

    // MARK: - Frozen snapshot

    @Test("Share Image freezes the previewed snapshot so a late short-link callback cannot mutate it")
    func shareImageFreezesSnapshot() async throws {
        let fixture = try await MomentsTestContextFixture.make()
        defer { fixture.cleanUp() }
        let probe = ResolverProbe()
        probe.isGated = true
        let mounted = try await Self.presentSheet(
            context: fixture.context,
            model: Self.model(),
            probe: probe,
            photoProbe: PhotoProbe()
        )
        defer { Self.tearDown(host: mounted.host, window: mounted.window, fixture: fixture) }
        let sheet = mounted.sheet

        try await Self.waitUntil { !probe.calls.isEmpty }
        let previewBefore = try #require(sheet.latestRenderResult?.image.pngData())
        sheet.shareImageButton.sendActions(for: .touchUpInside)
        try await Self.waitUntil { sheet.presentedViewController is UIActivityViewController }
        let frozen = try #require(sheet.frozenExportSnapshot)
        #expect(frozen.model.qrPayload == "https://anycast.website")
        #expect(frozen.wasTruncated == sheet.latestRenderResult?.wasTruncated)
        #expect(frozen.pngData == previewBefore)

        let late = URL(string: "https://anycast-share.com/late")!
        probe.release(late)
        try await Task.sleep(for: .milliseconds(120))
        #expect(sheet.frozenExportSnapshot?.pngData == frozen.pngData, "in-flight export must stay frozen")
        #expect(sheet.resolvedShortLinkForTests == nil, "preview must not upgrade while an export is frozen")
        #expect(sheet.latestRenderResult?.image.pngData() == previewBefore)

        // After the activity finishes, the pending upgrade may apply; the
        // already-frozen snapshot remains untouched.
        let activity = try #require(sheet.presentedViewController as? UIActivityViewController)
        activity.completionWithItemsHandler?(nil, false, nil, nil)
        activity.dismiss(animated: false)
        try await Self.waitUntil { sheet.presentedViewController == nil }
        #expect(sheet.frozenExportSnapshot == nil)
        #expect(frozen.pngData == previewBefore)
        try await Self.waitUntil { sheet.resolvedShortLinkForTests == late }
    }

    @Test("Save freezes the exact previewed image while the save is in flight")
    func saveFreezesSnapshotWhileSaving() async throws {
        let fixture = try await MomentsTestContextFixture.make()
        defer { fixture.cleanUp() }
        let probe = ResolverProbe()
        probe.isGated = true
        let photoProbe = PhotoProbe()
        photoProbe.status = .authorized
        photoProbe.blockSaves = true
        let mounted = try await Self.presentSheet(
            context: fixture.context,
            model: Self.model(),
            probe: probe,
            photoProbe: photoProbe
        )
        defer { Self.tearDown(host: mounted.host, window: mounted.window, fixture: fixture) }
        let sheet = mounted.sheet

        try await Self.waitUntil { !probe.calls.isEmpty }
        sheet.saveButton.sendActions(for: .touchUpInside)
        try await Self.waitUntil { sheet.frozenExportSnapshot != nil }
        let frozen = try #require(sheet.frozenExportSnapshot)
        try await Self.waitUntil { photoProbe.saveCalls == 1 }
        await photoProbe.waitUntilSaveStarted()

        let late = URL(string: "https://anycast-share.com/late-save")!
        probe.release(late)
        try await Task.sleep(for: .milliseconds(120))
        #expect(sheet.frozenExportSnapshot?.pngData == frozen.pngData)
        #expect(sheet.resolvedShortLinkForTests == nil)
        #expect(photoProbe.saveCalls == 1)

        photoProbe.releaseSave()
        try await Self.waitUntil { sheet.frozenExportSnapshot == nil }
        #expect(photoProbe.savedImages.count == 1)
        #expect(photoProbe.savedImages.first?.pngData() == frozen.pngData)
        try await Self.waitUntil { sheet.resolvedShortLinkForTests == late }
        #expect(frozen.pngData != sheet.latestRenderResult?.image.pngData())
    }

    @Test("Delayed Save is exclusive, blocks opt-out/share reentry, and a later Share uses the fresh no-note snapshot")
    func delayedSaveBlocksShareAndOptOutUsesFreshSnapshot() async throws {
        let fixture = try await MomentsTestContextFixture.make()
        defer { fixture.cleanUp() }
        let photoProbe = PhotoProbe()
        photoProbe.status = .authorized
        photoProbe.blockSaves = true
        let note = "Private note that must stay opt-in."
        let mounted = try await Self.presentSheet(
            context: fixture.context,
            model: Self.model(note: note),
            probe: ResolverProbe(),
            photoProbe: photoProbe
        )
        defer { Self.tearDown(host: mounted.host, window: mounted.window, fixture: fixture) }
        let sheet = mounted.sheet

        sheet.includeNoteSwitch.setOn(true, animated: false)
        sheet.noteToggleChanged()
        #expect(sheet.lastRenderedModel?.includeNote == true)
        let notedPNG = try #require(sheet.latestRenderResult?.image.pngData())
        let notedRenders = sheet.renderCount

        sheet.saveTapped()
        try await Self.waitUntil { sheet.frozenExportSnapshot != nil && photoProbe.saveCalls == 1 }
        await photoProbe.waitUntilSaveStarted()
        let saveToken = try #require(sheet.activeExportToken)
        let frozen = try #require(sheet.frozenExportSnapshot)
        #expect(sheet.isExporting)
        #expect(frozen.model.includeNote == true)
        #expect(frozen.pngData == notedPNG)
        #expect(!sheet.shareImageButton.isEnabled)
        #expect(!sheet.saveButton.isEnabled)
        #expect(!sheet.copyTextButton.isEnabled)
        #expect(!sheet.includeNoteSwitch.isEnabled)
        #expect(!sheet.languageControl.isEnabled)
        #expect(sheet.templateButtons.values.allSatisfy { !$0.isEnabled })

        // Attempting to turn the note off during a suspended Save cannot
        // bypass the frozen snapshot or mutate the preview.
        sheet.includeNoteSwitch.setOn(false, animated: false)
        sheet.noteToggleChanged()
        #expect(sheet.includeNoteSwitch.isOn == true)
        #expect(sheet.lastRenderedModel?.includeNote == true)
        #expect(sheet.renderCount == notedRenders)
        #expect(sheet.latestRenderResult?.image.pngData() == notedPNG)

        // Share Image and a second Save are rejected until the first
        // operation finishes, and neither changes the frozen snapshot/token.
        sheet.shareImageTapped()
        sheet.saveTapped()
        try await Task.sleep(for: .milliseconds(80))
        #expect(sheet.presentedViewController == nil, "Share must not present while Save is in flight")
        #expect(sheet.activeExportToken == saveToken)
        #expect(sheet.frozenExportSnapshot?.pngData == frozen.pngData)
        #expect(photoProbe.saveCalls == 1)
        #expect(sheet.renderCount == notedRenders)

        photoProbe.releaseSave()
        try await Self.waitUntil { !sheet.isExporting && sheet.frozenExportSnapshot == nil }
        #expect(photoProbe.savedImages.count == 1)
        #expect(photoProbe.savedImages.first?.pngData() == frozen.pngData)
        #expect(sheet.shareImageButton.isEnabled)
        #expect(sheet.saveButton.isEnabled)
        #expect(sheet.copyTextButton.isEnabled)
        #expect(sheet.includeNoteSwitch.isEnabled)
        #expect(sheet.languageControl.isEnabled)
        let allTemplatesEnabled = sheet.templateButtons.values.allSatisfy { $0.isEnabled }
        #expect(allTemplatesEnabled)

        // After unfreeze the listener can opt out; the next Share freezes a
        // fresh snapshot without the private note.
        sheet.includeNoteSwitch.setOn(false, animated: false)
        sheet.noteToggleChanged()
        #expect(sheet.lastRenderedModel?.includeNote == false)
        let plainPNG = try #require(sheet.latestRenderResult?.image.pngData())
        #expect(plainPNG != notedPNG)
        #expect(sheet.latestRenderResult?.renderedBodyText.contains(note) == false)

        sheet.shareImageTapped()
        try await Self.waitUntil { sheet.presentedViewController is UIActivityViewController }
        let shareToken = try #require(sheet.activeExportToken)
        #expect(shareToken != saveToken)
        let freshFrozen = try #require(sheet.frozenExportSnapshot)
        #expect(freshFrozen.model.includeNote == false)
        #expect(freshFrozen.pngData == plainPNG)
        #expect(freshFrozen.pngData != frozen.pngData)
        let activity = try #require(sheet.presentedViewController as? UIActivityViewController)
        activity.completionWithItemsHandler?(nil, false, nil, nil)
        activity.dismiss(animated: false)
        try await Self.waitUntil { !sheet.isExporting }
    }

    @Test("Double-tapping Share Image is exclusive and a stale completion cannot clear a newer freeze")
    func doubleTapShareImageIsExclusiveAndTokenOwned() async throws {
        let fixture = try await MomentsTestContextFixture.make()
        defer { fixture.cleanUp() }
        let mounted = try await Self.presentSheet(
            context: fixture.context,
            model: Self.model(),
            probe: ResolverProbe(),
            photoProbe: PhotoProbe()
        )
        defer { Self.tearDown(host: mounted.host, window: mounted.window, fixture: fixture) }
        let sheet = mounted.sheet
        let previewPNG = try #require(sheet.latestRenderResult?.image.pngData())

        // Two synchronous taps start exactly one operation.
        sheet.shareImageTapped()
        sheet.shareImageTapped()
        try await Self.waitUntil { sheet.presentedViewController is UIActivityViewController }
        let firstActivity = try #require(sheet.presentedViewController as? UIActivityViewController)
        let firstToken = try #require(sheet.activeExportToken)
        let firstFrozen = try #require(sheet.frozenExportSnapshot)
        #expect(firstFrozen.pngData == previewPNG)
        #expect(sheet.isExporting)

        // A third tap while presented is rejected without replacing the freeze.
        sheet.shareImageTapped()
        #expect(sheet.activeExportToken == firstToken)
        #expect(sheet.frozenExportSnapshot?.pngData == firstFrozen.pngData)

        let staleHandler = firstActivity.completionWithItemsHandler
        staleHandler?(nil, false, nil, nil)
        firstActivity.dismiss(animated: false)
        try await Self.waitUntil { !sheet.isExporting && sheet.presentedViewController == nil }

        sheet.shareImageTapped()
        try await Self.waitUntil { sheet.presentedViewController is UIActivityViewController }
        let secondActivity = try #require(sheet.presentedViewController as? UIActivityViewController)
        let secondToken = try #require(sheet.activeExportToken)
        #expect(secondToken != firstToken)
        let secondFrozen = try #require(sheet.frozenExportSnapshot)

        // A late completion callback from the earlier operation must not clear
        // the newer operation's freeze or re-enable controls early.
        staleHandler?(nil, false, nil, nil)
        try await Task.sleep(for: .milliseconds(80))
        #expect(sheet.isExporting)
        #expect(sheet.activeExportToken == secondToken)
        #expect(sheet.frozenExportSnapshot?.pngData == secondFrozen.pngData)
        #expect(!sheet.shareImageButton.isEnabled)

        secondActivity.completionWithItemsHandler?(nil, false, nil, nil)
        secondActivity.dismiss(animated: false)
        try await Self.waitUntil { !sheet.isExporting }
        #expect(sheet.frozenExportSnapshot == nil)
        #expect(sheet.shareImageButton.isEnabled)
    }

    @Test("Cancelling during Photos authorization does not start the Photos write")
    func cancelledAuthorizationDoesNotStartPhotoSave() async throws {
        let fixture = try await MomentsTestContextFixture.make()
        defer { fixture.cleanUp() }
        let photoProbe = PhotoProbe()
        photoProbe.status = .notDetermined
        photoProbe.requestedStatus = .authorized
        photoProbe.blockRequests = true
        let mounted = try await Self.presentSheet(
            context: fixture.context,
            model: Self.model(),
            probe: ResolverProbe(),
            photoProbe: photoProbe
        )
        defer { Self.tearDown(host: mounted.host, window: mounted.window, fixture: fixture) }
        let sheet = mounted.sheet

        sheet.saveTapped()
        try await Self.waitUntil { photoProbe.requestCount == 1 }
        await photoProbe.waitUntilRequestStarted()
        #expect(sheet.isExporting)
        #expect(sheet.frozenExportSnapshot != nil)
        #expect(photoProbe.saveCalls == 0)

        sheet.invalidateAndDismiss()
        try await Self.waitUntil { mounted.host.presentedViewController == nil }
        photoProbe.releaseRequest()
        try await Task.sleep(for: .milliseconds(150))
        #expect(photoProbe.saveCalls == 0, "invalidated authorization must not start Photos work")
        #expect(sheet.isInvalidated)
        #expect(!sheet.isExporting)
    }

    @Test("Late artwork arrival during an export renders once after unfreeze")
    func lateArtworkDuringExportRendersOnceAfterUnfreeze() async throws {
        let fixture = try await MomentsTestContextFixture.make()
        defer { fixture.cleanUp() }
        let artworkProbe = ArtworkLoaderProbe()
        let photoProbe = PhotoProbe()
        photoProbe.status = .authorized
        photoProbe.blockSaves = true
        var model = Self.model()
        model.artworkURL = "https://cdn.example.com/art.png"
        let mounted = try await Self.presentSheet(
            context: fixture.context,
            model: model,
            probe: ResolverProbe(),
            photoProbe: photoProbe,
            artworkLoader: { url in await artworkProbe.load(url) }
        )
        defer { Self.tearDown(host: mounted.host, window: mounted.window, fixture: fixture) }
        let sheet = mounted.sheet
        try await Self.waitUntil { artworkProbe.calls == 1 }
        await artworkProbe.waitForCall()
        let initialRenders = sheet.renderCount
        #expect(sheet.lastRenderedModel?.artwork == nil)

        sheet.saveTapped()
        try await Self.waitUntil { photoProbe.saveCalls == 1 }
        await photoProbe.waitUntilSaveStarted()

        artworkProbe.release(Self.solidImage(size: CGSize(width: 80, height: 80), color: .systemRed))
        try await Self.waitUntil { sheet.hasPendingPreviewRenderForTests }
        #expect(sheet.renderCount == initialRenders, "no preview render while export is frozen")
        #expect(sheet.lastRenderedModel?.artwork == nil)

        photoProbe.releaseSave()
        try await Self.waitUntil {
            !sheet.isExporting && sheet.lastRenderedModel?.artwork != nil
        }
        #expect(sheet.renderCount == initialRenders + 1, "pending changes render once after unfreeze")
        #expect(!sheet.hasPendingPreviewRenderForTests)
    }

    // MARK: - Photos permission

    @Test("Denied Photos access presents a clear English alert with an Open Settings action")
    func deniedPhotoAccessShowsSettingsAlert() async throws {
        let fixture = try await MomentsTestContextFixture.make()
        defer { fixture.cleanUp() }
        let photoProbe = PhotoProbe()
        photoProbe.status = .denied
        let mounted = try await Self.presentSheet(
            context: fixture.context,
            model: Self.model(),
            photoProbe: photoProbe
        )
        defer { Self.tearDown(host: mounted.host, window: mounted.window, fixture: fixture) }
        let sheet = mounted.sheet

        sheet.saveButton.sendActions(for: .touchUpInside)
        try await Self.waitUntil { sheet.presentedViewController is UIAlertController }
        let alert = try #require(sheet.presentedViewController as? UIAlertController)
        #expect(alert.title == "Allow Photos Access")
        #expect(alert.message?.contains("Settings") == true)
        #expect(alert.actions.map(\.title).contains("Open Settings"))
        #expect(alert.actions.map(\.title).contains("Cancel"))
        #expect(photoProbe.saveCalls == 0)
        #expect(photoProbe.openSettingsCalls == 0)
        #expect(sheet.frozenExportSnapshot == nil)
    }

    @Test("Not-determined Photos access requests add-only authorization and denies without saving")
    func notDeterminedPhotoAccessRequestsAuthorization() async throws {
        let fixture = try await MomentsTestContextFixture.make()
        defer { fixture.cleanUp() }
        let photoProbe = PhotoProbe()
        photoProbe.status = .notDetermined
        photoProbe.requestedStatus = .denied
        let mounted = try await Self.presentSheet(
            context: fixture.context,
            model: Self.model(),
            photoProbe: photoProbe
        )
        defer { Self.tearDown(host: mounted.host, window: mounted.window, fixture: fixture) }
        let sheet = mounted.sheet

        sheet.saveButton.sendActions(for: .touchUpInside)
        try await Self.waitUntil { sheet.presentedViewController is UIAlertController }
        #expect(photoProbe.requestCount == 1)
        #expect(photoProbe.saveCalls == 0)
        #expect((sheet.presentedViewController as? UIAlertController)?.actions.map(\.title).contains("Open Settings") == true)
    }

    // MARK: - Account switch

    private func assertMomentSheetDismissedOnTransition(
        from uid: String,
        to nextUID: String?,
        presentChild: (QuoteShareSheetViewController) async throws -> Void
    ) async throws {
        let fixture = try await MomentsTestContextFixture.make(uid: uid)
        defer { fixture.cleanUp() }
        let photoProbe = PhotoProbe()
        photoProbe.status = .denied
        let mounted = try await Self.presentSheet(
            context: fixture.context,
            model: Self.model(note: "Account A private note"),
            dismissOnAuthChange: true,
            probe: ResolverProbe(),
            photoProbe: photoProbe
        )
        let sheet = mounted.sheet
        try await presentChild(sheet)
        #expect(sheet.includeNoteSwitch.isOn == false)

        fixture.auth.setCurrentUID(nextUID)
        try await Self.waitUntil { mounted.host.presentedViewController == nil }
        #expect(sheet.isInvalidated == true)
        #expect(sheet.presentedViewController == nil, "any presented share/alert child must dismiss too")
        mounted.host.presentedViewController?.dismiss(animated: false)
        mounted.host.dismiss(animated: false)
        mounted.window.isHidden = true
        mounted.window.rootViewController = nil
    }

    @Test("Account A -> B dismisses a Moment sheet and its presented share activity synchronously")
    func accountSwitchDismissesMomentSheetWithActivity() async throws {
        try await assertMomentSheetDismissedOnTransition(from: "uid-A", to: "uid-B") { sheet in
            sheet.shareImageButton.sendActions(for: .touchUpInside)
            try await Self.waitUntil { sheet.presentedViewController is UIActivityViewController }
        }
    }

    @Test("Account A -> signed out dismisses a Moment sheet and its permission alert")
    func accountSwitchDismissesMomentSheetWithAlert() async throws {
        try await assertMomentSheetDismissedOnTransition(from: "uid-A", to: nil) { sheet in
            sheet.saveButton.sendActions(for: .touchUpInside)
            try await Self.waitUntil { sheet.presentedViewController is UIAlertController }
        }
    }
}
