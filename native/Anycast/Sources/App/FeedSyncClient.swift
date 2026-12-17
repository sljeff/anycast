import Foundation
import UIKit
import os
import AnycastKit

/// Runs one Inbox sync round using `POST /api/v2/feeds/sync`, plus bounded
/// single-source direct fallbacks and short foreground rechecks for answers
/// that are still `pending`.
///
/// The client keeps a single main sync round in flight, pins every await and
/// write transaction to `(uid, authGeneration)` plus a process-local round
/// validity token, commits each response page in one GRDB transaction, and
/// never deletes a cursor before a direct refresh commits successfully.
@MainActor
final class FeedSyncClient {

    struct Outcome: Equatable {
        var changed: Bool = false
        var subscriptionsChanged: Bool = false
        var usedDirectFetch: Bool = false
        var responseReceived: Bool = false
    }

    private struct AuthPin: Equatable, Sendable {
        let uid: String?
        let generation: UInt64
    }

    /// Invalidated on a new round, sign-out/account switch or backgrounding;
    /// passed into GRDB write transactions so stale direct saves roll back.
    private nonisolated final class RoundValidity: @unchecked Sendable {
        private let lock = NSLock()
        private var valid = true

        var isValid: Bool {
            lock.lock()
            defer { lock.unlock() }
            return valid
        }

        func invalidate() {
            lock.lock()
            valid = false
            lock.unlock()
        }

        var guardClosure: @Sendable () -> Bool {
            { [self] in self.isValid }
        }
    }

    private struct DirectSaveResult: Sendable {
        var episodesSaved = false
        var subscriptionsSaved = false
    }

    private struct PageResult {
        let response: FeedSyncResponse?
        let isPayloadTooLarge: Bool
        let openedAvailabilityCircuit: Bool
        let shouldStop: Bool
        let isStale: Bool
        let isCancelled: Bool
    }

    private struct QueueBatch {
        let urls: [String]
        let isFeaturesOnly: Bool
    }

    private struct QueueRunResult {
        var outcome = Outcome()
        var activeSnapshots: [String: FeedSyncSubscriptionSnapshot]
        var directOnlyURLs: [String] = []
        var pendingURLs: [String] = []
        var disabledResponse: FeedSyncResponse?
        var openedAvailabilityCircuit = false
        var stoppedWithError = false
        var cancelledOrStale = false
    }

    private struct PendingRecheckResult {
        var remainingPendingURLs: [String]
        var subscriptions: [String]
    }

    let database: AppDatabase
    let api: APIClient
    let auth: AuthController
    let fetcher: RSSFetcher
    let featureFlags: FeatureFlags
    let appVersion: String
    private let now: @MainActor () -> Date
    private let foregroundProvider: @MainActor () -> Bool
    private let maxPagesPerRound: Int
    private let maxRoundDuration: TimeInterval
    private let availabilityFailureThreshold: Int
    private let availabilityCooldownSeconds: TimeInterval
    private let pendingRecheckDelays: [TimeInterval]

    private var uidObserverToken: UUID?
    private var observedUID: String?
    private var mainSyncInFlight = false
    private var availabilityFailures = 0
    private var circuitOpenUntilMs: Int64?
    private var retryAfterUntilMs: Int64?
    private var pendingRecheckTask: Task<Void, Never>?
    private var activeRounds: [UUID: RoundValidity] = [:]
    private var pendingRoundID: UUID?

    // MARK: - Test seams

    /// Invoked after the identity read and before response-derived writes.
    var afterIdentityReadHookForTesting: (@MainActor () async -> Void)?
    /// Invoked immediately before one page's batched merge transaction.
    var beforeMergeHookForTesting: (@MainActor (_ rssFeedURLs: [String]) async -> Void)?
    /// Invoked after a direct-save auth pre-check and before the transaction.
    var afterDirectSavePrecheckHookForTesting: (@MainActor () async -> Void)?
    /// Invoked before a direct refresh begins.
    var beforeDirectFetchHookForTesting: (@MainActor (_ urls: [String]) async -> Void)?
    /// Invoked before each main-round sync page request (zero-based).
    var beforePageRequestHookForTesting: (@MainActor (_ pageIndex: Int, _ urls: [String]) async -> Void)?
    /// Injectable sleep used by pending short rechecks.
    var pendingRecheckSleep: @MainActor (TimeInterval) async throws -> Void = { delay in
        try await Task.sleep(nanoseconds: UInt64(max(0, min(delay, 3_600)) * 1_000_000_000))
    }

    /// Called after each committed page or pending recheck updates local data.
    var onPageCommitted: (@MainActor (_ changed: Bool, _ subscriptionsChanged: Bool) -> Void)?

    init(
        database: AppDatabase,
        api: APIClient,
        auth: AuthController,
        fetcher: RSSFetcher,
        featureFlags: FeatureFlags = FeatureFlags(),
        appVersion: String = FeedSyncRequest.currentAppVersion,
        now: @escaping @MainActor () -> Date = Date.init,
        foregroundProvider: @escaping @MainActor () -> Bool = {
            UIApplication.shared.applicationState != .background
        },
        maxPagesPerRound: Int = 96,
        maxRoundDuration: TimeInterval = 60,
        availabilityFailureThreshold: Int = 3,
        availabilityCooldownSeconds: TimeInterval = 300,
        pendingRecheckDelays: [TimeInterval] = [2, 5, 15]
    ) {
        self.database = database
        self.api = api
        self.auth = auth
        self.fetcher = fetcher
        self.featureFlags = featureFlags
        self.appVersion = appVersion
        self.now = now
        self.foregroundProvider = foregroundProvider
        self.maxPagesPerRound = max(1, maxPagesPerRound)
        self.maxRoundDuration = max(0.001, maxRoundDuration)
        self.availabilityFailureThreshold = max(1, availabilityFailureThreshold)
        self.availabilityCooldownSeconds = availabilityCooldownSeconds
        self.pendingRecheckDelays = pendingRecheckDelays
        self.observedUID = auth.currentUID
        self.uidObserverToken = auth.addUIDObserver { [weak self] uid in
            self?.handleIdentityChange(uid: uid)
        }
    }

