import Foundation
import Testing
import UIKit
import AnycastKit
@testable import Anycast

/// Hosted checks for the Listening screen and its entry points: signed-out
/// local banner, paused/empty states, stale async load rejection on window
/// and account switches, and frozen share presentation.
@MainActor
struct ListeningViewControllerTests {

    @MainActor
    final class SyncBox {
        var controller: ListeningSyncController?
    }

    @MainActor
    final class ValueBox<T> {
        var value: T
        init(_ value: T) { self.value = value }
    }

    @MainActor
    final class GatedStatsLoader {
        struct Call {
            let id = UUID()
            let scope: String
            let window: ListeningStatsWindow
        }

        private(set) var calls: [Call] = []
        private var continuations: [UUID: CheckedContinuation<ListeningStatsSnapshot, Error>] = [:]
        private var completed: [UUID: Result<ListeningStatsSnapshot, Error>] = [:]
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func load(scope: String, window: ListeningStatsWindow) async throws -> ListeningStatsSnapshot {
            let call = Call(scope: scope, window: window)
            calls.append(call)
            let pending = waiters
            waiters.removeAll()
            pending.forEach { $0.resume() }
            return try await withCheckedThrowingContinuation { continuation in
                if let result = completed.removeValue(forKey: call.id) {
                    continuation.resume(with: result)
                } else {
                    continuations[call.id] = continuation
                }
            }
        }

        func waitForCallCount(_ count: Int) async {
            while calls.count < count {
                await withCheckedContinuation { waiters.append($0) }
            }
        }

        func complete(at index: Int, with snapshot: ListeningStatsSnapshot) {
            let id = calls[index].id
            if let continuation = continuations.removeValue(forKey: id) {
                continuation.resume(returning: snapshot)
            } else {
                completed[id] = .success(snapshot)
            }
        }
    }

    private let now = ListeningTestSupport.utcDate(2026, 12, 15)
    private let utc = ListeningTestSupport.utc
    private let calendar = ListeningTestSupport.utcCalendar

    private func makeController(
        fixture: MomentsTestContextFixture,
        statsLoader: @escaping ListeningViewController.StatsLoader,
        artworkLoader: @escaping ListeningViewController.ArtworkLoader = { _ in nil },
        onOpenSettings: (() -> Void)? = nil
    ) -> ListeningViewController {
        let fixedNow = now
        let cal = calendar
        let zone = utc
        return ListeningViewController(
            context: fixture.context,
            database: fixture.database,
            statsLoader: statsLoader,
            artworkLoader: artworkLoader,
            now: { fixedNow },
            calendar: cal,
            timeZone: zone,
            onOpenSettings: onOpenSettings
        )
    }

