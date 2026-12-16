import Foundation
import Observation
import AnycastKit

/// Coordinates listening collection with the signed-in account and the
/// `/api/v2/listening` endpoints. Every network operation is pinned to an
/// immutable `(uid, authGeneration)`; local commits are additionally guarded
/// against clears via the repository's clear epoch/generation checks.
@MainActor
@Observable
final class ListeningSyncController {

    enum SyncStatus: Equatable, Sendable {
        case signedOut
        case synced
        case syncing
        case pending
        case offline
        case paused
        case error
    }

    private struct DeletedSessionKey: Hashable {
        let uid: String
        let generation: UInt64
    }

    private struct PreparedSessionKey: Equatable {
        let uid: String
        let generation: UInt64
    }

    private enum ClearOutcome {
        case cleared
        case noPending
        case failed
    }

    let repository: ListeningSessionRepository
    let collector: ListeningSessionCollector
    private let database: AppDatabase
    private let api: APIClient
    private let auth: AuthController
    private let debounceDelay: Duration
    private let foregroundThrottle: TimeInterval
    private let retryDelay: Duration
    private let now: @MainActor () -> Date

    private(set) var status: SyncStatus = .signedOut
    private(set) var rejectedCount: Int = 0
    private(set) var statisticsEnabled = true
    /// Monotonic revision bumped whenever local rows, sync data, clear state
    /// or the statistics toggle change; UI observes this to refresh stats.
    private(set) var dataRevision: Int = 0
    /// Bumped when listening data is cleared for the active scope.
    private(set) var clearRevision: Int = 0
    var isStatisticsEnabled: Bool { statisticsEnabled }

    private var isStarted = false
    private var observeToken: UUID?
    private var playbackObserverToken: UUID?
    private weak var playback: PlaybackService?
    private var ownerScope: String = ""

    private var syncTask: Task<Void, Never>?
    private var activeSyncID: UUID?
    private var debounceTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var ownerTransitionTask: Task<Void, Never>?
    private var needsResync = false
    private var deferredDebounce: (uid: String, generation: UInt64)?
    private var lastForegroundSyncAt: Date?
    private var lastAudible = false
    private var isClearing = false
    private var pendingClearStateUnavailable = false
    /// Incremented on every collector finalization so the sync loop can tell
    /// whether a pending row appeared while its final counts were in flight.
    private var finalizationRevision: Int = 0
    /// Test seam invoked between the final pending and rejected reads.
    var finalCountReadHookForTesting: (@MainActor () async -> Void)?
    /// Test seam invoked after a reset wipe commits and before the captured
    /// `(uid, authGeneration)` is revalidated.
    var afterResetApplyHookForTesting: (@MainActor () async -> Void)?
    var hasPendingDebounceForTesting: Bool { debounceTask != nil }
    var ownerScopeForTesting: String { ownerScope }
    private var preparedSession: PreparedSessionKey?
    private var clearTail: Task<Void, Never>?
    private var clearOperations: [UUID: Task<ClearOutcome, Never>] = [:]
    private var bootstrapTasks: [UUID: Task<ListeningSessionSyncResponse, Error>] = [:]
    private var blockedDeletedSessions: Set<DeletedSessionKey> = []
    private var unresolvedDeletionUIDs: Set<String> = []

    init(
        database: AppDatabase,
        api: APIClient,
        auth: AuthController,
        configuration: ListeningSessionCollector.Configuration = .init(),
        calendar: Calendar? = nil,
        timeZone: TimeZone? = nil,
        timeZoneProvider: (@MainActor () -> TimeZone)? = nil,
        calendarProvider: (@MainActor () -> Calendar)? = nil,
        now: @escaping @MainActor () -> Date = Date.init,
        nowMonotonic: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        debounceDelay: Duration = .seconds(5),
        foregroundThrottle: TimeInterval = 60,
        retryDelay: Duration = .seconds(5)
    ) {
        self.database = database
        self.repository = database.listeningSessionRepository()
        self.api = api
        self.auth = auth
        self.debounceDelay = debounceDelay
        self.foregroundThrottle = foregroundThrottle
        self.retryDelay = retryDelay
        self.now = now
        let collector = ListeningSessionCollector(
            database: database,
            ownerScope: auth.currentUID ?? "",
            configuration: configuration,
            calendar: calendar,
            timeZone: timeZone,
            timeZoneProvider: timeZoneProvider,
            calendarProvider: calendarProvider,
            now: now,
            nowMonotonic: nowMonotonic
        )
        self.collector = collector
        self.ownerScope = auth.currentUID ?? ""
        collector.onFinalized = { [weak self] row in
            self?.handleCollectorFinalized(row)
        }
    }

    // MARK: - Lifecycle

    func start() async {
        guard !isStarted else { return }
        isStarted = true
        observeToken = auth.addUIDObserver { [weak self] uid in
            self?.handleAuthChange(uid: uid)
        }

        statisticsEnabled = (try? await repository.isStatisticsEnabled()) ?? true
        preparedSession = nil
        await collector.prepare()
        await collector.setEnabled(statisticsEnabled)
        // One-time launch recovery of leftover crash drafts (never counting
        // app downtime); below-5s leftovers are discarded.
        _ = try? await repository.finalizeAbandonedDrafts()

        let currentUID = auth.currentUID
        if let currentUID, !currentUID.isEmpty {
            ownerScope = collector.ownerScope == currentUID ? currentUID : collector.ownerScope
        } else {
            ownerScope = collector.ownerScope.isEmpty ? "" : collector.ownerScope
        }
        await prepareAndStart(
            uid: currentUID?.isEmpty == false ? currentUID : nil,
            generation: auth.authGeneration
        )
    }

