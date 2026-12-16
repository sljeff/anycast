import Foundation
import Testing
import UIKit
import AnycastKit
@testable import Anycast

/// Always-reachable entry checks: the Library sheet keeps its Listening
/// summary row visible and tappable even when empty, scopes refreshes to the
/// active account with stale-load guards, and Settings links to Listening.
@MainActor
struct LibraryListeningEntryTests {

    @MainActor
    final class ValueBox<T> {
        var value: T
        init(_ value: T) { self.value = value }
    }

    @MainActor
    final class GatedMonthLoader {
        struct Call {
            let id = UUID()
            let scope: String
        }

        private(set) var calls: [Call] = []
        private var continuations: [UUID: CheckedContinuation<Int64, Error>] = [:]
        private var completed: [UUID: Result<Int64, Error>] = [:]
        private var waiters: [CheckedContinuation<Void, Never>] = []

        func load(scope: String) async throws -> Int64 {
            let call = Call(scope: scope)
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

        func complete(at index: Int, with seconds: Int64) {
            let id = calls[index].id
            if let continuation = continuations.removeValue(forKey: id) {
                continuation.resume(returning: seconds)
            } else {
                completed[id] = .success(seconds)
            }
        }
    }

    private func presentLibrary(
        fixture: MomentsTestContextFixture,
        loader: @escaping (String) async throws -> Int64
    ) async throws -> (host: UIViewController, window: UIWindow, sheet: LibrarySheetViewController, grid: UICollectionView) {
        let host = UIViewController()
        let window = try ListeningTestSupport.makeSceneWindow()
        window.rootViewController = host
        host.view.layoutIfNeeded()
        let sheet = LibrarySheetViewController(
            context: fixture.context,
            shows: [],
            database: fixture.database,
            momentRepository: fixture.repository,
            momentWriteQueue: fixture.writeQueue,
            listeningStatsLoader: loader
        )
        host.present(sheet, animated: false)
        try await ListeningTestSupport.waitUntil { host.presentedViewController === sheet }
        sheet.loadViewIfNeeded()
        sheet.view.layoutIfNeeded()
        let grid = try #require(
            sheet.view.subviews.compactMap { $0 as? UICollectionView }.first
        )
        return (host, window, sheet, grid)
    }

    @Test("Empty Library still shows and activates the Listening summary row")
    func emptyLibraryListeningRow() async throws {
        let fixture = try await MomentsTestContextFixture.make(uid: "uid-A")
        let scopes = ValueBox<[String]>([])
        let seconds = ValueBox<Int64>(88_560)
        let mounted = try await presentLibrary(fixture: fixture) { scope in
            scopes.value.append(scope)
            return seconds.value
        }
        defer {
            mounted.sheet.presentedViewController?.dismiss(animated: false)
            mounted.host.dismiss(animated: false)
            mounted.window.isHidden = true
            mounted.window.rootViewController = nil
            fixture.cleanUp()
        }
        let sheet = mounted.sheet
        let grid = mounted.grid
        try await ListeningTestSupport.waitUntil { sheet.listeningMonthSeconds == 88_560 }
        sheet.sheetPresentationController?.selectedDetentIdentifier = .large
        try await Task.sleep(for: .milliseconds(100))
        sheet.view.layoutIfNeeded()
        grid.layoutIfNeeded()
        grid.setContentOffset(
            CGPoint(x: 0, y: max(0, grid.contentSize.height - grid.bounds.height + grid.contentInset.bottom)),
            animated: false
        )
        grid.layoutIfNeeded()
        try await ListeningTestSupport.waitUntil {
            let texts = ListeningTestSupport.visibleTexts(in: sheet.view)
            return texts.contains("Listening") && texts.contains("24.6 hrs this month")
        }
        #expect(scopes.value.contains("uid-A"))
        let texts = ListeningTestSupport.visibleTexts(in: sheet.view)
        #expect(texts.contains("Shows you follow appear here."), "empty Library note is preserved")

        // Zero hours renders the no-activity copy.
        seconds.value = 0
        sheet.reloadListeningSummary()
        try await ListeningTestSupport.waitUntil {
            sheet.listeningMonthSeconds == 0
                && sheet.listeningSummaryText == "No listening activity yet"
        }
        sheet.view.layoutIfNeeded()
        grid.layoutIfNeeded()
        let zeroTexts = ListeningTestSupport.visibleTexts(in: sheet.view)
        #expect(zeroTexts.contains("Listening"))
        #expect(zeroTexts.contains("No listening activity yet"))

        // Activating the Listening summary row opens Listening.
        let listeningIndexPath = IndexPath(item: 0, section: 0)
        sheet.collectionView(grid, didSelectItemAt: listeningIndexPath)
        try await ListeningTestSupport.waitUntil {
            sheet.presentedViewController is ListeningViewController
        }
        #expect(sheet.presentedViewController is ListeningViewController)
    }

    @Test("Library summary stays scoped to the active owner and drops stale loads")
    func scopedStaleLoadIgnored() async throws {
        let fixture = try await MomentsTestContextFixture.make(uid: nil)
        let gate = GatedMonthLoader()
        let mounted = try await presentLibrary(fixture: fixture) { scope in
            try await gate.load(scope: scope)
        }
        defer {
            mounted.host.dismiss(animated: false)
            mounted.window.isHidden = true
            mounted.window.rootViewController = nil
            fixture.cleanUp()
        }
        let sheet = mounted.sheet
        try await gate.waitForCallCount(1)
        #expect(gate.calls[0].scope == "")

        fixture.auth.setCurrentUID("uid-A")
        #expect(sheet.listeningMonthSeconds == nil)
        #expect(sheet.listeningSummaryText == "")
        try await gate.waitForCallCount(2)
        #expect(gate.calls[1].scope == "uid-A")

        // The signed-out request finishing late must not leak into uid-A.
        gate.complete(at: 0, with: 88_560)
        try await Task.sleep(for: .milliseconds(120))
        #expect(sheet.listeningMonthSeconds == nil)
        #expect(sheet.listeningSummaryText == "")

        gate.complete(at: 1, with: 3_600)
        try await ListeningTestSupport.waitUntil {
            sheet.listeningMonthSeconds == 3_600
                && sheet.listeningSummaryText == "1.0 hrs this month"
        }
    }