    @Test("Signed-out banner sits above real anonymous stats; empty and paused states are explicit")
    func signedOutBannerStatsEmptyAndPaused() async throws {
        // Signed-out with local anonymous stats: banner + full cards.
        let fixture = try await MomentsTestContextFixture.make(uid: nil)
        let snapshot = ListeningTestSupport.snapshot(
            window: .month,
            totalSeconds: 88_560,
            sessions: 31,
            dailyAverageSeconds: 48 * 60,
            hourly: Array(repeating: Int64(0), count: 20) + [300, 400, 50, 100],
            topShows: [
                ListeningTopShow(
                    key: "url:https://example.test/feed.xml",
                    title: "The Local Show",
                    audibleSeconds: 7_200,
                    artworkURL: nil
                ),
            ]
        )
        let controller = makeController(fixture: fixture, statsLoader: { _, _ in snapshot })
        let window = try ListeningTestSupport.mountRoot(controller)
        try await ListeningTestSupport.waitUntil {
            !controller.isLoadingStats && controller.model != nil
        }
        controller.view.layoutIfNeeded()
        let texts = ListeningTestSupport.visibleTexts(in: controller.view)
        #expect(texts.contains("Listening"))
        #expect(texts.contains("Saved on this iPhone only"))
        #expect(texts.contains("Sign in to back up your listening history and sync across devices."))
        #expect(ListeningTestSupport.button(in: controller.view, labeled: "Sign In") != nil)
        #expect(texts.contains("December 2026"))
        #expect(texts.contains("24.6 hrs"))
        #expect(texts.contains("4 episodes · avg 48 min/day"))
        #expect(texts.contains("Completed"))
        #expect(texts.contains("Active Streak"))
        #expect(texts.contains("Listening Rhythm"))
        #expect(texts.contains("Top Shows"))
        #expect(texts.contains("Evening · 20:00–22:00"))
        #expect(texts.contains("The Local Show"))
        #expect(controller.displayedOwnerScope == "")
        window.isHidden = true
        window.rootViewController = nil
        fixture.cleanUp()

        // Empty state in a fresh context.
        let emptyFixture = try await MomentsTestContextFixture.make(uid: "uid-A")
        let emptyController = makeController(fixture: emptyFixture, statsLoader: { _, window in
            ListeningStatsSnapshot.empty(window: window)
        })
        let emptyWindow = try ListeningTestSupport.mountRoot(emptyController)
        try await ListeningTestSupport.waitUntil {
            !emptyController.isLoadingStats && emptyController.model != nil
        }
        emptyController.view.layoutIfNeeded()
        let emptyTexts = ListeningTestSupport.visibleTexts(in: emptyController.view)
        #expect(emptyTexts.contains("Play an episode to see your listening stats here."))
        #expect(!emptyTexts.contains("Completed"))
        emptyWindow.isHidden = true
        emptyWindow.rootViewController = nil
        emptyFixture.cleanUp()

        // Paused state with the Settings button wired.
        let pausedFixture = try await MomentsTestContextFixture.make(uid: "uid-A")
        try await pausedFixture.database.listeningSessionRepository()
            .setStatisticsEnabled(false)
        let opened = ValueBox(false)
        let pausedLoads = ValueBox(0)
        let pausedController = makeController(
            fixture: pausedFixture,
            statsLoader: { _, _ in
                pausedLoads.value += 1
                return ListeningTestSupport.snapshot()
            },
            onOpenSettings: { opened.value = true }
        )
        let pausedWindow = try ListeningTestSupport.mountRoot(pausedController)
        try await ListeningTestSupport.waitUntil {
            pausedController.model?.isPaused == true && pausedController.pausedState != nil
        }
        pausedController.view.layoutIfNeeded()
        let pausedTexts = ListeningTestSupport.visibleTexts(in: pausedController.view)
        #expect(pausedTexts.contains("Listening statistics are paused"))
        let openSettings = try #require(
            ListeningTestSupport.button(in: pausedController.view, identifier: "listening-open-settings")
        )
        openSettings.sendActions(for: .touchUpInside)
        #expect(opened.value)
        #expect(pausedLoads.value == 0, "paused state must not load or expose stats")
        pausedWindow.isHidden = true
        pausedWindow.rootViewController = nil
        pausedFixture.cleanUp()
    }

    @Test("Signed-in state hides the signed-out banner and derives its strip from sync")
    func signedInStripAndNoBanner() async throws {
        let box = SyncBox()
        let fixture = try await MomentsTestContextFixture.make(
            uid: "uid-A",
            listeningSyncFactory: { database, api, auth in
                let sync = ListeningSyncController(database: database, api: api, auth: auth)
                box.controller = sync
                return sync
            }
        )
        defer { fixture.cleanUp() }
        let sync = try #require(box.controller)
        _ = await sync.setStatisticsEnabled(false)
        let controller = makeController(fixture: fixture, statsLoader: { _, _ in
            ListeningTestSupport.snapshot()
        })
        let window = try ListeningTestSupport.mountRoot(controller)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await ListeningTestSupport.waitUntil {
            controller.model?.isPaused == true && controller.syncStrip != nil
        }
        controller.view.layoutIfNeeded()
        let texts = ListeningTestSupport.visibleTexts(in: controller.view)
        #expect(!texts.contains("Saved on this iPhone only"))
        #expect(texts.contains("Sync paused"))
        #expect(!texts.contains("Synced to your account"))
    }

    @Test("Stale async loads are ignored after a window switch")
    func staleWindowLoadIgnored() async throws {
        let fixture = try await MomentsTestContextFixture.make(uid: "uid-A")
        defer { fixture.cleanUp() }
        let gate = GatedStatsLoader()
        let controller = makeController(fixture: fixture) { scope, window in
            try await gate.load(scope: scope, window: window)
        }
        let window = try ListeningTestSupport.mountRoot(controller)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await gate.waitForCallCount(1)
        #expect(gate.calls[0].window == .month)
        #expect(gate.calls[0].scope == "uid-A")
        #expect(!controller.shareButton.isEnabled, "Share waits for a resolved snapshot")

        controller.selectWindow(.sevenDays)
        try await gate.waitForCallCount(2)
        #expect(gate.calls[1].window == .sevenDays)
        #expect(!controller.shareButton.isEnabled, "Share stays gated while the new window resolves")
        gate.complete(
            at: 1,
            with: ListeningTestSupport.snapshot(
                window: .sevenDays, totalSeconds: 7_200, sessions: 2,
                completed: 1, played: 2, completionRate: 0.5
            )
        )
        try await ListeningTestSupport.waitUntil {
            controller.displayedSnapshot?.window == .sevenDays
                && controller.model?.totalHoursText == "2.0 hrs"
        }
        #expect(controller.shareButton.isEnabled)

        // The older month response arrives late with a distinct total and
        // must not overwrite the selected 7D snapshot.
        gate.complete(
            at: 0,
            with: ListeningTestSupport.snapshot(window: .month, totalSeconds: 88_560, sessions: 31)
        )
        try await Task.sleep(for: .milliseconds(120))
        #expect(controller.selectedWindow == .sevenDays)
        #expect(controller.displayedSnapshot?.window == .sevenDays)
        #expect(controller.displayedSnapshot?.totalAudibleSeconds == 7_200)
        #expect(controller.model?.totalHoursText == "2.0 hrs")
        #expect(controller.model?.episodeSummaryText.hasPrefix("2 episodes") == true)
    }

    @Test("Stale async loads are ignored after an account switch and previous numbers clear immediately")
    func staleAccountLoadIgnored() async throws {
        let fixture = try await MomentsTestContextFixture.make(uid: "uid-A")
        defer { fixture.cleanUp() }
        let gate = GatedStatsLoader()
        let controller = makeController(fixture: fixture) { scope, window in
            try await gate.load(scope: scope, window: window)
        }
        let window = try ListeningTestSupport.mountRoot(controller)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await gate.waitForCallCount(1)
        #expect(gate.calls[0].scope == "uid-A")
        #expect(!controller.shareButton.isEnabled)

        fixture.auth.setCurrentUID("uid-B")
        #expect(controller.displayedSnapshot == nil, "previous account's snapshot clears immediately")
        #expect(controller.model == nil)
        #expect(!controller.shareButton.isEnabled)
        try await gate.waitForCallCount(2)
        #expect(gate.calls[1].scope == "uid-B")

        // Account A's late result must be dropped.
        gate.complete(
            at: 0,
            with: ListeningTestSupport.snapshot(totalSeconds: 88_560, sessions: 31)
        )
        try await Task.sleep(for: .milliseconds(120))
        #expect(controller.displayedSnapshot == nil)
        #expect(controller.model == nil)

        gate.complete(
            at: 1,
            with: ListeningTestSupport.snapshot(totalSeconds: 3_600, sessions: 1)
        )
        try await ListeningTestSupport.waitUntil {
            controller.model?.totalHoursText == "1.0 hrs"
        }
        #expect(controller.displayedOwnerScope == "uid-B")
        #expect(controller.displayedSnapshot?.totalSessions == 1)
        #expect(controller.shareButton.isEnabled)
    }

    @Test("Share presents a frozen summary sheet for the selected period")
    func sharePresentsFrozenSummary() async throws {
        let fixture = try await MomentsTestContextFixture.make(uid: nil)
        let snapshot = ListeningTestSupport.snapshot(
            totalSeconds: 88_560,
            sessions: 31,
            topShows: [ListeningTopShow(key: "a", title: "Show A", audibleSeconds: 7_200)]
        )
        let controller = makeController(fixture: fixture, statsLoader: { _, _ in snapshot })
        let window = try ListeningTestSupport.mountRoot(controller)
        defer {
            controller.presentedViewController?.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
            fixture.cleanUp()
        }
        try await ListeningTestSupport.waitUntil {
            !controller.isLoadingStats && controller.model != nil
        }
        #expect(controller.shareButton.isEnabled)
        controller.shareButton.sendActions(for: .touchUpInside)
        try await ListeningTestSupport.waitUntil {
            controller.presentedViewController is ListeningSummaryShareSheetViewController
        }
        let sheet = try #require(
            controller.presentedViewController as? ListeningSummaryShareSheetViewController
        )
        sheet.loadViewIfNeeded()
        try await ListeningTestSupport.waitUntil { sheet.latestRenderResult != nil }
        #expect(sheet.lastRenderedModel?.periodTitle == "December 2026")
        #expect(sheet.lastRenderedModel?.totalHoursText == "24.6 hrs")
        #expect(sheet.latestRenderResult?.image.cgImage?.width == 1080)
        #expect(sheet.latestRenderResult?.image.cgImage?.height == 1350)
    }

    @Test("Clear during a suspended reload drops old stats immediately and keeps Share gated until resolved")
    func clearDropsSuspendedReloadAndBlocksStaleShare() async throws {
        let fixture = try await MomentsTestContextFixture.make(uid: "uid-A")
        defer { fixture.cleanUp() }
        let gate = GatedStatsLoader()
        let controller = makeController(fixture: fixture) { scope, window in
            try await gate.load(scope: scope, window: window)
        }
        let window = try ListeningTestSupport.mountRoot(controller)
        defer {
            controller.presentedViewController?.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }
        try await gate.waitForCallCount(1)
        gate.complete(
            at: 0,
            with: ListeningTestSupport.snapshot(totalSeconds: 88_560, sessions: 31)
        )
        try await ListeningTestSupport.waitUntil {
            controller.model?.totalHoursText == "24.6 hrs"
        }
        #expect(controller.shareButton.isEnabled)

        // Suspend an ordinary refresh, then clear while it is in flight.
        controller.reloadStats()
        try await gate.waitForCallCount(2)
        _ = try await fixture.database.listeningSessionRepository().purgeForClear(
            ownerScope: "uid-A", newClearGeneration: 1, cursor: 0
        )
        try await ListeningTestSupport.waitUntil {
            controller.displayedSnapshot == nil && controller.model == nil
        }
        #expect(!controller.shareButton.isEnabled)
        controller.view.layoutIfNeeded()
        let droppedTexts = ListeningTestSupport.visibleTexts(in: controller.view)
        #expect(!droppedTexts.contains("24.6 hrs"))
        controller.shareButton.sendActions(for: .touchUpInside)
        #expect(controller.presentedViewController == nil, "Share cannot reopen pre-clear stats")

        // The coalesced post-clear reload is now suspended too.
        try await gate.waitForCallCount(3)
        // A stale pre-clear response landing late is ignored.
        gate.complete(
            at: 1,
            with: ListeningTestSupport.snapshot(totalSeconds: 88_560, sessions: 31)
        )
        try await Task.sleep(for: .milliseconds(120))
        #expect(controller.displayedSnapshot == nil)
        #expect(controller.model == nil)
        #expect(!controller.shareButton.isEnabled)

        // Only the real post-clear result resolves the screen and Share.
        gate.complete(
            at: 2,
            with: ListeningStatsSnapshot.empty(window: .month)
        )
        try await ListeningTestSupport.waitUntil {
            controller.displayedSnapshot != nil && controller.model?.isEmpty == true
                && !controller.isLoadingStats
        }
        #expect(controller.model?.totalHoursText == "0.0 hrs")
        #expect(controller.shareButton.isEnabled)
        controller.shareButton.sendActions(for: .touchUpInside)
        try await ListeningTestSupport.waitUntil {
            controller.presentedViewController is ListeningSummaryShareSheetViewController
        }
        let sheet = try #require(
            controller.presentedViewController as? ListeningSummaryShareSheetViewController
        )
        sheet.loadViewIfNeeded()
        #expect(sheet.lastRenderedModel?.totalHoursText == "0.0 hrs")
    }

    @Test("A real resolved empty result enables Share for the clean zero-state card")
    func resolvedEmptyResultEnablesShare() async throws {
        let fixture = try await MomentsTestContextFixture.make(uid: "uid-A")
        defer { fixture.cleanUp() }
        let gate = GatedStatsLoader()
        let controller = makeController(fixture: fixture) { scope, window in
            try await gate.load(scope: scope, window: window)
        }
        let window = try ListeningTestSupport.mountRoot(controller)
        defer {
            controller.presentedViewController?.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }
        try await gate.waitForCallCount(1)
        #expect(!controller.shareButton.isEnabled, "no invented zero snapshot while unresolved")
        gate.complete(at: 0, with: ListeningStatsSnapshot.empty(window: .month))
        try await ListeningTestSupport.waitUntil {
            controller.displayedSnapshot != nil && !controller.isLoadingStats
        }
        controller.view.layoutIfNeeded()
        #expect(controller.model?.isEmpty == true)
        #expect(controller.model?.totalHoursText == "0.0 hrs")
        #expect(controller.model?.episodeSummaryText == "0 episodes · avg 0 min/day")
        #expect(controller.shareButton.isEnabled)
        let texts = ListeningTestSupport.visibleTexts(in: controller.view)
        #expect(texts.contains("Play an episode to see your listening stats here."))
        #expect(!texts.contains("24.6 hrs"))

        controller.shareButton.sendActions(for: .touchUpInside)
        try await ListeningTestSupport.waitUntil {
            controller.presentedViewController is ListeningSummaryShareSheetViewController
        }
        let sheet = try #require(
            controller.presentedViewController as? ListeningSummaryShareSheetViewController
        )
        sheet.loadViewIfNeeded()
        #expect(sheet.lastRenderedModel?.periodTitle == "December 2026")
        #expect(sheet.lastRenderedModel?.totalHoursText == "0.0 hrs")
        #expect(sheet.lastRenderedModel?.episodeSummaryText.hasPrefix("0 episodes") == true)
    }

    @Test("Disabling statistics gates Share and clears the resolved snapshot")
    func pausedStateGatesShare() async throws {
        let fixture = try await MomentsTestContextFixture.make(uid: "uid-A")
        defer { fixture.cleanUp() }
        let controller = makeController(fixture: fixture) { _, _ in
            ListeningTestSupport.snapshot(totalSeconds: 88_560, sessions: 31)
        }
        let window = try ListeningTestSupport.mountRoot(controller)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await ListeningTestSupport.waitUntil {
            controller.model != nil && !controller.isLoadingStats
        }
        #expect(controller.shareButton.isEnabled)
        try await fixture.database.listeningSessionRepository().setStatisticsEnabled(false)
        try await ListeningTestSupport.waitUntil {
            controller.model?.isPaused == true
        }
        #expect(controller.displayedSnapshot == nil)
        #expect(!controller.shareButton.isEnabled)
    }

    @Test("VoiceOver gets meaningful chart descriptions instead of a raw bar count")
    func chartAccessibilityForVoiceOver() async throws {
        let fixture = try await MomentsTestContextFixture.make(uid: "uid-A")
        defer { fixture.cleanUp() }
        let snapshot = ListeningTestSupport.snapshot(
            totalSeconds: 10_800,
            sessions: 2,
            hourly: Array(repeating: Int64(0), count: 20) + [300, 400, 0, 0],
            buckets: [
                ListeningStatsBar(key: "2026-12-14", label: "12-14", audibleSeconds: 7_200),
                ListeningStatsBar(key: "2026-12-15", label: "12-15", audibleSeconds: 3_600),
            ]
        )
        let controller = makeController(fixture: fixture) { _, _ in snapshot }
        let window = try ListeningTestSupport.mountRoot(controller)
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        try await ListeningTestSupport.waitUntil {
            controller.model != nil && !controller.isLoadingStats
        }
        controller.view.layoutIfNeeded()
        let charts = ListeningTestSupport.allViews(in: controller.view)
            .compactMap { $0 as? ListeningBarChartView }
        let trend = try #require(
            charts.first { $0.accessibilityLabel?.contains("Listening trend") == true }
        )
        let trendValue = try #require(trend.accessibilityValue)
        #expect(trendValue.contains("12-14: 2.0 hrs"))
        #expect(trendValue.contains("12-15: 1.0 hrs"))
        #expect(trendValue.contains("Total 3.0 hrs"))
        #expect(!trendValue.contains("2 bars"))

        let rhythm = try #require(
            charts.first { $0.accessibilityLabel == "24-hour listening rhythm" }
        )
        let rhythmValue = try #require(rhythm.accessibilityValue)
        #expect(rhythmValue.contains("Peak window Evening · 20:00–22:00"))
        #expect(rhythmValue.contains("20:00: 0.1 hrs"))
        #expect(!rhythmValue.contains("24 bars"))

        let heroCard = ListeningTestSupport.allViews(in: controller.view)
            .first { $0.accessibilityIdentifier == "listening-hero-card" }
        let rhythmCard = ListeningTestSupport.allViews(in: controller.view)
            .first { $0.accessibilityIdentifier == "listening-rhythm-card" }
        #expect(heroCard?.isAccessibilityElement == false)
        #expect(rhythmCard?.isAccessibilityElement == false)
    }
}