    /// Drops the currently tracked owner and switches to the new one before
    /// preparing the account. Called synchronously from the UID observer.
    private func handleAuthChange(uid: String?) {
        cancelScheduledWork()
        for task in bootstrapTasks.values { task.cancel() }
        for task in clearOperations.values { task.cancel() }
        preparedSession = nil
        let newScope = uid ?? ""
        let transition = collector.transitionOwnerScope(to: newScope)
        ownerTransitionTask = transition
        ownerScope = newScope
        deferredDebounce = nil
        lastAudible = false
        unresolvedDeletionUIDs = []
        rejectedCount = 0
        if uid?.isEmpty != false {
            status = .signedOut
        } else {
            status = .syncing
        }
        dataRevision &+= 1
        let generation = auth.authGeneration
        let targetUID = uid?.isEmpty == false ? uid : nil
        Task { [weak self] in
            await transition.value
            guard let self, self.isCurrent(targetUID, generation) else { return }
            // Bind the new scope's persisted clear generation BEFORE any
            // snapshot may write under the new owner, independent of network.
            do {
                let persisted = try await self.repository.clearGeneration(ownerScope: newScope)
                _ = await self.collector.bindScopeGeneration(persisted, for: newScope)
            } catch {
                if self.isCurrent(targetUID, generation) {
                    self.status = .error
                }
                return
            }
            guard self.isCurrent(targetUID, generation) else { return }
            await self.prepareAndStart(uid: targetUID, generation: generation)
        }
    }

    /// Attach to the playback stream. The collector observes ordered
    /// snapshots; this controller also tracks audible/idle transitions for
    /// deferred finalization debounce.
    func attach(playback: PlaybackService) {
        guard playbackObserverToken == nil else { return }
        self.playback = playback
        playbackObserverToken = playback.addSnapshotObserver { [weak self] snapshot in
            guard let self else { return }
            self.collector.handle(snapshot)
            self.handlePlaybackSnapshot(snapshot)
        }
    }

    private func handlePlaybackSnapshot(_ snapshot: PlaybackSnapshot) {
        lastAudible = snapshot.isAudible
        if let deferred = deferredDebounce,
           !(playback?.isPlaying ?? false) {
            deferredDebounce = nil
            if isCurrent(deferred.uid, deferred.generation) {
                scheduleDebouncedSync(
                    uid: deferred.uid, generation: deferred.generation
                )
            }
        }
    }

    // MARK: - Foreground / debounce triggers

    /// Requests an immediate sync (retrying bootstrap/claim/clear recovery
    /// first when any of it is still pending).
    func requestSync() {
        guard let uid = auth.currentUID, !uid.isEmpty else {
            status = .signedOut
            return
        }
        let generation = auth.authGeneration
        Task { [weak self] in
            await self?.prepareAndStart(uid: uid, generation: generation)
        }
    }

    /// Called from scene foreground; throttled to one normal sync per 60 s.
    func applicationDidBecomeActive() {
        guard isStarted else { return }
        let generation = auth.authGeneration
        let uid = auth.currentUID
        Task { [weak self] in
            await self?.handleForeground(uid: uid, generation: generation)
        }
    }

    private func handleForeground(uid: String?, generation: UInt64) async {
        guard isCurrent(uid, generation) else { return }
        let scope = uid ?? ""
        if let uid, !uid.isEmpty, isBlockedDeleted(uid, generation) {
            status = .error
            return
        }
        let scopePending: Bool
        do {
            scopePending = try await repository.pendingClear(ownerScope: scope) != nil
        } catch {
            await handlePendingClearReadFailure(error)
            return
        }
        if scopePending {
            await prepareAndStart(uid: uid, generation: generation)
            return
        }
        guard let uid, !uid.isEmpty else {
            let anonymousPending: Bool
            do {
                anonymousPending = try await repository.pendingClear(ownerScope: "") != nil
            } catch {
                await handlePendingClearReadFailure(error)
                return
            }
            if anonymousPending || pendingClearStateUnavailable
                || collector.isFrozen || !collector.hasBoundScopeGeneration {
                // Route successful signed-out recovers through preparation so
                // a transient read-error gate/unbound collector resumes.
                await prepareAndStart(uid: nil, generation: generation)
            } else {
                status = .signedOut
            }
            return
        }
        if !statisticsEnabled {
            status = .paused
            return
        }
        let timestamp = now()
        if let last = lastForegroundSyncAt,
           timestamp.timeIntervalSince(last) < foregroundThrottle {
            return
        }
        lastForegroundSyncAt = timestamp
        await prepareAndStart(uid: uid, generation: generation)
    }

    private func handleCollectorFinalized(_ row: ListeningSessionRow) {
        dataRevision &+= 1
        finalizationRevision &+= 1
        guard !row.ownerScope.isEmpty,
              auth.currentUID == row.ownerScope,
              statisticsEnabled,
              !isClearing,
              !pendingClearStateUnavailable
        else { return }
        guard !isBlockedDeleted(row.ownerScope, auth.authGeneration) else { return }
        status = .pending
        let generation = auth.authGeneration
        if playback?.isPlaying ?? lastAudible {
            deferredDebounce = (row.ownerScope, generation)
            return
        }
        scheduleDebouncedSync(uid: row.ownerScope, generation: generation)
    }