    isolated deinit {
        if let uidObserverToken {
            auth.removeUIDObserver(uidObserverToken)
        }
    }

    // MARK: - Identity, round validity & auth guards

    private func nowEpochMilliseconds() -> Int64 {
        Int64((now().timeIntervalSince1970 * 1_000).rounded())
    }

    private func normalizedUID(_ uid: String?) -> String? {
        guard let uid, !uid.isEmpty else { return nil }
        return uid
    }

    private func isCurrent(_ pin: AuthPin) -> Bool {
        normalizedUID(auth.currentUID) == pin.uid && auth.authGeneration == pin.generation
    }

    /// Thread-safe guard passed into GRDB write transactions so a session
    /// change while the write is queued still suppresses it.
    private func authGuard(for pin: AuthPin) -> @Sendable () -> Bool {
        let snapshot = auth.requestSnapshot
        return {
            let current = snapshot.current()
            let currentUID = current.uid.flatMap { $0.isEmpty ? nil : $0 }
            return currentUID == pin.uid && current.generation == pin.generation
        }
    }

    private func makeRound() -> (UUID, RoundValidity) {
        let id = UUID()
        let validity = RoundValidity()
        activeRounds[id] = validity
        return (id, validity)
    }

    private func finishRound(_ id: UUID) {
        activeRounds.removeValue(forKey: id)
        if pendingRoundID == id { pendingRoundID = nil }
    }

    private func invalidateAllRounds() {
        for validity in activeRounds.values {
            validity.invalidate()
        }
        activeRounds.removeAll()
        pendingRoundID = nil
    }

    private func handleIdentityChange(uid: String?) {
        let previous = observedUID
        observedUID = uid
        if uid == nil || (previous != nil && previous != uid) {
            featureFlags.clear()
        } else {
            featureFlags.handleIdentityChange(uid: uid)
        }
        cancelPendingRechecks()
        invalidateAllRounds()
        availabilityFailures = 0
        circuitOpenUntilMs = nil
        retryAfterUntilMs = nil
    }

    /// Backgrounding invalidates the active round and pending rechecks so no
    /// in-flight direct save can commit or delete a cursor afterwards.
    func handleApplicationDidEnterBackground() {
        cancelPendingRechecks()
        invalidateAllRounds()
    }

    // MARK: - Public entry point

    /// One complete Inbox sync round. The authoritative subscription/cursor/
    /// lifecycle snapshot is always read in one GRDB transaction.
    func performSync(subscriptions provided: [SubscriptionRow]? = nil) async -> Outcome {
        _ = provided
        guard !mainSyncInFlight else { return Outcome() }
        mainSyncInFlight = true
        defer { mainSyncInFlight = false }
        cancelPendingRechecks()
        invalidateAllRounds()

        let pin = AuthPin(uid: normalizedUID(auth.currentUID), generation: auth.authGeneration)
        let (roundID, roundValidity) = makeRound()
        defer { finishRound(roundID) }
        return await withTaskCancellationHandler {
            await self.performSyncBody(
                pin: pin,
                roundID: roundID,
                roundValidity: roundValidity
            )
        } onCancel: {
            roundValidity.invalidate()
        }
    }

    private func performSyncBody(
        pin: AuthPin,
        roundID: UUID,
        roundValidity: RoundValidity
    ) async -> Outcome {
        let snapshots: [FeedSyncSubscriptionSnapshot]
        do {
            snapshots = try await database.feedRepository().syncSnapshot()
        } catch {
            return Outcome()
        }
        guard isCurrent(pin), !Task.isCancelled, roundValidity.isValid else { return Outcome() }
        let snapshotMap = snapshotsByURL(snapshots)

        guard let uid = pin.uid else {
            return await directFallbackAll(
                snapshots: snapshotMap,
                orderedURLs: snapshots.compactMap { snapshotURL($0) },
                authPin: pin,
                roundValidity: roundValidity,
                responseReceived: false
            )
        }
        return await performSignedInRound(
            snapshots: snapshots,
            snapshotMap: snapshotMap,
            uid: uid,
            pin: pin,
            roundID: roundID,
            roundValidity: roundValidity
        )
    }

    private var isForeground: Bool {
        foregroundProvider()
    }

    private func snapshotURL(_ snapshot: FeedSyncSubscriptionSnapshot) -> String? {
        guard let url = snapshot.subscription.rssFeedUrl, !url.isEmpty else { return nil }
        return url
    }

    private func snapshotsByURL(
        _ snapshots: [FeedSyncSubscriptionSnapshot]
    ) -> [String: FeedSyncSubscriptionSnapshot] {
        var map: [String: FeedSyncSubscriptionSnapshot] = [:]
        for snapshot in snapshots {
            guard let url = snapshotURL(snapshot) else { continue }
            if map[url] == nil { map[url] = snapshot }
        }
        return map
    }

    // MARK: - Pending short recheck

    func cancelPendingRechecks() {
        pendingRecheckTask?.cancel()
        pendingRecheckTask = nil
        if let pendingRoundID, let validity = activeRounds[pendingRoundID] {
            validity.invalidate()
            activeRounds.removeValue(forKey: pendingRoundID)
        }
        pendingRoundID = nil
    }