    @Test("Library summary refreshes on clear, statistics toggle, and sign-out")
    func refreshesOnClearToggleAndSignOut() async throws {
        let fixture = try await MomentsTestContextFixture.make(uid: "uid-A")
        let seconds = ValueBox<Int64>(3_600)
        let scopes = ValueBox<[String]>([])
        let mounted = try await presentLibrary(fixture: fixture) { scope in
            scopes.value.append(scope)
            return seconds.value
        }
        defer {
            mounted.host.dismiss(animated: false)
            mounted.window.isHidden = true
            mounted.window.rootViewController = nil
            fixture.cleanUp()
        }
        let sheet = mounted.sheet
        try await ListeningTestSupport.waitUntil { sheet.listeningMonthSeconds == 3_600 }

        // Clear triggers a reload with the new zero value.
        seconds.value = 0
        _ = try await fixture.database.listeningSessionRepository().purgeForClear(
            ownerScope: "uid-A", newClearGeneration: 1, cursor: 0
        )
        try await ListeningTestSupport.waitUntil {
            sheet.listeningSummaryText == "No listening activity yet"
        }

        // Toggling the statistics setting triggers a reload too.
        seconds.value = 7_200
        try await fixture.database.listeningSessionRepository().setStatisticsEnabled(false)
        try await ListeningTestSupport.waitUntil {
            sheet.listeningSummaryText == "2.0 hrs this month"
        }

        // Sign out switches scope and reloads for the anonymous owner.
        seconds.value = 1_800
        fixture.auth.setCurrentUID(nil)
        try await ListeningTestSupport.waitUntil {
            sheet.listeningSummaryText == "0.5 hrs this month"
        }
        #expect(scopes.value.contains("uid-A"))
        #expect(scopes.value.contains(""))
    }

    @Test("Settings has a Listening navigation row that opens the Listening screen")
    func settingsListeningRowNavigates() async throws {
        #expect(SettingsPageModel.title(for: .listening) == "Listening")
        #expect(SettingsPageModel.sections(tier: .signedOut)
            .first { $0.header == "Listening" }?.rows.contains(.listening) == true)

        let fixture = try await MomentsTestContextFixture.make(uid: nil)
        defer {
            fixture.cleanUp()
        }
        let settings = SettingsViewController(context: fixture.context)
        let window = try ListeningTestSupport.mountRoot(settings)
        defer {
            settings.presentedViewController?.dismiss(animated: false)
            window.isHidden = true
            window.rootViewController = nil
        }
        settings.view.layoutIfNeeded()
        let grid = try #require(
            settings.view.subviews.compactMap { $0 as? UICollectionView }.first
        )
        grid.layoutIfNeeded()
        let sections = SettingsPageModel.sections(tier: .signedOut)
        let listeningSection = try #require(
            sections.firstIndex { $0.header == "Listening" }
        )
        let listeningItem = try #require(
            sections[listeningSection].rows.firstIndex(of: .listening)
        )
        settings.collectionView(
            grid, didSelectItemAt: IndexPath(item: listeningItem, section: listeningSection)
        )
        try await ListeningTestSupport.waitUntil {
            settings.presentedViewController is ListeningViewController
        }
        #expect(settings.presentedViewController is ListeningViewController)
    }

    @Test("Library drops the prior summary immediately on clear and ignores stale suspended loads")
    func clearDropsSuspendedSummary() async throws {
        let fixture = try await MomentsTestContextFixture.make(uid: "uid-A")
        let gate = GatedMonthLoader()
        let mounted = try await presentLibrary(fixture: fixture) { scope in
            try await gate.load(scope: scope)
        }
        defer {
            mounted.host.dismiss(animated: false)
            mounted.window.isHidden = true
            mounted.window.rootViewController = nil
            fixture.cleanUp()
        }
        let sheet = mounted.sheet
        try await gate.waitForCallCount(1)
        gate.complete(at: 0, with: 3_600)
        try await ListeningTestSupport.waitUntil {
            sheet.listeningSummaryText == "1.0 hrs this month"
        }

        // Suspend a refresh, then clear while it is in flight.
        sheet.reloadListeningSummary()
        try await gate.waitForCallCount(2)
        _ = try await fixture.database.listeningSessionRepository().purgeForClear(
            ownerScope: "uid-A", newClearGeneration: 1, cursor: 0
        )
        try await ListeningTestSupport.waitUntil { sheet.listeningMonthSeconds == nil }
        #expect(sheet.listeningSummaryText == "")
        sheet.view.layoutIfNeeded()
        #expect(!ListeningTestSupport.visibleTexts(in: sheet.view).contains("1.0 hrs this month"))

        try await gate.waitForCallCount(3)
        // The pre-clear suspended load landing late cannot restore numbers.
        gate.complete(at: 1, with: 88_560)
        try await Task.sleep(for: .milliseconds(120))
        #expect(sheet.listeningMonthSeconds == nil)
        #expect(sheet.listeningSummaryText == "")

        gate.complete(at: 2, with: 0)
        try await ListeningTestSupport.waitUntil {
            sheet.listeningSummaryText == "No listening activity yet"
        }
    }
}
