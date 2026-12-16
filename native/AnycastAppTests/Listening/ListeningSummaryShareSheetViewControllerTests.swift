import Foundation
import Photos
import Testing
import UIKit
import AnycastKit
@testable import Anycast

/// Hosted checks for the listening summary share sheet: template switching,
/// frozen/exclusive exports, Photos permission handling, late artwork render
/// after unfreeze, and synchronous dismissal on account switch or clear.
@MainActor
struct ListeningSummaryShareSheetViewControllerTests {

    @MainActor
    final class SyncBox {
        var controller: ListeningSyncController?
    }

    nonisolated final class ResetSyncProtocol: URLProtocol, @unchecked Sendable {
        private struct State {
            var nextReset = false
            var generation = 1
            var requests = 0
        }

        private static let lock = NSLock()
        nonisolated(unsafe) private static var state = State()

        static func reset() {
            lock.lock()
            state = State()
            lock.unlock()
        }

        static func armReset() {
            lock.lock()
            state.nextReset = true
            lock.unlock()
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let response: ListeningSessionSyncResponse
            Self.lock.lock()
            Self.state.requests += 1
            if Self.state.nextReset {
                Self.state.nextReset = false
                Self.state.generation = 2
                let generation = Self.state.generation
                Self.lock.unlock()
                response = ListeningSessionSyncResponse(
                    resetRequired: true,
                    clearGeneration: generation,
                    serverTimeMs: 2,
                    acks: [],
                    nextCursor: 0,
                    hasMore: true,
                    sessions: []
                )
            } else {
                let generation = Self.state.generation
                Self.lock.unlock()
                response = ListeningSessionSyncResponse(
                    resetRequired: false,
                    clearGeneration: generation,
                    serverTimeMs: 1,
                    acks: [],
                    nextCursor: 1,
                    hasMore: false,
                    sessions: []
                )
            }
            let data = try! JSONEncoder().encode(response)
            let http = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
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

    private func makeModel(
        template: QuoteShareCardTemplate = .cover,
        shows: [ListeningSummaryTopShow] = []
    ) -> ListeningSummaryShareModel {
        let snapshot = ListeningTestSupport.snapshot(
            totalSeconds: 88_560,
            sessions: 31,
            dailyAverageSeconds: 2_880,
            topShows: shows.map {
                ListeningTopShow(
                    key: $0.key, title: $0.title, audibleSeconds: $0.seconds,
                    artworkURL: $0.artworkURL
                )
            }
        )
        var model = ListeningSummaryShareModel(
            snapshot: snapshot,
            periodTitle: "December 2026",
            template: template
        )
        model.topShows = shows
        return model
    }

    private func presentSheet(
        context: UIContext,
        model: ListeningSummaryShareModel,
        photoProbe: PhotoProbe? = nil,
        artworkLoader: ((String) async -> UIImage?)? = nil
    ) async throws -> (host: UIViewController, window: UIWindow, sheet: ListeningSummaryShareSheetViewController) {
        let host = UIViewController()
        let window = try ListeningTestSupport.makeSceneWindow()
        window.rootViewController = host
        host.view.layoutIfNeeded()
        let sheet = ListeningSummaryShareSheetViewController(
            context: context,
            model: model,
            artworkLoader: artworkLoader ?? { _ in nil },
            photoAccess: (photoProbe ?? PhotoProbe()).access()
        )
        host.present(sheet, animated: false)
        try await ListeningTestSupport.waitUntil { host.presentedViewController === sheet }
        sheet.loadViewIfNeeded()
        sheet.view.layoutIfNeeded()
        return (host, window, sheet)
    }

    private func closeMount(host: UIViewController, window: UIWindow) {
        host.presentedViewController?.dismiss(animated: false)
        host.dismiss(animated: false)
        window.isHidden = true
        window.rootViewController = nil
    }

    @Test("Template swatches switch templates and re-render the 1080×1350 preview")
    func templateSwatchesRender() async throws {
        let fixture = try await MomentsTestContextFixture.make(uid: "uid-A")
        defer { fixture.cleanUp() }
        let mounted = try await presentSheet(
            context: fixture.context, model: makeModel(shows: [
                ListeningSummaryTopShow(
                    key: "a", title: "Show A", artworkURL: nil, artwork: nil,
                    seconds: 3_600, hoursText: "1.0 hrs"
                ),
            ])
        )
        defer { closeMount(host: mounted.host, window: mounted.window) }
        let sheet = mounted.sheet
        #expect(sheet.templateButtons.count == 3)
        #expect(sheet.templateButtons[.cover]?.accessibilityLabel == "Cover")
        #expect(sheet.templateButtons[.paper]?.accessibilityLabel == "Paper")
        #expect(sheet.templateButtons[.ink]?.accessibilityLabel == "Ink")
        #expect(sheet.latestRenderResult?.image.cgImage?.width == 1080)
        #expect(sheet.latestRenderResult?.image.cgImage?.height == 1350)
        let coverPNG = try #require(sheet.latestRenderResult?.image.pngData())
        sheet.templateButtons[.paper]?.sendActions(for: .touchUpInside)
        #expect(sheet.lastRenderedModel?.template == .paper)
        #expect(sheet.latestRenderResult?.image.pngData() != coverPNG)
        #expect(sheet.renderCount == 2)
    }

    @Test("Share Image freezes the snapshot, is exclusive, and stale completions cannot clear a newer export")
    func shareExclusiveAndFrozen() async throws {
        let fixture = try await MomentsTestContextFixture.make(uid: "uid-A")
        defer { fixture.cleanUp() }
        let mounted = try await presentSheet(context: fixture.context, model: makeModel())
        defer { closeMount(host: mounted.host, window: mounted.window) }
        let sheet = mounted.sheet
        let previewPNG = try #require(sheet.latestRenderResult?.image.pngData())

        sheet.shareImageTapped()
        sheet.shareImageTapped()
        try await ListeningTestSupport.waitUntil {
            sheet.presentedViewController is UIActivityViewController
        }
        let firstActivity = try #require(sheet.presentedViewController as? UIActivityViewController)
        let firstToken = try #require(sheet.activeExportToken)
        let firstFrozen = try #require(sheet.frozenExportSnapshot)
        #expect(firstFrozen.pngData == previewPNG)
        #expect(firstFrozen.model.totalHoursText == "24.6 hrs")
        #expect(sheet.isExporting)
        #expect(!sheet.shareImageButton.isEnabled)
        #expect(!sheet.saveButton.isEnabled)
        #expect(sheet.templateButtons.values.allSatisfy { !$0.isEnabled })

        sheet.shareImageTapped()
        #expect(sheet.activeExportToken == firstToken)
        #expect(sheet.frozenExportSnapshot?.pngData == firstFrozen.pngData)

        let staleHandler = firstActivity.completionWithItemsHandler
        staleHandler?(nil, false, nil, nil)
        firstActivity.dismiss(animated: false)
        try await ListeningTestSupport.waitUntil { !sheet.isExporting && sheet.presentedViewController == nil }
        #expect(sheet.shareImageButton.isEnabled)

        sheet.shareImageTapped()
        try await ListeningTestSupport.waitUntil {
            sheet.presentedViewController is UIActivityViewController
        }
        let secondActivity = try #require(sheet.presentedViewController as? UIActivityViewController)
        let secondToken = try #require(sheet.activeExportToken)
        #expect(secondToken != firstToken)
        let secondFrozen = try #require(sheet.frozenExportSnapshot)

        staleHandler?(nil, false, nil, nil)
        try await Task.sleep(for: .milliseconds(80))
        #expect(sheet.isExporting)
        #expect(sheet.activeExportToken == secondToken)
        #expect(sheet.frozenExportSnapshot?.pngData == secondFrozen.pngData)

        secondActivity.completionWithItemsHandler?(nil, false, nil, nil)
        secondActivity.dismiss(animated: false)
        try await ListeningTestSupport.waitUntil { !sheet.isExporting }
        #expect(sheet.frozenExportSnapshot == nil)
    }

    @Test("Save is exclusive, blocks overlapping Share/Save, and rejects reentry until finished")
    func saveExclusiveBlocksShare() async throws {
        let fixture = try await MomentsTestContextFixture.make(uid: "uid-A")
        defer { fixture.cleanUp() }
        let photoProbe = PhotoProbe()
        photoProbe.status = .authorized
        photoProbe.blockSaves = true
        let mounted = try await presentSheet(
            context: fixture.context, model: makeModel(), photoProbe: photoProbe
        )
        defer { closeMount(host: mounted.host, window: mounted.window) }
        let sheet = mounted.sheet
        let previewPNG = try #require(sheet.latestRenderResult?.image.pngData())

        sheet.saveTapped()
        try await ListeningTestSupport.waitUntil {
            sheet.frozenExportSnapshot != nil && photoProbe.saveCalls == 1
        }
        await photoProbe.waitUntilSaveStarted()
        let saveToken = try #require(sheet.activeExportToken)
        let frozen = try #require(sheet.frozenExportSnapshot)
        #expect(frozen.pngData == previewPNG)
        #expect(sheet.isExporting)
        #expect(!sheet.shareImageButton.isEnabled)
        #expect(!sheet.saveButton.isEnabled)
        #expect(sheet.templateButtons.values.allSatisfy { !$0.isEnabled })
        #expect(sheet.renderCount == 1)

        sheet.shareImageTapped()
        sheet.saveTapped()
        try await Task.sleep(for: .milliseconds(80))
        #expect(sheet.presentedViewController == nil)
        #expect(sheet.activeExportToken == saveToken)
        #expect(sheet.frozenExportSnapshot?.pngData == frozen.pngData)
        #expect(photoProbe.saveCalls == 1)

        photoProbe.releaseSave()
        try await ListeningTestSupport.waitUntil { !sheet.isExporting && sheet.frozenExportSnapshot == nil }
        #expect(photoProbe.savedImages.count == 1)
        #expect(photoProbe.savedImages.first?.pngData() == frozen.pngData)
        #expect(sheet.shareImageButton.isEnabled)
        #expect(sheet.saveButton.isEnabled)
        #expect(sheet.templateButtons.values.allSatisfy { $0.isEnabled })
    }

    @Test("Denied Photos access shows a clear English alert offering Open Settings")
    func deniedPhotosAlert() async throws {
        let fixture = try await MomentsTestContextFixture.make(uid: "uid-A")
        defer { fixture.cleanUp() }
        let photoProbe = PhotoProbe()
        photoProbe.status = .denied
        let mounted = try await presentSheet(
            context: fixture.context, model: makeModel(), photoProbe: photoProbe
        )
        defer { closeMount(host: mounted.host, window: mounted.window) }
        let sheet = mounted.sheet

        sheet.saveButton.sendActions(for: .touchUpInside)
        try await ListeningTestSupport.waitUntil {
            sheet.presentedViewController is UIAlertController
        }
        let alert = try #require(sheet.presentedViewController as? UIAlertController)
        #expect(alert.title == "Allow Photos Access")
        #expect(alert.message?.contains("Settings") == true)
        #expect(alert.actions.map(\.title).contains("Open Settings"))
        #expect(alert.actions.map(\.title).contains("Cancel"))
        #expect(photoProbe.saveCalls == 0)
        #expect(sheet.frozenExportSnapshot == nil)
        #expect(!sheet.isExporting)
    }

    @Test("Cancelling during Photos authorization never starts the Photos write")
    func cancelledAuthorizationDoesNotWrite() async throws {
        let fixture = try await MomentsTestContextFixture.make(uid: "uid-A")
        defer { fixture.cleanUp() }
        let photoProbe = PhotoProbe()
        photoProbe.status = .notDetermined
        photoProbe.requestedStatus = .authorized
        photoProbe.blockRequests = true
        let mounted = try await presentSheet(
            context: fixture.context, model: makeModel(), photoProbe: photoProbe
        )
        defer { closeMount(host: mounted.host, window: mounted.window) }
        let sheet = mounted.sheet

        sheet.saveTapped()
        try await ListeningTestSupport.waitUntil { photoProbe.requestCount == 1 }
        await photoProbe.waitUntilRequestStarted()
        #expect(sheet.isExporting)
        #expect(sheet.frozenExportSnapshot != nil)
        #expect(photoProbe.saveCalls == 0)

        sheet.invalidateAndDismiss()
        try await ListeningTestSupport.waitUntil { mounted.host.presentedViewController == nil }
        photoProbe.releaseRequest()
        try await Task.sleep(for: .milliseconds(150))
        #expect(photoProbe.saveCalls == 0)
        #expect(sheet.isInvalidated)
        #expect(!sheet.isExporting)
    }

    @Test("Late artwork during an export renders exactly once after unfreeze")
    func lateArtworkRendersOnceAfterUnfreeze() async throws {
        let fixture = try await MomentsTestContextFixture.make(uid: "uid-A")
        defer { fixture.cleanUp() }
        let artworkProbe = ArtworkLoaderProbe()
        let photoProbe = PhotoProbe()
        photoProbe.status = .authorized
        photoProbe.blockSaves = true
        let show = ListeningSummaryTopShow(
            key: "art",
            title: "Art Show",
            artworkURL: "https://cdn.example.com/art.png",
            artwork: nil,
            seconds: 3_600,
            hoursText: "1.0 hrs"
        )
        let mounted = try await presentSheet(
            context: fixture.context,
            model: makeModel(shows: [show]),
            photoProbe: photoProbe,
            artworkLoader: { url in await artworkProbe.load(url) }
        )
        defer { closeMount(host: mounted.host, window: mounted.window) }
        let sheet = mounted.sheet
        try await ListeningTestSupport.waitUntil { artworkProbe.calls == 1 }
        await artworkProbe.waitForCall()
        let initialRenders = sheet.renderCount
        #expect(sheet.lastRenderedModel?.topShows.first?.artwork == nil)

        sheet.saveTapped()
        try await ListeningTestSupport.waitUntil { photoProbe.saveCalls == 1 }
        await photoProbe.waitUntilSaveStarted()

        artworkProbe.release(
            ListeningTestSupport.solidImage(
                size: CGSize(width: 80, height: 80), color: .systemRed
            )
        )
        try await ListeningTestSupport.waitUntil { sheet.hasPendingPreviewRenderForTests }
        #expect(sheet.renderCount == initialRenders)
        #expect(sheet.lastRenderedModel?.topShows.first?.artwork == nil)

        photoProbe.releaseSave()
        try await ListeningTestSupport.waitUntil {
            !sheet.isExporting && sheet.lastRenderedModel?.topShows.first?.artwork != nil
        }
        #expect(sheet.renderCount == initialRenders + 1)
        #expect(!sheet.hasPendingPreviewRenderForTests)
    }

    // MARK: - Account switch and clear isolation

    private func assertDismissedOnAuthTransition(
        from uid: String,
        to nextUID: String?,
        presentChild: (ListeningSummaryShareSheetViewController) async throws -> Void
    ) async throws {
        let fixture = try await MomentsTestContextFixture.make(uid: uid)
        defer { fixture.cleanUp() }
        let photoProbe = PhotoProbe()
        photoProbe.status = .denied
        let mounted = try await presentSheet(
            context: fixture.context,
            model: makeModel(shows: [
                ListeningSummaryTopShow(
                    key: "a", title: "Account A Show", artworkURL: nil, artwork: nil,
                    seconds: 3_600, hoursText: "1.0 hrs"
                ),
            ]),
            photoProbe: photoProbe
        )
        let sheet = mounted.sheet
        try await presentChild(sheet)
        fixture.auth.setCurrentUID(nextUID)
        try await ListeningTestSupport.waitUntil { mounted.host.presentedViewController == nil }
        #expect(sheet.isInvalidated)
        #expect(sheet.presentedViewController == nil)
        mounted.host.presentedViewController?.dismiss(animated: false)
        mounted.host.dismiss(animated: false)
        mounted.window.isHidden = true
        mounted.window.rootViewController = nil
    }

    @Test("Account A -> B dismisses the sheet and its presented activity")
    func accountSwitchDismissesWithActivity() async throws {
        try await assertDismissedOnAuthTransition(from: "uid-A", to: "uid-B") { sheet in
            sheet.shareImageTapped()
            try await ListeningTestSupport.waitUntil {
                sheet.presentedViewController is UIActivityViewController
            }
        }
    }

    @Test("Account A -> signed out dismisses the sheet and its Photos alert")
    func accountSwitchDismissesWithAlert() async throws {
        try await assertDismissedOnAuthTransition(from: "uid-A", to: nil) { sheet in
            sheet.saveTapped()
            try await ListeningTestSupport.waitUntil {
                sheet.presentedViewController is UIAlertController
            }
        }
    }

    @Test("Clearing listening data while presented dismisses the sheet and its child")
    func clearDismissesSheet() async throws {
        let fixture = try await MomentsTestContextFixture.make(uid: "uid-A")
        defer { fixture.cleanUp() }
        let mounted = try await presentSheet(context: fixture.context, model: makeModel())
        let sheet = mounted.sheet
        sheet.shareImageTapped()
        try await ListeningTestSupport.waitUntil {
            sheet.presentedViewController is UIActivityViewController
        }
        _ = try await fixture.database.listeningSessionRepository().purgeForClear(
            ownerScope: "uid-A", newClearGeneration: 1, cursor: 0
        )
        try await ListeningTestSupport.waitUntil { mounted.host.presentedViewController == nil }
        #expect(sheet.isInvalidated)
        #expect(sheet.presentedViewController == nil)
        mounted.host.dismiss(animated: false)
        mounted.window.isHidden = true
        mounted.window.rootViewController = nil
    }

    @Test("reset_required wipes rows, publishes clear, invalidates open sheet during Photos auth, and blocks export")
    func resetRequiredInvalidatesOpenSheetDuringPhotosAuthorization() async throws {
        ResetSyncProtocol.reset()
        let syncBox = SyncBox()
        let fixture = try await MomentsTestContextFixture.make(
            uid: "uid-A",
            apiProvider: { auth in
                let snapshot = auth.requestSnapshot
                return APIClient(
                    client: HTTPClient(protocolClasses: [ResetSyncProtocol.self]),
                    tokenProvider: { "token-uid-A" },
                    pinnedTokenProvider: { uid, _, _ in "token-\(uid)" },
                    pinnedGenerationProvider: { snapshot.current().generation }
                )
            },
            listeningSyncFactory: { database, api, auth in
                let controller = ListeningSyncController(
                    database: database, api: api, auth: auth
                )
                syncBox.controller = controller
                return controller
            }
        )
        defer { fixture.cleanUp() }
        let controller = try #require(syncBox.controller)
        await controller.start()
        try await ListeningTestSupport.waitUntil { controller.status == .synced }

        let rowID = UUID()
        let startedMs = Int64(Date().timeIntervalSince1970 * 1_000)
        let row = ListeningSessionRow(
            ownerScope: "uid-A",
            id: rowID.uuidString.lowercased(),
            state: .finalized,
            clearGeneration: 1,
            deviceId: "11111111-1111-4111-8111-111111111111",
            enclosureUrl: "https://example.test/ep.mp3",
            rssFeedUrl: "https://example.test/feed.xml",
            showTitle: "Show",
            episodeTitle: "Episode",
            startedAtMs: startedMs,
            endedAtMs: startedMs + 60_000,
            timezoneOffsetMinutes: 0,
            audibleSeconds: 60,
            playbackRate: 1,
            startPositionSeconds: 0,
            endPositionSeconds: 60,
            createdAtMs: startedMs
        )
        try await fixture.database.listeningSessionRepository().insertOrReplace(row)
        let initialRevision = controller.clearRevision

        let photoProbe = PhotoProbe()
        photoProbe.status = .notDetermined
        photoProbe.requestedStatus = .authorized
        photoProbe.blockRequests = true
        let mounted = try await presentSheet(
            context: fixture.context, model: makeModel(), photoProbe: photoProbe
        )
        let sheet = mounted.sheet
        defer { closeMount(host: mounted.host, window: mounted.window) }

        sheet.saveTapped()
        try await ListeningTestSupport.waitUntil { photoProbe.requestCount == 1 }
        await photoProbe.waitUntilRequestStarted()
        #expect(sheet.isExporting)
        #expect(sheet.frozenExportSnapshot != nil)

        ResetSyncProtocol.armReset()
        controller.requestSync()
        try await ListeningTestSupport.waitUntil {
            sheet.isInvalidated && mounted.host.presentedViewController == nil
        }
        #expect(controller.clearRevision == initialRevision + 1)
        #expect(sheet.frozenExportSnapshot == nil)
        #expect(!sheet.isExporting)
        #expect(try await fixture.database.listeningSessionRepository().fetch(
            ownerScope: "uid-A", id: rowID.uuidString.lowercased()
        ) == nil)

        // Finishing the suspended Photos authorization must not write.
        photoProbe.releaseRequest()
        try await Task.sleep(for: .milliseconds(150))
        #expect(photoProbe.saveCalls == 0)

        // No further export can start after reset invalidation.
        sheet.shareImageTapped()
        sheet.saveTapped()
        try await Task.sleep(for: .milliseconds(80))
        #expect(sheet.presentedViewController == nil)
        #expect(mounted.host.presentedViewController == nil)
        #expect(photoProbe.saveCalls == 0)

        try await ListeningTestSupport.waitUntil { controller.status == .synced }
    }
}