    private func schedulePendingRechecks(urls: [String], pin: AuthPin) {
        cancelPendingRechecks()
        guard !urls.isEmpty,
              let uid = pin.uid,
              isCurrent(pin),
              isForeground,
              !Task.isCancelled
        else { return }

        let delays = pendingRecheckDelays
        let initialURLs = urls
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            var remaining = initialURLs
            for delay in delays {
                guard !Task.isCancelled, !remaining.isEmpty else { break }
                do {
                    try await self.pendingRecheckSleep(delay)
                } catch {
                    break
                }
                guard !Task.isCancelled,
                      self.isCurrent(pin),
                      self.isForeground,
                      !self.mainSyncInFlight,
                      let currentUID = self.normalizedUID(self.auth.currentUID),
                      currentUID == uid
                else { break }
                let result = await self.performPendingRecheck(urls: remaining, pin: pin)
                if Task.isCancelled { break }
                guard self.isCurrent(pin), self.isForeground else { break }
                remaining = result.remainingPendingURLs
                if remaining.isEmpty { break }
            }
        }
        pendingRecheckTask = task
    }

    private func performPendingRecheck(
        urls: [String],
        pin: AuthPin
    ) async -> PendingRecheckResult {
        guard isCurrent(pin), let uid = pin.uid, isForeground, !Task.isCancelled,
              !mainSyncInFlight
        else {
            return PendingRecheckResult(remainingPendingURLs: [], subscriptions: [])
        }
        if let retryUntil = retryAfterUntilMs, nowEpochMilliseconds() < retryUntil {
            // Never clear or bypass an unexpired Retry-After window.
            return PendingRecheckResult(remainingPendingURLs: [], subscriptions: [])
        }
        let snapshots: [FeedSyncSubscriptionSnapshot]
        do {
            snapshots = try await database.feedRepository().syncSnapshot()
        } catch {
            return PendingRecheckResult(remainingPendingURLs: [], subscriptions: [])
        }
        guard isCurrent(pin), !Task.isCancelled else {
            return PendingRecheckResult(remainingPendingURLs: [], subscriptions: [])
        }
        let snapshotMap = snapshotsByURL(snapshots)
        let activeURLs = urls.filter { snapshotMap[$0] != nil }
        guard !activeURLs.isEmpty else {
            return PendingRecheckResult(remainingPendingURLs: [], subscriptions: [])
        }

        let (roundID, roundValidity) = makeRound()
        pendingRoundID = roundID
        defer { finishRound(roundID) }
        let batches = chunk(activeURLs, size: FeedSyncRequest.maxFeedsPerRequest).map {
            QueueBatch(urls: $0, isFeaturesOnly: false)
        }
        let run = await processQueue(
            initialBatches: batches,
            initialSnapshots: snapshotMap,
            pin: pin,
            uid: uid,
            roundValidity: roundValidity,
            countsAvailability: false,
            isPendingRecheck: true,
            hooksEnabled: false,
            pageLimit: maxPagesPerRound,
            durationLimit: maxRoundDuration
        )
        if run.disabledResponse != nil {
            // Pending short rechecks only refresh feature flags and stop.
            // The normal disabled fallback for the full library belongs to
            // the next main round, never to this pending-only probe.
            return PendingRecheckResult(remainingPendingURLs: [], subscriptions: activeURLs)
        }
        guard !run.cancelledOrStale, isCurrent(pin), !Task.isCancelled,
              roundValidity.isValid
        else {
            return PendingRecheckResult(remainingPendingURLs: [], subscriptions: activeURLs)
        }
        if !run.directOnlyURLs.isEmpty {
            let directURLs = run.directOnlyURLs.filter { run.activeSnapshots[$0] != nil }
            if !directURLs.isEmpty {
                let direct = await runDirectFetch(
                    urls: directURLs,
                    snapshots: run.activeSnapshots,
                    authPin: pin,
                    roundValidity: roundValidity
                )
                guard isCurrent(pin), !Task.isCancelled, roundValidity.isValid else {
                    return PendingRecheckResult(remainingPendingURLs: [], subscriptions: activeURLs)
                }
                if direct.changed || direct.subscriptionsChanged {
                    onPageCommitted?(direct.changed, direct.subscriptionsChanged)
                }
            }
        }
        if run.stoppedWithError || run.openedAvailabilityCircuit {
            return PendingRecheckResult(remainingPendingURLs: [], subscriptions: activeURLs)
        }
        let remaining = run.pendingURLs.filter { run.activeSnapshots[$0] != nil }
        return PendingRecheckResult(remainingPendingURLs: remaining, subscriptions: activeURLs)
    }

    // MARK: - Signed-in round

    private func performSignedInRound(
        snapshots: [FeedSyncSubscriptionSnapshot],
        snapshotMap: [String: FeedSyncSubscriptionSnapshot],
        uid: String,
        pin: AuthPin,
        roundID: UUID,
        roundValidity: RoundValidity
    ) async -> Outcome {
        _ = roundID
        var outcome = Outcome()
        let nowMs = nowEpochMilliseconds()

        if let retryUntil = retryAfterUntilMs, nowMs < retryUntil {
            let boundaryURLs = snapshots.compactMap(snapshotURL).filter {
                FeedSyncURLBoundary.requiresDirectFetch($0)
            }
            if !boundaryURLs.isEmpty {
                let direct = await runDirectFetch(
                    urls: boundaryURLs,
                    snapshots: snapshotMap,
                    authPin: pin,
                    roundValidity: roundValidity
                )
                guard isCurrent(pin), !Task.isCancelled, roundValidity.isValid else {
                    return Outcome()
                }
                outcome.usedDirectFetch = true
                outcome.changed = direct.changed
                outcome.subscriptionsChanged = direct.subscriptionsChanged
            }
            return outcome
        }
        if let openUntil = circuitOpenUntilMs, nowMs < openUntil {
            return await directFallbackAll(
                snapshots: snapshotMap,
                orderedURLs: snapshots.compactMap(snapshotURL),
                authPin: pin,
                roundValidity: roundValidity,
                responseReceived: false
            )
        }

        var localBoundaryURLs: [String] = []
        var syncURLs: [String] = []
        for snapshot in snapshots {
            guard let url = snapshotURL(snapshot) else { continue }
            if FeedSyncURLBoundary.requiresDirectFetch(url) {
                localBoundaryURLs.append(url)
            } else {
                syncURLs.append(url)
            }
        }

        let initialBatches: [QueueBatch]
        if syncURLs.isEmpty {
            initialBatches = [QueueBatch(urls: [], isFeaturesOnly: true)]
        } else {
            initialBatches = chunk(syncURLs, size: FeedSyncRequest.maxFeedsPerRequest).map {
                QueueBatch(urls: $0, isFeaturesOnly: false)
            }
        }
        let run = await processQueue(
            initialBatches: initialBatches,
            initialSnapshots: snapshotMap,
            pin: pin,
            uid: uid,
            roundValidity: roundValidity,
            countsAvailability: true,
            isPendingRecheck: false,
            hooksEnabled: true,
            pageLimit: maxPagesPerRound,
            durationLimit: maxRoundDuration
        )
        outcome = run.outcome
        var didWholeRoundDirect = false

        if !run.cancelledOrStale, isCurrent(pin), !Task.isCancelled, roundValidity.isValid {
            if run.disabledResponse != nil {
                let pendingSet = Set(run.pendingURLs)
                let direct = await directFallbackAll(
                    snapshots: run.activeSnapshots,
                    orderedURLs: snapshots.compactMap(snapshotURL)
                        .filter { run.activeSnapshots[$0] != nil && !pendingSet.contains($0) },
                    authPin: pin,
                    roundValidity: roundValidity,
                    responseReceived: true
                )
                guard isCurrent(pin), !Task.isCancelled, roundValidity.isValid else {
                    return outcome
                }
                outcome.changed = outcome.changed || direct.changed
                outcome.subscriptionsChanged = outcome.subscriptionsChanged
                    || direct.subscriptionsChanged
                outcome.usedDirectFetch = outcome.usedDirectFetch || direct.usedDirectFetch
                outcome.responseReceived = outcome.responseReceived || direct.responseReceived
                didWholeRoundDirect = true
            } else if run.openedAvailabilityCircuit {
                let direct = await directFallbackAll(
                    snapshots: run.activeSnapshots,
                    orderedURLs: snapshots.compactMap(snapshotURL)
                        .filter { run.activeSnapshots[$0] != nil },
                    authPin: pin,
                    roundValidity: roundValidity,
                    responseReceived: run.outcome.responseReceived
                )
                guard isCurrent(pin), !Task.isCancelled, roundValidity.isValid else {
                    return outcome
                }
                outcome.changed = outcome.changed || direct.changed
                outcome.subscriptionsChanged = outcome.subscriptionsChanged
                    || direct.subscriptionsChanged
                outcome.usedDirectFetch = outcome.usedDirectFetch || direct.usedDirectFetch
                outcome.responseReceived = outcome.responseReceived || direct.responseReceived
                didWholeRoundDirect = true
            }
        }

        if !didWholeRoundDirect,
           !run.cancelledOrStale,
           isCurrent(pin),
           !Task.isCancelled,
           roundValidity.isValid {
            var directURLs: [String] = []
            for url in localBoundaryURLs + run.directOnlyURLs
            where run.activeSnapshots[url] != nil && !directURLs.contains(url) {
                directURLs.append(url)
            }
            if !directURLs.isEmpty {
                let direct = await runDirectFetch(
                    urls: directURLs,
                    snapshots: run.activeSnapshots,
                    authPin: pin,
                    roundValidity: roundValidity
                )
                guard isCurrent(pin), !Task.isCancelled, roundValidity.isValid else {
                    return outcome
                }
                outcome.usedDirectFetch = true
                outcome.changed = outcome.changed || direct.changed
                outcome.subscriptionsChanged = outcome.subscriptionsChanged
                    || direct.subscriptionsChanged
                if direct.changed || direct.subscriptionsChanged {
                    onPageCommitted?(direct.changed, direct.subscriptionsChanged)
                }
            }
        }

        if !didWholeRoundDirect,
           !run.stoppedWithError,
           !run.cancelledOrStale,
           isCurrent(pin),
           !Task.isCancelled,
           roundValidity.isValid {
            let activePending = run.pendingURLs.filter { run.activeSnapshots[$0] != nil }
            if !activePending.isEmpty {
                schedulePendingRechecks(urls: activePending, pin: pin)
            }
        }
        return outcome
    }

    // MARK: - Bounded page queue

    private func processQueue(
        initialBatches: [QueueBatch],
        initialSnapshots: [String: FeedSyncSubscriptionSnapshot],
        pin: AuthPin,
        uid: String,
        roundValidity: RoundValidity,
        countsAvailability: Bool,
        isPendingRecheck: Bool,
        hooksEnabled: Bool,
        pageLimit: Int,
        durationLimit: TimeInterval
    ) async -> QueueRunResult {
        var result = QueueRunResult(activeSnapshots: initialSnapshots)
        var activeSnapshots = initialSnapshots
        var queue = initialBatches
        var pageCount = 0
        let roundStart = now()

        while !queue.isEmpty {
            if Task.isCancelled || !isCurrent(pin) || !roundValidity.isValid {
                result.stoppedWithError = true
                result.cancelledOrStale = true
                break
            }
            if let retryUntil = retryAfterUntilMs, nowEpochMilliseconds() < retryUntil {
                result.stoppedWithError = true
                break
            }
            if pageCount >= pageLimit
                || now().timeIntervalSince(roundStart) > durationLimit {
                result.stoppedWithError = true
                break
            }
            let batch = queue.removeFirst()
            let requestedURLs: [String]
            let requestFeeds: [FeedSyncRequestFeed]
            if batch.isFeaturesOnly {
                requestedURLs = []
                requestFeeds = []
            } else {
                let activeURLs = batch.urls.filter { activeSnapshots[$0] != nil }
                guard !activeURLs.isEmpty else { continue }
                requestFeeds = activeURLs.compactMap { url in
                    guard let snapshot = activeSnapshots[url] else { return nil }
                    return FeedSyncRequestFeed(
                        url: url,
                        syncCursor: snapshot.syncCursor,
                        sincePubDateMs: snapshot.subscription.lastUpdated
                    )
                }
                requestedURLs = requestFeeds.map(\.url)
                guard !requestedURLs.isEmpty else { continue }
            }
            let requestSnapshots: [String: FeedSyncSubscriptionSnapshot] = Dictionary(
                uniqueKeysWithValues: requestedURLs.compactMap { url in
                    activeSnapshots[url].map { (url, $0) }
                }
            )
            if hooksEnabled {
                await beforePageRequestHookForTesting?(pageCount, requestedURLs)
                if Task.isCancelled || !isCurrent(pin) || !roundValidity.isValid {
                    result.stoppedWithError = true
                    result.cancelledOrStale = true
                    break
                }
            }
            if let retryUntil = retryAfterUntilMs, nowEpochMilliseconds() < retryUntil {
                result.stoppedWithError = true
                break
            }
            pageCount += 1
            let page = await requestPage(
                feeds: requestFeeds,
                pin: pin,
                uid: uid,
                pageIndex: pageCount - 1,
                countsAvailability: countsAvailability
            )
            if page.isStale || page.isCancelled {
                result.stoppedWithError = true
                result.cancelledOrStale = true
                break
            }
            if page.isPayloadTooLarge {
                if batch.isFeaturesOnly || requestedURLs.isEmpty {
                    result.stoppedWithError = true
                    break
                }
                if requestedURLs.count > 1 {
                    let half = max(1, requestedURLs.count / 2)
                    let left = Array(requestedURLs[..<half])
                    let right = Array(requestedURLs[half...])
                    queue.insert(contentsOf: [
                        QueueBatch(urls: left, isFeaturesOnly: false),
                        QueueBatch(urls: right, isFeaturesOnly: false),
                    ], at: 0)
                } else {
                    // A single source whose URL alone exceeds the request cap
                    // is terminal for this round; no direct fallback.
                    activeSnapshots.removeValue(forKey: requestedURLs[0])
                }
                continue
            }
            if page.openedAvailabilityCircuit {
                result.openedAvailabilityCircuit = true
                result.stoppedWithError = true
                break
            }
            if page.shouldStop || page.response == nil {
                result.stoppedWithError = true
                break
            }
            let response = page.response!
            if response.status == .disabled {
                guard isCurrent(pin), !Task.isCancelled, roundValidity.isValid else {
                    result.stoppedWithError = true
                    result.cancelledOrStale = true
                    break
                }
                featureFlags.replace(response.features, ownerUID: uid)
                result.outcome.responseReceived = true
                result.disabledResponse = response
                result.stoppedWithError = true
                break
            }

            let identities = (try? await database.feedRepository().identityKeys()) ?? .empty
            if hooksEnabled {
                await afterIdentityReadHookForTesting?()
            }
            guard isCurrent(pin), !Task.isCancelled, roundValidity.isValid else {
                result.stoppedWithError = true
                result.cancelledOrStale = true
                break
            }
            var cursorMap: [String: String] = [:]
            var tokenMap: [String: UInt64] = [:]
            var activeSubscriptions: [SubscriptionRow] = []
            activeSubscriptions.reserveCapacity(activeSnapshots.count)
            for snapshot in activeSnapshots.values {
                guard let url = snapshotURL(snapshot) else { continue }
                activeSubscriptions.append(snapshot.subscription)
                if let cursor = snapshot.syncCursor { cursorMap[url] = cursor }
                tokenMap[url] = snapshot.lifecycleToken
            }
            let plan = FeedSyncPlan.plan(
                response: response,
                requestedURLs: requestedURLs,
                subscriptions: activeSubscriptions,
                existingEnclosureURLs: identities.enclosureUrls,
                existingGuidKeys: identities.guidKeys,
                existingSyncCursors: cursorMap,
                existingLifecycleTokens: tokenMap,
                nowEpochMilliseconds: nowEpochMilliseconds()
            )
            guard !plan.isMalformed else {
                result.stoppedWithError = true
                break
            }
            featureFlags.replace(plan.featureFlags, ownerUID: uid)
            result.outcome.responseReceived = true
            for url in plan.directFetchURLs where !result.directOnlyURLs.contains(url) {
                result.directOnlyURLs.append(url)
            }
            for url in plan.pendingURLs where !result.pendingURLs.contains(url) {
                result.pendingURLs.append(url)
            }

            var appliedByURL: [String: FeedSyncAppliedMerge] = [:]
            if !plan.merges.isEmpty {
                if hooksEnabled {
                    await beforeMergeHookForTesting?(plan.merges.map(\.rssFeedUrl))
                    if Task.isCancelled || !isCurrent(pin) || !roundValidity.isValid {
                        result.stoppedWithError = true
                        result.cancelledOrStale = true
                        break
                    }
                }
                do {
                    let applied = try await database.feedRepository().applySyncMerges(
                        plan.merges,
                        isRoundStillValid: roundValidity.guardClosure,
                        authGuard: authGuard(for: pin)
                    )
                    guard isCurrent(pin), !Task.isCancelled, roundValidity.isValid else {
                        result.stoppedWithError = true
                        result.cancelledOrStale = true
                        break
                    }
                    for item in applied.applied {
                        appliedByURL[item.rssFeedUrl] = item
                        activeSnapshots[item.rssFeedUrl] = FeedSyncSubscriptionSnapshot(
                            subscription: item.subscription,
                            syncCursor: item.syncCursor,
                            lifecycleToken: item.lifecycleToken
                        )
                    }
                    let appliedSet = Set(applied.appliedURLs)
                    for merge in plan.merges where !appliedSet.contains(merge.rssFeedUrl) {
                        activeSnapshots.removeValue(forKey: merge.rssFeedUrl)
                    }
                    if !applied.applied.isEmpty {
                        result.outcome.changed = true
                        result.outcome.subscriptionsChanged = true
                        onPageCommitted?(true, true)
                    }
                } catch {
                    result.stoppedWithError = true
                    break
                }
            }

            // Refresh the active subscription snapshot after every page and
            // drop any source removed or externally replaced mid-round.
            let freshSnapshots: [FeedSyncSubscriptionSnapshot]
            do {
                freshSnapshots = try await database.feedRepository().syncSnapshot()
            } catch {
                result.stoppedWithError = true
                break
            }
            guard isCurrent(pin), !Task.isCancelled, roundValidity.isValid else {
                result.stoppedWithError = true
                result.cancelledOrStale = true
                break
            }
            let freshByURL = snapshotsByURL(freshSnapshots)
            var reconciled: [String: FeedSyncSubscriptionSnapshot] = [:]
            reconciled.reserveCapacity(activeSnapshots.count)
            for (url, active) in activeSnapshots {
                if let fresh = freshByURL[url],
                   fresh.lifecycleToken == active.lifecycleToken {
                    reconciled[url] = fresh
                }
            }
            activeSnapshots = reconciled

            if !response.hasMore { continue }
            let continuation = plan.continuationURLs.filter { activeSnapshots[$0] != nil }
            if continuation.isEmpty { continue }

            var progressed = Set(continuation) != Set(requestedURLs)
            for merge in plan.merges where merge.hasMore {
                guard let applied = appliedByURL[merge.rssFeedUrl] else { continue }
                let oldCursor = requestSnapshots[merge.rssFeedUrl]?.syncCursor ?? nil
                if let newCursor = applied.syncCursor, newCursor != oldCursor {
                    progressed = true
                }
            }
            if !progressed {
                if continuation.count <= 1 {
                    // Terminate only this single non-progressing source; other
                    // queued batches/chunks continue independently.
                    activeSnapshots.removeValue(forKey: continuation[0])
                    continue
                }
                let half = max(1, continuation.count / 2)
                let left = Array(continuation[..<half])
                let right = Array(continuation[half...])
                queue.insert(contentsOf: [
                    QueueBatch(urls: left, isFeaturesOnly: false),
                    QueueBatch(urls: right, isFeaturesOnly: false),
                ], at: 0)
            } else {
                queue.insert(QueueBatch(urls: continuation, isFeaturesOnly: false), at: 0)
            }
        }
        result.activeSnapshots = activeSnapshots
        return result
    }

    private func chunk(_ urls: [String], size: Int) -> [[String]] {
        guard !urls.isEmpty else { return [] }
        let step = max(1, size)
        return stride(from: 0, to: urls.count, by: step).map {
            Array(urls[$0..<min($0 + step, urls.count)])
        }
    }

    // MARK: - Page request

    private func requestPage(
        feeds: [FeedSyncRequestFeed],
        pin: AuthPin,
        uid: String,
        pageIndex: Int,
        countsAvailability: Bool
    ) async -> PageResult {
        guard isCurrent(pin), !Task.isCancelled else {
            return PageResult(
                response: nil,
                isPayloadTooLarge: false,
                openedAvailabilityCircuit: false,
                shouldStop: true,
                isStale: !isCurrent(pin),
                isCancelled: Task.isCancelled
            )
        }
        if let retryUntil = retryAfterUntilMs, nowEpochMilliseconds() < retryUntil {
            return stoppedPageResult()
        }
        do {
            let response = try await api.syncFeedsV2(
                expectedUID: uid,
                expectedGeneration: pin.generation,
                appVersion: appVersion,
                feeds: feeds
            )
            guard isCurrent(pin) else { return stalePageResult() }
            guard !Task.isCancelled else { return cancelledPageResult() }
            if countsAvailability { recordAvailabilitySuccess() }
            return PageResult(
                response: response,
                isPayloadTooLarge: false,
                openedAvailabilityCircuit: false,
                shouldStop: false,
                isStale: false,
                isCancelled: false
            )
        } catch let error as APIClient.APIError {
            if error == .uidMismatch { return stalePageResult() }
            guard isCurrent(pin) else { return stalePageResult() }
            if Task.isCancelled { return cancelledPageResult() }
            if error == .credentialUnavailable { return stoppedPageResult() }
            if error == .invalidJSON {
                if countsAvailability { recordAvailabilitySuccess() }
                return stoppedPageResult()
            }
            if error == .network {
                if countsAvailability && pageIndex == 0 {
                    let opened = recordAvailabilityFailure()
                    return PageResult(
                        response: nil,
                        isPayloadTooLarge: false,
                        openedAvailabilityCircuit: opened,
                        shouldStop: true,
                        isStale: false,
                        isCancelled: false
                    )
                }
                return stoppedPageResult()
            }
            return stoppedPageResult()
        } catch let error as V2Error {
            guard isCurrent(pin) else { return stalePageResult() }
            if Task.isCancelled { return cancelledPageResult() }
            if error.status == 413 {
                if countsAvailability { recordAvailabilitySuccess() }
                return PageResult(
                    response: nil,
                    isPayloadTooLarge: true,
                    openedAvailabilityCircuit: false,
                    shouldStop: true,
                    isStale: false,
                    isCancelled: false
                )
            }
            if error.status == 401
                || error.status == 403
                || error.status == 409
                || error.code == "ACCOUNT_DELETING" {
                if countsAvailability { recordAvailabilitySuccess() }
                return stoppedPageResult()
            }
            if error.status == 429 {
                if countsAvailability { recordAvailabilitySuccess() }
                if let retryAfter = error.retryAfterSeconds {
                    setRetryAfter(retryAfter)
                }
                return stoppedPageResult()
            }
            if error.status >= 500 {
                if let retryAfter = error.retryAfterSeconds {
                    setRetryAfter(retryAfter)
                    if countsAvailability && pageIndex == 0 {
                        _ = recordAvailabilityFailure()
                    }
                    return stoppedPageResult()
                }
                if countsAvailability && pageIndex == 0 {
                    let opened = recordAvailabilityFailure()
                    return PageResult(
                        response: nil,
                        isPayloadTooLarge: false,
                        openedAvailabilityCircuit: opened,
                        shouldStop: true,
                        isStale: false,
                        isCancelled: false
                    )
                }
                return stoppedPageResult()
            }
            if countsAvailability { recordAvailabilitySuccess() }
            if let retryAfter = error.retryAfterSeconds {
                setRetryAfter(retryAfter)
            }
            return stoppedPageResult()
        } catch {
            guard isCurrent(pin) else { return stalePageResult() }
            if Task.isCancelled || error is CancellationError {
                return cancelledPageResult()
            }
            if let clientError = error as? HTTPClient.ClientError {
                if case .cancelled = clientError {
                    return cancelledPageResult()
                }
                if case .network = clientError {
                    if countsAvailability && pageIndex == 0 {
                        let opened = recordAvailabilityFailure()
                        return PageResult(
                            response: nil,
                            isPayloadTooLarge: false,
                            openedAvailabilityCircuit: opened,
                            shouldStop: true,
                            isStale: false,
                            isCancelled: false
                        )
                    }
                    return stoppedPageResult()
                }
            }
            if let urlError = error as? URLError {
                if urlError.code == .cancelled { return cancelledPageResult() }
                if countsAvailability && pageIndex == 0 {
                    let opened = recordAvailabilityFailure()
                    return PageResult(
                        response: nil,
                        isPayloadTooLarge: false,
                        openedAvailabilityCircuit: opened,
                        shouldStop: true,
                        isStale: false,
                        isCancelled: false
                    )
                }
                return stoppedPageResult()
            }
            return stoppedPageResult()
        }
    }

    private func stoppedPageResult() -> PageResult {
        PageResult(
            response: nil,
            isPayloadTooLarge: false,
            openedAvailabilityCircuit: false,
            shouldStop: true,
            isStale: false,
            isCancelled: false
        )
    }

    private func stalePageResult() -> PageResult {
        PageResult(
            response: nil,
            isPayloadTooLarge: false,
            openedAvailabilityCircuit: false,
            shouldStop: true,
            isStale: true,
            isCancelled: false
        )
    }

    private func cancelledPageResult() -> PageResult {
        PageResult(
            response: nil,
            isPayloadTooLarge: false,
            openedAvailabilityCircuit: false,
            shouldStop: true,
            isStale: false,
            isCancelled: true
        )
    }

    // MARK: - Availability / Retry-After

    private func recordAvailabilitySuccess() {
        availabilityFailures = 0
        circuitOpenUntilMs = nil
        retryAfterUntilMs = nil
    }

    @discardableResult
    private func recordAvailabilityFailure() -> Bool {
        availabilityFailures += 1
        if availabilityFailures >= availabilityFailureThreshold {
            let clamped = min(max(availabilityCooldownSeconds, 0), 86_400)
            circuitOpenUntilMs = nowEpochMilliseconds() + Int64(clamped) * 1_000
            return true
        }
        return false
    }

    private func setRetryAfter(_ seconds: Int) {
        let clamped = min(max(seconds, 0), 86_400)
        guard clamped > 0 else { return }
        let until = nowEpochMilliseconds() + Int64(clamped) * 1_000
        retryAfterUntilMs = max(retryAfterUntilMs ?? until, until)
    }

    // MARK: - Direct fetch fallback

    private func directFallbackAll(
        snapshots: [String: FeedSyncSubscriptionSnapshot],
        orderedURLs: [String],
        authPin: AuthPin,
        roundValidity: RoundValidity,
        responseReceived: Bool
    ) async -> Outcome {
        guard isCurrent(authPin), !Task.isCancelled, roundValidity.isValid else {
            return Outcome()
        }
        let urls = orderedURLs.filter { snapshots[$0] != nil }
        let direct = await runDirectFetch(
            urls: urls,
            snapshots: snapshots,
            authPin: authPin,
            roundValidity: roundValidity
        )
        guard isCurrent(authPin), !Task.isCancelled, roundValidity.isValid else {
            return Outcome()
        }
        var outcome = Outcome(
            changed: direct.changed,
            subscriptionsChanged: direct.subscriptionsChanged,
            usedDirectFetch: !urls.isEmpty,
            responseReceived: responseReceived
        )
        if direct.changed || direct.subscriptionsChanged {
            onPageCommitted?(direct.changed, direct.subscriptionsChanged)
        }
        if !isCurrent(authPin) || !roundValidity.isValid {
            outcome = Outcome()
        }
        return outcome
    }

    private func runDirectFetch(
        urls: [String],
        snapshots: [String: FeedSyncSubscriptionSnapshot],
        authPin: AuthPin,
        roundValidity: RoundValidity
    ) async -> (changed: Bool, subscriptionsChanged: Bool) {
        var uniqueURLs: [String] = []
        for url in urls where !url.isEmpty && snapshots[url] != nil {
            if !uniqueURLs.contains(url) { uniqueURLs.append(url) }
        }
        guard !uniqueURLs.isEmpty else { return (false, false) }
        guard isCurrent(authPin), !Task.isCancelled, roundValidity.isValid else {
            return (false, false)
        }

        var expectedSyncCursors: [String: FeedSyncCursorExpectation] = [:]
        var expectedLifecycleTokens: [String: UInt64] = [:]
        for url in uniqueURLs {
            guard let snapshot = snapshots[url] else { continue }
            if let cursor = snapshot.syncCursor {
                expectedSyncCursors[url] = .present(cursor)
            } else {
                expectedSyncCursors[url] = .absent
            }
            expectedLifecycleTokens[url] = snapshot.lifecycleToken
        }
        let cursorExpectations = expectedSyncCursors
        let tokenExpectations = expectedLifecycleTokens

        await beforeDirectFetchHookForTesting?(uniqueURLs)
        guard isCurrent(authPin), !Task.isCancelled, roundValidity.isValid else {
            return (false, false)
        }

        var changed = false
        var subscriptionsChanged = false
        var index = 0
        while index < uniqueURLs.count {
            guard isCurrent(authPin), !Task.isCancelled, roundValidity.isValid else {
                break
            }
            let end = min(index + RSSFetcher.batchConcurrent, uniqueURLs.count)
            let chunk = Array(uniqueURLs[index..<end])
            // Structured call: fetchPodcastBatch runs in this task's child
            // task group, and the save is awaited directly below.
            let results = await fetcher.fetchPodcastBatch(
                urls: chunk, onlyFirstEpisode: false
            )
            guard isCurrent(authPin), !Task.isCancelled, roundValidity.isValid else {
                break
            }
            let save = await saveDirectBatch(
                results,
                snapshots: snapshots,
                expectedSyncCursors: cursorExpectations,
                expectedLifecycleTokens: tokenExpectations,
                authPin: authPin,
                roundValidity: roundValidity
            )
            changed = changed || save.episodesSaved || save.subscriptionsSaved
            subscriptionsChanged = subscriptionsChanged || save.subscriptionsSaved
            index = end
        }
        return (changed, subscriptionsChanged)
    }

    private func saveDirectBatch(
        _ batch: [PodcastImportData?],
        snapshots: [String: FeedSyncSubscriptionSnapshot],
        expectedSyncCursors: [String: FeedSyncCursorExpectation],
        expectedLifecycleTokens: [String: UInt64],
        authPin: AuthPin,
        roundValidity: RoundValidity
    ) async -> DirectSaveResult {
        let subscriptions = snapshots.values.map(\.subscription)
        var localByURL: [String: SubscriptionRow] = [:]
        for snapshot in snapshots.values {
            guard let url = snapshotURL(snapshot) else { continue }
            if localByURL[url] == nil { localByURL[url] = snapshot.subscription }
        }
        let result = SaveNewEpisodes.compute(fetched: batch, local: subscriptions)
        var updates: [SubscriptionRow] = []
        var episodes: [FeedEpisodeRow] = []
        var seenURLs = Set<String>()
        for entry in batch {
            guard let entry,
                  let url = entry.subscription.rssFeedUrl,
                  !url.isEmpty,
                  let local = localByURL[url],
                  let localId = local.id,
                  seenURLs.insert(url).inserted
            else { continue }
            var incoming = result.subscriptions.first { $0.rssFeedUrl == url } ?? local
            incoming.id = localId
            incoming.rssFeedUrl = url
            incoming.lastUpdated = maxOptional(
                local.lastUpdated, incoming.lastUpdated, entry.subscription.lastUpdated
            )
            updates.append(incoming)
            episodes.append(contentsOf: result.feedEpisodes.filter { $0.rssFeedUrl == url })
        }
        guard !updates.isEmpty else { return DirectSaveResult() }
        guard isCurrent(authPin), !Task.isCancelled, roundValidity.isValid else {
            return DirectSaveResult()
        }
        await afterDirectSavePrecheckHookForTesting?()
        guard isCurrent(authPin), !Task.isCancelled, roundValidity.isValid else {
            return DirectSaveResult()
        }
        do {
            let applied = try await database.feedRepository().applyDirectRefresh(
                subscriptions: updates,
                episodes: episodes,
                expectedSyncCursors: expectedSyncCursors,
                expectedLifecycleTokens: expectedLifecycleTokens,
                isRoundStillValid: roundValidity.guardClosure,
                authGuard: authGuard(for: authPin)
            )
            guard isCurrent(authPin), !Task.isCancelled, roundValidity.isValid else {
                return DirectSaveResult()
            }
            return DirectSaveResult(
                episodesSaved: applied.episodesSaved,
                subscriptionsSaved: applied.subscriptionsSaved
            )
        } catch {
            return DirectSaveResult()
        }
    }
}

private func maxOptional(_ values: Int64?...) -> Int64? {
    values.compactMap { $0 }.max()
}