    private func scheduleDebouncedSync(uid: String, generation: UInt64) {
        debounceTask?.cancel()
        let delay = debounceDelay
        debounceTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.debounceTask = nil
            guard self.isCurrent(uid, generation),
                  self.statisticsEnabled,
                  !self.isClearing,
                  !self.isBlockedDeleted(uid, generation)
            else { return }
            let pending: PendingListeningClear?
            do {
                pending = try await self.repository.pendingClear(ownerScope: uid)
            } catch {
                await self.handlePendingClearReadFailure(error)
                return
            }
            if pending != nil {
                await self.prepareAndStart(uid: uid, generation: generation)
                return
            }
            if self.preparedSession != PreparedSessionKey(uid: uid, generation: generation) {
                // Never bypass bootstrap/refresh/claim after a failed pull:
                // preparation must complete before the debounce may upload.
                await self.prepareAndStart(uid: uid, generation: generation)
                return
            }
            self.startSyncIfNeeded(
                uid: uid, generation: generation,
                initialHasMore: false, pullIfIdle: false
            )
        }
    }

    // MARK: - Statistics toggle

    /// Persists the opt-in/opt-out flag and updates collection. Returns false
    /// (leaving the previous in-memory state intact) when persistence fails.
    @discardableResult
    func setStatisticsEnabled(_ enabled: Bool) async -> Bool {
        guard statisticsEnabled != enabled else { return true }
        do {
            try await repository.setStatisticsEnabled(enabled)
        } catch {
            return false
        }
        statisticsEnabled = enabled
        dataRevision &+= 1
        if !enabled {
            cancelScheduledWork()
            await collector.setEnabled(false)
            status = .paused
            return true
        }
        await collector.setEnabled(true)
        guard let uid = auth.currentUID, !uid.isEmpty else {
            status = .signedOut
            return true
        }
        let generation = auth.authGeneration
        status = .syncing
        await prepareAndStart(uid: uid, generation: generation)
        return true
    }

    // MARK: - Clear listening data

    /// Settings `Clear Listening Data`. Persists a pending clear intent with
    /// a stable idempotency key, freezes collection/sync, requires a
    /// confirmed HTTP 200 before purging local rows, then restarts collection.
    @discardableResult
    func clearListeningData() async -> Bool {
        let capturedUID = auth.currentUID
        let scope = capturedUID ?? ""
        let generation = auth.authGeneration

        // Persist the durable intent BEFORE freezing collection or sending.
        do {
            _ = try await repository.beginPendingClear(
                ownerScope: scope,
                idempotencyKey: UUID().uuidString.lowercased()
            )
        } catch {
            status = .error
            return false
        }
        cancelScheduledWork()
        let outcome = await runSerializedClear(scope: scope, generation: generation)
        switch outcome {
        case .cleared:
            pendingClearStateUnavailable = false
            clearRevision &+= 1
            dataRevision &+= 1
            return true
        case .noPending:
            pendingClearStateUnavailable = false
            clearRevision &+= 1
            dataRevision &+= 1
            do {
                let remaining = try await repository.count(ownerScope: scope)
                guard remaining == 0 else {
                    status = .error
                    return false
                }
            } catch {
                await handlePendingClearReadFailure(error)
                return false
            }
            if collector.isFrozen, !isClearing {
                await collector.resume()
            }
            return true
        case .failed:
            let currentScope = auth.currentUID ?? ""
            if currentScope != scope, !isClearing, !pendingClearStateUnavailable {
                if collector.ownerScope != currentScope {
                    await collector.setOwnerScope(currentScope)
                }
                await collector.resume()
            }
            return false
        }
    }

    private func runSerializedClear(
        scope: String,
        generation: UInt64
    ) async -> ClearOutcome {
        let previous = clearTail
        let id = UUID()
        let task = Task<ClearOutcome, Never> { @MainActor [weak self] in
            await previous?.value
            guard let self else { return .failed }
            defer { self.clearOperations.removeValue(forKey: id) }
            guard !Task.isCancelled else { return .failed }
            return await self.executePendingClearSerialized(
                scope: scope, generation: generation
            )
        }
        clearOperations[id] = task
        clearTail = Task { @MainActor in
            _ = await task.value
        }
        return await task.value
    }

    private func executePendingClearSerialized(
        scope: String,
        generation: UInt64
    ) async -> ClearOutcome {
        let uid: String? = scope.isEmpty ? nil : scope
        guard isCurrent(uid, generation) else { return .failed }
        let pending: PendingListeningClear
        do {
            guard let found = try await repository.pendingClear(ownerScope: scope) else {
                return .noPending
            }
            pending = found
        } catch {
            await handlePendingClearReadFailure(error)
            return .failed
        }
        if !scope.isEmpty, isBlockedDeleted(scope, generation) {
            status = .error
            return .failed
        }

        if !collector.isFrozen {
            await collector.suspendForClear()
        }
        isClearing = true
        cancelScheduledWork()
        defer { isClearing = false }

        let isValid = makeValidator(uid: uid, generation: generation)

        if scope.isEmpty {
            // Signed-out: same barrier, atomic local commit, zero network.
            do {
                let committed = try await repository.commitConfirmedClear(
                    ownerScope: "",
                    idempotencyKey: pending.idempotencyKey,
                    newClearGeneration: 0,
                    cursor: 0,
                    isValid: isValid
                )
                guard committed != nil else { return .noPending }
                await collector.resumeAfterClear(clearGeneration: 0)
                status = statisticsEnabled ? .signedOut : .paused
                return .cleared
            } catch ListeningSessionRepositoryError.staleAuthGeneration {
                return .failed
            } catch {
                if !isCurrent(uid, generation) { return .failed }
                status = .error
                return .failed
            }
        }

        guard isCurrent(scope, generation) else { return .failed }
        do {
            let response = try await api.clearListeningDataV2(
                expectedUID: scope,
                expectedGeneration: generation,
                idempotencyKey: pending.idempotencyKey
            )
            guard !Task.isCancelled, isCurrent(scope, generation) else {
                return .failed
            }
            let committed = try await repository.commitConfirmedClear(
                ownerScope: scope,
                idempotencyKey: pending.idempotencyKey,
                newClearGeneration: response.clearGeneration,
                cursor: 0,
                isValid: isValid
            )
            // A duplicate/stale receipt (pending intent gone or replaced by
            // another transaction) must not purge rows created after the
            // winning clear and must not resume the collector again.
            guard committed != nil else { return .noPending }
            await collector.resumeAfterClear(clearGeneration: response.clearGeneration)
            rejectedCount = 0
            status = statisticsEnabled ? .synced : .paused
            return .cleared
        } catch let error as V2Error {
            if error.code == "ACCOUNT_DELETING" {
                blockedDeletedSessions.insert(
                    DeletedSessionKey(uid: scope, generation: generation)
                )
                status = .error
                return .failed
            }
            if isCancellationError(error) { return .failed }
            if !isCurrent(scope, generation) { return .failed }
            handleSyncError(error, uid: scope, generation: generation)
            return .failed
        } catch ListeningSessionRepositoryError.staleAuthGeneration {
            return .failed
        } catch {
            if isCancellationError(error) || !isCurrent(scope, generation) {
                return .failed
            }
            handleSyncError(error, uid: scope, generation: generation)
            return .failed
        }
    }

    /// Reconciles a durable pending clear for `scope` before any sync/upload;
    /// serialized so foreground/relaunch/manual retries cannot race.
    private func reconcilePendingClearIfNeeded(
        scope: String,
        generation: UInt64
    ) async -> Bool {
        do {
            guard try await repository.pendingClear(ownerScope: scope) != nil else {
                return true
            }
        } catch {
            await handlePendingClearReadFailure(error)
            return false
        }
        let outcome = await runSerializedClear(scope: scope, generation: generation)
        switch outcome {
        case .cleared, .noPending:
            pendingClearStateUnavailable = false
            return true
        case .failed:
            return false
        }
    }

    /// If sign-in interrupted a signed-out clear after its intent was
    /// persisted but before local purge committed, apply that anonymous local
    /// clear before any anonymous rows may be claimed/uploaded.
    private func resolveAnonymousPendingClearIfNeeded() async -> Bool {
        for _ in 0..<4 {
            let pending: PendingListeningClear?
            do {
                pending = try await repository.pendingClear(ownerScope: "")
            } catch {
                await handlePendingClearReadFailure(error)
                return false
            }
            guard let pending else { return true }
            do {
                let committed = try await repository.commitConfirmedClear(
                    ownerScope: "",
                    idempotencyKey: pending.idempotencyKey,
                    newClearGeneration: 0,
                    cursor: 0,
                    isValid: nil
                )
                if committed == nil {
                    let still = try await repository.pendingClear(ownerScope: "")
                    if still == nil { return true }
                    if still?.idempotencyKey == pending.idempotencyKey {
                        status = .error
                        return false
                    }
                }
            } catch {
                await handlePendingClearReadFailure(error)
                return false
            }
        }
        return true
    }

    private func handlePendingClearReadFailure(_ error: Error) async {
        _ = error
        pendingClearStateUnavailable = true
        cancelScheduledWork()
        status = .error
        if !collector.isFrozen {
            await collector.suspendForClear()
        }
    }

    // MARK: - Account deletion coordination

    /// Stops collection/sync for the captured account while deletion is in
    /// flight. Does not purge yet; a failed/unconfirmed DELETE retains the
    /// marker and keeps this session gated.
    func stopForAccountDeletion(uid: String, generation: UInt64?) async {
        if let generation {
            blockedDeletedSessions.insert(DeletedSessionKey(uid: uid, generation: generation))
        }
        cancelScheduledWork()
        preparedSession = nil
        if collector.ownerScope == uid {
            await collector.abandonActive()
        }
        status = auth.currentUID == uid ? .error : .signedOut
    }

    /// Confirmed account deletion: stops collection/sync and purges every
    /// listening row, pending clear, cursor, and generation marker for `uid`.
    func purgeForConfirmedAccountDeletion(uid: String, generation: UInt64? = nil) async throws {
        if let generation {
            blockedDeletedSessions.insert(DeletedSessionKey(uid: uid, generation: generation))
        }
        cancelScheduledWork()
        preparedSession = nil
        if collector.ownerScope == uid {
            await collector.abandonActive()
        }
        _ = try await repository.purgeAllForAccount(uid)
        rejectedCount = 0
        clearRevision &+= 1
        dataRevision &+= 1
        if auth.currentUID == uid {
            status = .error
        } else {
            status = .signedOut
        }
    }

    /// Retries any durable deletion phases found in shared sync state.
    func reconcilePendingAccountDeletions() async throws {
        let phases = try await database.momentRepository().allAccountDeletionPhases()
        unresolvedDeletionUIDs = Set(phases.keys)
        for (uid, phase) in phases {
            switch phase {
            case .confirmedPurging, .confirmedCleanup:
                _ = try await repository.purgeAllForAccount(uid)
            case .pendingRequest:
                break
            }
        }
    }

    // MARK: - Preparation

    private func isCurrent(_ uid: String?, _ generation: UInt64) -> Bool {
        auth.currentUID == uid && auth.authGeneration == generation
    }

    private func makeValidator(uid: String?, generation: UInt64) -> @Sendable () -> Bool {
        let snapshot = auth.requestSnapshot
        let expectedUID = uid
        return {
            let current = snapshot.current()
            if let expectedUID {
                return current.uid == expectedUID && current.generation == generation
            }
            return current.uid == nil && current.generation == generation
        }
    }

    private func makeValidator(uid: String, generation: UInt64) -> @Sendable () -> Bool {
        makeValidator(uid: Optional(uid), generation: generation)
    }

    private func isCancellationError(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if let client = error as? HTTPClient.ClientError, case .cancelled = client {
            return true
        }
        if let url = error as? URLError, url.code == .cancelled {
            return true
        }
        return false
    }

    private func performListeningSync(
        expectedUID: String,
        expectedGeneration: UInt64,
        cursor: Int64?,
        expectedClearGeneration: Int?,
        sessions: [ListeningSessionWirePayload]
    ) async throws -> ListeningSessionSyncResponse {
        let id = UUID()
        let api = self.api
        let task = Task<ListeningSessionSyncResponse, Error> {
            try await api.syncListeningV2(
                expectedUID: expectedUID,
                expectedGeneration: expectedGeneration,
                cursor: cursor,
                expectedClearGeneration: expectedClearGeneration,
                sessions: sessions
            )
        }
        bootstrapTasks[id] = task
        defer { bootstrapTasks.removeValue(forKey: id) }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private func isBlockedDeleted(_ uid: String, _ generation: UInt64) -> Bool {
        blockedDeletedSessions.contains(DeletedSessionKey(uid: uid, generation: generation))
    }

    private func prepareAndStart(uid: String?, generation: UInt64) async {
        let scope = uid ?? ""
        guard isCurrent(uid, generation) else { return }
        if let uid, !uid.isEmpty, isBlockedDeleted(uid, generation) {
            status = .error
            return
        }

        // Same-scope preparation must be a no-op for collection so an active
        // audible interval survives foreground/retry preparation intact.
        if collector.ownerScope != scope {
            await collector.setOwnerScope(scope)
        }
        guard isCurrent(uid, generation) else { return }
        if let uid, !uid.isEmpty, isBlockedDeleted(uid, generation) {
            status = .error
            return
        }

        // Let any cancelled/in-flight serialized clear settle before
        // preparing a new auth generation so its frozen collector state is
        // cleaned up deterministically.
        if let clearTail {
            await clearTail.value
        }
        guard isCurrent(uid, generation) else { return }

        // Bind the collector to this scope's persisted generation before any
        // write path (cold launch offline / UID switch) can record rows.
        if !collector.hasBoundScopeGeneration {
            do {
                let persisted = try await repository.clearGeneration(ownerScope: scope)
                _ = await collector.bindScopeGeneration(persisted, for: scope)
            } catch {
                if isCurrent(uid, generation) { status = .error }
                return
            }
        }
        guard collector.hasBoundScopeGeneration else {
            if isCurrent(uid, generation) { status = .error }
            return
        }

        // Resolve any anonymous clear intent interrupted by sign-in before
        // claiming anonymous rows, then reconcile this scope's own intent.
        guard await resolveAnonymousPendingClearIfNeeded(), isCurrent(uid, generation) else {
            return
        }
        guard await reconcilePendingClearIfNeeded(scope: scope, generation: generation),
              isCurrent(uid, generation)
        else { return }

        // Durable account-deletion phases block sync and purge confirmed
        // scopes alongside Moments.
        let phases = (try? await database.momentRepository().allAccountDeletionPhases()) ?? [:]
        unresolvedDeletionUIDs = Set(phases.keys)
        for (phaseUID, phase) in phases {
            switch phase {
            case .confirmedPurging, .confirmedCleanup:
                _ = try? await repository.purgeAllForAccount(phaseUID)
                if auth.currentUID == phaseUID {
                    status = .error
                    return
                }
            case .pendingRequest:
                if auth.currentUID == phaseUID {
                    status = .error
                    return
                }
            }
        }

        guard let uid, !uid.isEmpty else {
            if collector.isFrozen, !isClearing {
                do {
                    if try await repository.pendingClear(ownerScope: "") == nil {
                        pendingClearStateUnavailable = false
                        await collector.resume()
                    }
                } catch {
                    await handlePendingClearReadFailure(error)
                    return
                }
            } else {
                pendingClearStateUnavailable = false
            }
            status = .signedOut
            return
        }

        guard !isBlockedDeleted(uid, generation) else {
            status = .error
            return
        }
        guard statisticsEnabled else {
            status = .paused
            return
        }
        if collector.isFrozen, !isClearing {
            do {
                if try await repository.pendingClear(ownerScope: uid) == nil {
                    pendingClearStateUnavailable = false
                    await collector.resume()
                }
            } catch {
                await handlePendingClearReadFailure(error)
                return
            }
        }

        let key = PreparedSessionKey(uid: uid, generation: generation)
        if preparedSession == key {
            startSyncIfNeeded(
                uid: uid,
                generation: generation,
                initialHasMore: false,
                pullIfIdle: true
            )
            return
        }

        let isValid = makeValidator(uid: uid, generation: generation)
        status = .syncing
        var initialHasMore = false

        let bootstrapped = (try? await repository.isGenerationBootstrapped(ownerScope: uid)) ?? false
        if !bootstrapped {
            let cursor = (try? await repository.cursor(ownerScope: uid)) ?? 0
            let epoch = (try? await repository.clearEpoch(ownerScope: uid)) ?? 0
            do {
                let response = try await performListeningSync(
                    expectedUID: uid,
                    expectedGeneration: generation,
                    cursor: cursor,
                    expectedClearGeneration: nil,
                    sessions: []
                )
                guard isCurrent(uid, generation) else { return }
                guard statisticsEnabled else { status = .paused; return }
                if response.resetRequired {
                    try await applyRemoteReset(
                        ownerScope: uid,
                        generation: generation,
                        expectedEpoch: epoch,
                        clearGeneration: response.clearGeneration
                    )
                    guard isCurrent(uid, generation) else { return }
                    initialHasMore = true
                } else {
                    try await repository.applySyncResponse(
                        ownerScope: uid,
                        expectedClearEpoch: epoch,
                        expectedClearGeneration: nil,
                        isValid: isValid,
                        submittedIDs: [],
                        acks: response.acks,
                        rows: response.sessions,
                        nextCursor: response.nextCursor,
                        clearGeneration: response.clearGeneration,
                        serverTimeMs: response.serverTimeMs,
                        markBootstrapped: true
                    )
                    if collector.currentClearGeneration != response.clearGeneration {
                        await collector.setClearGeneration(response.clearGeneration)
                    }
                    dataRevision &+= 1
                    initialHasMore = response.hasMore
                }
            } catch ListeningSessionRepositoryError.staleAuthGeneration {
                return
            } catch {
                if isCancellationError(error) || !isCurrent(uid, generation) { return }
                handleSyncError(error, uid: uid, generation: generation)
                return
            }
        } else {
            // Returning UID: always refresh the server's clear_generation
            // BEFORE claiming anonymous rows into this account. A stale
            // cached generation must never cause reset_required to wipe
            // newly claimed rows.
            let cursor = (try? await repository.cursor(ownerScope: uid)) ?? 0
            let storedGeneration = (try? await repository.clearGeneration(ownerScope: uid)) ?? 0
            let epoch = (try? await repository.clearEpoch(ownerScope: uid)) ?? 0
            do {
                let response = try await performListeningSync(
                    expectedUID: uid,
                    expectedGeneration: generation,
                    cursor: cursor,
                    expectedClearGeneration: storedGeneration,
                    sessions: []
                )
                guard isCurrent(uid, generation) else { return }
                guard statisticsEnabled else { status = .paused; return }
                if response.resetRequired || response.clearGeneration != storedGeneration {
                    try await applyRemoteReset(
                        ownerScope: uid,
                        generation: generation,
                        expectedEpoch: epoch,
                        clearGeneration: response.clearGeneration
                    )
                    guard isCurrent(uid, generation) else { return }
                    initialHasMore = true
                } else {
                    try await repository.applySyncResponse(
                        ownerScope: uid,
                        expectedClearEpoch: epoch,
                        expectedClearGeneration: storedGeneration,
                        isValid: isValid,
                        submittedIDs: [],
                        acks: response.acks,
                        rows: response.sessions,
                        nextCursor: response.nextCursor,
                        clearGeneration: response.clearGeneration,
                        serverTimeMs: response.serverTimeMs,
                        markBootstrapped: true
                    )
                    if collector.currentClearGeneration != response.clearGeneration {
                        await collector.setClearGeneration(response.clearGeneration)
                    }
                    dataRevision &+= 1
                    initialHasMore = response.hasMore
                }
            } catch ListeningSessionRepositoryError.staleAuthGeneration {
                return
            } catch {
                if isCancellationError(error) || !isCurrent(uid, generation) { return }
                handleSyncError(error, uid: uid, generation: generation)
                return
            }
        }
        guard isCurrent(uid, generation), statisticsEnabled else {
            if isCurrent(uid, generation), !statisticsEnabled { status = .paused }
            return
        }

        // Claim signed-out finalized rows only after the generation is fresh.
        let claimGeneration = (try? await repository.clearGeneration(ownerScope: uid)) ?? 0
        let moved: Int
        do {
            moved = try await repository.claimAnonymousFinalized(
                ownerScope: uid,
                clearGeneration: claimGeneration,
                isValid: isValid
            )
        } catch ListeningSessionRepositoryError.staleAuthGeneration {
            return
        } catch {
            if isCurrent(uid, generation) { status = .error }
            return
        }
        guard isCurrent(uid, generation) else { return }
        if moved > 0 { status = .pending }

        pendingClearStateUnavailable = false
        let pendingCount = (try? await repository.pendingCount(ownerScope: uid)) ?? 0
        rejectedCount = (try? await repository.rejectedCount(ownerScope: uid)) ?? 0
        status = pendingCount > 0 ? .pending : .syncing
        preparedSession = key

        startSyncIfNeeded(
            uid: uid,
            generation: generation,
            initialHasMore: initialHasMore,
            pullIfIdle: false
        )
    }

    /// Drains/fences prior collector writes, discards stale in-memory
    /// pre-clear slices, applies the remote reset transaction and restarts
    /// collection cleanly at the new generation from now if still audible.
    private func applyRemoteReset(
        ownerScope uid: String,
        generation: UInt64,
        expectedEpoch: Int64,
        clearGeneration: Int
    ) async throws {
        await collector.suspendForClear()
        do {
            _ = try await repository.applyResetRequired(
                ownerScope: uid,
                expectedClearEpoch: expectedEpoch,
                isValid: makeValidator(uid: uid, generation: generation),
                clearGeneration: clearGeneration
            )
        } catch {
            if isCurrent(uid, generation), ownerScope == uid, !isClearing,
               !pendingClearStateUnavailable {
                do {
                    let pending = try await repository.pendingClear(ownerScope: uid)
                    if pending == nil, isCurrent(uid, generation), ownerScope == uid,
                       !isClearing, !pendingClearStateUnavailable {
                        await collector.resume()
                    }
                } catch {
                    if isCurrent(uid, generation), ownerScope == uid {
                        pendingClearStateUnavailable = true
                        status = .error
                    }
                }
            }
            throw error
        }
        if let hook = afterResetApplyHookForTesting {
            await hook()
        }
        // Revalidate the captured account immediately after the wipe await:
        // if authentication moved on meanwhile, do not touch the new owner's
        // revisions, debounce, collector generation or clear publications.
        guard isCurrent(uid, generation), ownerScope == uid else { return }
        debounceTask?.cancel()
        debounceTask = nil
        // The reset wipe is a remote clear for this captured owner: publish
        // it on the main actor immediately so any open share sheet
        // invalidates before another export can begin.
        clearRevision &+= 1
        NotificationCenter.default.post(
            name: ListeningSessionRepository.didClearNotification,
            object: nil,
            userInfo: ["ownerScope": uid]
        )
        await collector.resumeAfterClear(clearGeneration: clearGeneration)
        guard isCurrent(uid, generation), ownerScope == uid else { return }
        dataRevision &+= 1
    }

    // MARK: - Sync loop

    private func startSyncIfNeeded(
        uid: String,
        generation: UInt64,
        initialHasMore: Bool,
        pullIfIdle: Bool
    ) {
        guard isCurrent(uid, generation),
              statisticsEnabled,
              !isClearing,
              !pendingClearStateUnavailable,
              !isBlockedDeleted(uid, generation),
              !unresolvedDeletionUIDs.contains(uid)
        else {
            if !statisticsEnabled { status = .paused }
            else if pendingClearStateUnavailable
                        || isBlockedDeleted(uid, generation)
                        || unresolvedDeletionUIDs.contains(uid) {
                status = .error
            }
            return
        }
        if activeSyncID != nil {
            needsResync = true
            return
        }
        retryTask?.cancel()
        retryTask = nil
        let runID = UUID()
        activeSyncID = runID
        syncTask = Task { [weak self] in
            guard let self else { return }
            await self.runSyncLoop(
                uid: uid, generation: generation,
                initialHasMore: initialHasMore, pullIfIdle: pullIfIdle
            )
            guard self.activeSyncID == runID else { return }
            self.activeSyncID = nil
            self.syncTask = nil
            if self.needsResync {
                self.needsResync = false
                if self.isCurrent(uid, generation) {
                    self.startSyncIfNeeded(
                        uid: uid, generation: generation,
                        initialHasMore: false, pullIfIdle: false
                    )
                }
            }
        }
    }

    private func makeBatch(
        pending: [ListeningSessionRow],
        cursor: Int64,
        generation: Int
    ) async throws -> (payloads: [ListeningSessionWirePayload], rows: [ListeningSessionRow]) {
        var payloads: [ListeningSessionWirePayload] = []
        var rows: [ListeningSessionRow] = []
        for row in pending {
            guard row.isFinalized else { continue }
            let payload = ListeningSessionWirePayload(row)
            do {
                try payload.validate()
            } catch {
                _ = try? await repository.markSyncRejected(
                    ownerScope: row.ownerScope, id: row.id
                )
                continue
            }
            if payloads.count >= APIClient.listeningSyncMaxSessions { break }
            let candidate = payloads + [payload]
            let body = try? APIClient.encodeListeningSyncRequest(
                cursor: cursor,
                expectedClearGeneration: generation,
                sessions: candidate
            )
            guard let body, body.count <= APIClient.listeningSyncMaxBodyBytes else {
                if payloads.isEmpty {
                    _ = try? await repository.markSyncRejected(
                        ownerScope: row.ownerScope, id: row.id
                    )
                    continue
                }
                break
            }
            payloads = candidate
            rows.append(row)
        }
        return (payloads, rows)
    }

    private func runSyncLoop(
        uid: String,
        generation: UInt64,
        initialHasMore: Bool,
        pullIfIdle: Bool
    ) async {
        guard isCurrent(uid, generation),
              statisticsEnabled,
              !isClearing,
              !pendingClearStateUnavailable,
              !isBlockedDeleted(uid, generation)
        else {
            if pendingClearStateUnavailable { status = .error }
            return
        }

        status = .syncing
        var needsPull = initialHasMore
        var didRequest = false
        let isValid = makeValidator(uid: uid, generation: generation)

        do {
            while true {
                try Task.checkCancellation()
                guard isCurrent(uid, generation),
                      statisticsEnabled,
                      !isClearing,
                      !pendingClearStateUnavailable,
                      !isBlockedDeleted(uid, generation)
                else {
                    if !statisticsEnabled { status = .paused }
                    if pendingClearStateUnavailable { status = .error }
                    return
                }
                do {
                    if try await repository.pendingClear(ownerScope: uid) != nil {
                        return
                    }
                } catch {
                    await handlePendingClearReadFailure(error)
                    return
                }

                let pending = try await repository.pendingUploadRows(
                    ownerScope: uid,
                    limit: APIClient.listeningSyncMaxSessions
                )
                guard isCurrent(uid, generation) else { return }
                guard statisticsEnabled, !isClearing else {
                    status = .paused
                    return
                }

                if !pending.isEmpty {
                    let cursorValue = try await repository.cursor(ownerScope: uid)
                    let generationValue = Int(try await repository.clearGeneration(ownerScope: uid))
                    let epoch = try await repository.clearEpoch(ownerScope: uid)
                    let batch = try await makeBatch(
                        pending: pending,
                        cursor: cursorValue,
                        generation: generationValue
                    )
                    guard isCurrent(uid, generation) else { return }
                    guard statisticsEnabled, !isClearing else {
                        status = .paused
                        return
                    }
                    if batch.payloads.isEmpty {
                        // Every pending row was individually rejected.
                        continue
                    }
                    let response = try await api.syncListeningV2(
                        expectedUID: uid,
                        expectedGeneration: generation,
                        cursor: cursorValue,
                        expectedClearGeneration: generationValue,
                        sessions: batch.payloads
                    )
                    guard isCurrent(uid, generation),
                          statisticsEnabled,
                          !isClearing
                    else {
                        if !statisticsEnabled { status = .paused }
                        return
                    }
                    didRequest = true
                    if response.resetRequired {
                        try await applyRemoteReset(
                            ownerScope: uid,
                            generation: generation,
                            expectedEpoch: epoch,
                            clearGeneration: response.clearGeneration
                        )
                        needsPull = true
                        continue
                    }
                    let submittedIDs = Set(batch.rows.map(\.id))
                    try await repository.applySyncResponse(
                        ownerScope: uid,
                        expectedClearEpoch: epoch,
                        expectedClearGeneration: generationValue,
                        isValid: isValid,
                        submittedIDs: submittedIDs,
                        acks: response.acks,
                        rows: response.sessions,
                        nextCursor: response.nextCursor,
                        clearGeneration: response.clearGeneration,
                        serverTimeMs: response.serverTimeMs,
                        markBootstrapped: true
                    )
                    guard isCurrent(uid, generation) else { return }
                    if collector.currentClearGeneration != response.clearGeneration {
                        await collector.setClearGeneration(response.clearGeneration)
                    }
                    dataRevision &+= 1
                    needsPull = response.hasMore
                    let ackIDs = Set(response.acks.map {
                        ListeningSessionRow.canonicalUUID($0.id) ?? $0.id
                    })
                    if !submittedIDs.isEmpty,
                       submittedIDs.isDisjoint(with: ackIDs) {
                        // No acknowledgements for the submitted batch: do
                        // not spin retrying the same rows immediately.
                        break
                    }
                    continue
                }

                if needsPull || (!didRequest && pullIfIdle) {
                    let cursorValue = try await repository.cursor(ownerScope: uid)
                    let generationValue = Int(try await repository.clearGeneration(ownerScope: uid))
                    let epoch = try await repository.clearEpoch(ownerScope: uid)
                    let response = try await api.syncListeningV2(
                        expectedUID: uid,
                        expectedGeneration: generation,
                        cursor: cursorValue,
                        expectedClearGeneration: generationValue,
                        sessions: []
                    )
                    guard isCurrent(uid, generation),
                          statisticsEnabled,
                          !isClearing
                    else {
                        if !statisticsEnabled { status = .paused }
                        return
                    }
                    didRequest = true
                    if response.resetRequired {
                        try await applyRemoteReset(
                            ownerScope: uid,
                            generation: generation,
                            expectedEpoch: epoch,
                            clearGeneration: response.clearGeneration
                        )
                        needsPull = true
                        continue
                    }
                    try await repository.applySyncResponse(
                        ownerScope: uid,
                        expectedClearEpoch: epoch,
                        expectedClearGeneration: generationValue,
                        isValid: isValid,
                        submittedIDs: [],
                        acks: response.acks,
                        rows: response.sessions,
                        nextCursor: response.nextCursor,
                        clearGeneration: response.clearGeneration,
                        serverTimeMs: response.serverTimeMs,
                        markBootstrapped: true
                    )
                    guard isCurrent(uid, generation) else { return }
                    if collector.currentClearGeneration != response.clearGeneration {
                        await collector.setClearGeneration(response.clearGeneration)
                    }
                    dataRevision &+= 1
                    needsPull = response.hasMore
                    continue
                }
                break
            }

            guard isCurrent(uid, generation),
                  statisticsEnabled,
                  !isClearing,
                  !isBlockedDeleted(uid, generation)
            else { return }
            let finalizationBefore = finalizationRevision
            let pendingCount = try await repository.pendingCount(ownerScope: uid)
            await finalCountReadHookForTesting?()
            let rejected = try await repository.rejectedCount(ownerScope: uid)
            guard isCurrent(uid, generation) else { return }
            // A row finalized while the counts were being read already set
            // `.pending`; never overwrite that truth with a stale `.synced`.
            guard finalizationRevision == finalizationBefore else { return }
            rejectedCount = rejected
            status = pendingCount > 0 ? .pending : .synced
            if pendingCount > 0 {
                needsResync = true
            }
        } catch is CancellationError {
            return
        } catch ListeningSessionRepositoryError.staleAuthGeneration {
            return
        } catch ListeningSessionRepositoryError.staleClearEpoch,
                ListeningSessionRepositoryError.staleClearGeneration {
            return
        } catch ListeningSessionRepositoryError.accountDeletionPending {
            if isCurrent(uid, generation) { status = .error }
        } catch {
            guard isCurrent(uid, generation) else { return }
            handleSyncError(error, uid: uid, generation: generation)
        }
    }

    private func handleSyncError(_ error: Error, uid: String, generation: UInt64) {
        if isCancellationError(error) { return }
        if let v2 = error as? V2Error {
            if v2.code == "ACCOUNT_DELETING" {
                blockedDeletedSessions.insert(
                    DeletedSessionKey(uid: uid, generation: generation)
                )
                status = .error
                return
            }
            if v2.isUnauthorized || v2.status == 413 || v2.code == "PAYLOAD_TOO_LARGE" {
                status = .error
                return
            }
            status = .error
            if v2.retryable {
                scheduleSilentRetry(uid: uid, generation: generation)
            }
            return
        }
        if let clientError = error as? HTTPClient.ClientError {
            if case .cancelled = clientError { return }
            status = .offline
            scheduleSilentRetry(uid: uid, generation: generation)
            return
        }
        if error is URLError || (error as? APIClient.APIError) == .network {
            status = .offline
            scheduleSilentRetry(uid: uid, generation: generation)
            return
        }
        status = .error
    }

    private func scheduleSilentRetry(uid: String, generation: UInt64) {
        guard isCurrent(uid, generation),
              !isBlockedDeleted(uid, generation)
        else { return }
        retryTask?.cancel()
        let delay = retryDelay
        retryTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.retryTask = nil
            guard self.isCurrent(uid, generation) else { return }
            await self.prepareAndStart(uid: uid, generation: generation)
        }
    }

    private func cancelScheduledWork() {
        debounceTask?.cancel()
        debounceTask = nil
        retryTask?.cancel()
        retryTask = nil
        syncTask?.cancel()
        syncTask = nil
        activeSyncID = nil
        needsResync = false
    }
}
