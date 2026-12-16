import Darwin
import Foundation
import Observation
import AnycastKit

/// Lock-protected record of the newest local-mutation sequence announced for
/// each scope. Notifications update it synchronously on the posting thread so
/// a sync loop can reject a stale "all clear" snapshot on the main actor.
nonisolated final class MomentMutationSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var sequences: [String: Int64] = [:]

    func record(ownerScope: String, sequence: Int64) {
        lock.withLock {
            sequences[ownerScope] = max(sequences[ownerScope] ?? 0, sequence)
        }
    }

    func sequence(ownerScope: String) -> Int64 {
        lock.withLock { sequences[ownerScope] ?? 0 }
    }
}

/// Coordinates owner-scoped Moments with the signed-in account: serializes
/// local writes/claim/deletion cleanup through an app-owned queue, claims
/// signed-out rows on sign-in, drains pending upserts in <= 40-row batches and
/// pulls every `has_more` page, and exposes a truthful observable sync status
/// for the UI.
@MainActor
@Observable
final class MomentsSyncController {

    enum SyncStatus: Equatable, Sendable {
        case signedOut
        case synced
        case syncing
        case pending
        case partial
        case offline
        case error
    }

    enum AccessError: Error, Equatable, Sendable {
        case importPending
    }

    struct DeletionBeginResult {
        let phase: AccountDeletionPhase
        let createdPendingRequest: Bool
    }

    struct ArchiveCleanupRecovery: Equatable, Sendable {
        let digest: String
        let filename: String
        let reason: String
    }

    private struct DeletedSessionKey: Hashable {
        let uid: String
        let generation: UInt64
    }

    let repository: MomentRepository
    let writeQueue: MomentsWriteQueue
    let importGate: MomentsImportGate
    private let api: APIClient
    private let auth: AuthController
    private let momentsDirectory: URL
    private let debounceDelay: Duration
    private let foregroundThrottle: TimeInterval
    private let retryDelay: Duration
    private let now: @Sendable () -> Date

    private(set) var status: SyncStatus = .signedOut
    private(set) var rejectedCount: Int = 0
    private(set) var importRecovery: LegacyMomentsRecovery?
    private(set) var archiveCleanupRecovery: [ArchiveCleanupRecovery] = []
    /// Production wiring performs guarded sign-out after restart cleanup of
    /// a confirmed-deleted session. If absent, the stopped (uid, generation)
    /// still blocks claim/sync until a fresh verified session appears.
    var performConfirmedDeletionSignOut: (@MainActor (_ uid: String, _ generation: UInt64) async throws -> Void)?
    /// Invoked on every confirmed deletion cleanup (live flow and pending
    /// recovery) so sibling owner-scoped stores can purge alongside Moments.
    var onConfirmedAccountDeletion: (@MainActor (_ uid: String) async throws -> Void)?

    private var isStarted = false
    private var observeToken: UUID?
    private let mutationSignal = MomentMutationSignal()
    nonisolated(unsafe) private var notificationTokens: [NSObjectProtocol] = []

    private var syncTask: Task<Void, Never>?
    private var activeSyncID: UUID?
    private var debounceTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?

    private var needsResync = false
    private var lastForegroundSyncAt: Date?
    private var stoppedAccountUID: String?
    private var stoppedDeletedSessions: Set<DeletedSessionKey> = []
    private var unresolvedDeletionUIDs: Set<String> = []
    private var claimedSession: (uid: String, generation: UInt64)?
    private var claimNeedsRetry = false

    init(
        database: AppDatabase,
        api: APIClient,
        auth: AuthController,
        momentsDirectory: URL,
        importGate: MomentsImportGate? = nil,
        debounceDelay: Duration = .seconds(2),
        foregroundThrottle: TimeInterval = 60,
        retryDelay: Duration = .seconds(5),
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        let repository = database.momentRepository()
        let gate = importGate ?? MomentsImportGate.resolved()
        self.repository = repository
        self.importGate = gate
        self.writeQueue = MomentsWriteQueue(repository: repository, auth: auth, importGate: gate)
        self.api = api
        self.auth = auth
        self.momentsDirectory = momentsDirectory
        self.debounceDelay = debounceDelay
        self.foregroundThrottle = foregroundThrottle
        self.retryDelay = retryDelay
        self.now = now
    }

    deinit {
        for token in notificationTokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    // MARK: - Owner scope

    /// The only owner scope UI reads and writes: the signed-in UID, or `""`
    /// while signed out. Rows owned by a previous account stay on disk but
    /// remain hidden until that same UID signs in again.
    var currentOwnerScope: String {
        auth.currentUID ?? ""
    }

    // MARK: - Lifecycle

    func start() async {
        guard !isStarted else { return }
        isStarted = true
        observeToken = auth.addUIDObserver { [weak self] uid in
            self?.handleAuthChange(uid: uid)
        }
        installMutationObserver()
        await prepareAndStart(uid: auth.currentUID, generation: auth.authGeneration)
    }

    /// Called from scene foreground. Retries blocked import/claim/deletion
    /// recovery first; otherwise starts a throttled sync.
    func applicationDidBecomeActive() {
        if let uid = auth.currentUID, !uid.isEmpty,
           isStoppedDeletedSession(uid, auth.authGeneration) {
            status = .error
            return
        }
        if !importGate.isResolved || claimNeedsRetry || !unresolvedDeletionUIDs.isEmpty {
            let uid = auth.currentUID
            let generation = auth.authGeneration
            Task { [weak self] in
                await self?.prepareAndStart(uid: uid, generation: generation)
            }
            return
        }
        guard let uid = auth.currentUID, !uid.isEmpty else {
            status = .signedOut
            return
        }
        guard stoppedAccountUID != uid, !unresolvedDeletionUIDs.contains(uid) else {
            if unresolvedDeletionUIDs.contains(uid) { status = .error }
            return
        }
        let timestamp = now()
        if let last = lastForegroundSyncAt,
           timestamp.timeIntervalSince(last) < foregroundThrottle {
            return
        }
        lastForegroundSyncAt = timestamp
        startSyncIfNeeded(uid: uid, generation: auth.authGeneration)
    }

    /// Requests an immediate sync, retrying import/claim/deletion work first
    /// when any of it is still pending.
    func requestSync() {
        guard let uid = auth.currentUID, !uid.isEmpty else {
            status = .signedOut
            return
        }
        guard !isStoppedDeletedSession(uid, auth.authGeneration) else {
            status = .error
            return
        }
        if !importGate.isResolved || claimNeedsRetry || !unresolvedDeletionUIDs.isEmpty
            || claimedSession?.uid != uid || claimedSession?.generation != auth.authGeneration {
            let generation = auth.authGeneration
            Task { [weak self] in
                await self?.prepareAndStart(uid: uid, generation: generation)
            }
            return
        }
        guard stoppedAccountUID != uid, !unresolvedDeletionUIDs.contains(uid) else {
            status = .error
            return
        }
        debounceTask?.cancel()
        debounceTask = nil
        retryTask?.cancel()
        retryTask = nil
        startSyncIfNeeded(uid: uid, generation: auth.authGeneration)
    }

    // MARK: - Owner-scoped convenience accessors

    func activeMoments() async throws -> [Moment] {
        guard importGate.isResolved else { throw AccessError.importPending }
        return try await repository.listActiveMoments(ownerScope: currentOwnerScope)
    }

    func addMoment(_ moment: Moment) async throws -> MomentAddResult {
        let task = writeQueue.add(moment)
        switch await task.value {
        case .success(let result):
            return result
        case .failure(let error):
            throw error
        }
    }

    func removeMoment(id: UUID) async throws -> Bool {
        let task = writeQueue.remove(id: id)
        switch await task.value {
        case .success(let removed):
            return removed
        case .failure(let error):
            throw error
        }
    }

    func updateMomentNote(id: UUID, note: String?) async throws -> Bool {
        let task = writeQueue.updateNote(id: id, note: note)
        switch await task.value {
        case .success(let updated):
            return updated
        case .failure(let error):
            throw error
        }
    }



    // MARK: - Import gate

    @discardableResult
    private func resolveImportGateIfNeeded() async -> Bool {
        if importGate.isResolved {
            importRecovery = importGate.recovery
            return true
        }
        do {
            _ = try await importGate.ensureResolved()
            importRecovery = importGate.recovery
            return true
        } catch {
            importRecovery = nil
            return false
        }
    }

    // MARK: - Auth transitions

    private func handleAuthChange(uid: String?) {
        cancelScheduledWork()
        NotificationCenter.default.post(name: MomentRepository.didChangeNotification, object: nil)
        if stoppedAccountUID != uid { stoppedAccountUID = nil }
        claimedSession = nil
        claimNeedsRetry = false
        guard let uid, !uid.isEmpty else {
            status = .signedOut
            rejectedCount = 0
            return
        }
        // Reset immediately on every UID transition (including A -> B) so
        // the previous account's `synced` status never lingers under the new
        // account while preparation runs.
        status = .syncing
        rejectedCount = 0
        let generation = auth.authGeneration
        Task { [weak self] in
            await self?.prepareAndStart(uid: uid, generation: generation)
        }
    }

    private func prepareAndStart(uid: String?, generation: UInt64) async {
        let gateResolved = await resolveImportGateIfNeeded()
        if let uid, !uid.isEmpty, !isCurrent(uid, generation) { return }
        guard gateResolved else {
            if auth.currentUID == uid { status = .error }
            return
        }
        let currentSessionConfirmedDeleted: Bool
        do {
            currentSessionConfirmedDeleted = try await reconcileAccountDeletions(
                currentUID: uid, generation: generation
            )
        } catch {
            if uid == nil || isCurrent(uid ?? "", generation) { status = .error }
            return
        }
        guard let uid, !uid.isEmpty else {
            if auth.currentUID == nil { status = .signedOut }
            return
        }
        guard isCurrent(uid, generation) else { return }
        guard !currentSessionConfirmedDeleted,
              !isStoppedDeletedSession(uid, generation)
        else {
            status = .error
            return
        }
        guard stoppedAccountUID != uid, !unresolvedDeletionUIDs.contains(uid) else {
            status = .error
            return
        }

        do {
            try await ensureClaimed(uid: uid, generation: generation)
        } catch MomentRepositoryError.staleAuthGeneration {
            return
        } catch {
            if isCurrent(uid, generation) { status = .error }
            return
        }
        guard isCurrent(uid, generation) else { return }

        do {
            let snapshot = try await repository.syncSnapshot(ownerScope: uid)
            guard isCurrent(uid, generation) else { return }
            mutationSignal.record(
                ownerScope: uid, sequence: snapshot.localMutationSequence
            )
            rejectedCount = snapshot.rejectedCount
            status = snapshot.pendingCount > 0
                ? .pending
                : (snapshot.rejectedCount > 0 ? .partial : .syncing)
        } catch {
            if isCurrent(uid, generation) { status = .error }
            return
        }
        startSyncIfNeeded(uid: uid, generation: generation)
    }

    private func ensureClaimed(uid: String, generation: UInt64) async throws {
        if claimedSession?.uid == uid, claimedSession?.generation == generation {
            claimNeedsRetry = false
            return
        }
        let snapshot = auth.requestSnapshot
        do {
            _ = try await writeQueue.enqueueBarrier { repository in
                try await repository.claimAnonymous(ownerScope: uid) {
                    let current = snapshot.current()
                    return current.uid == uid && current.generation == generation
                }
            }
        } catch {
            claimNeedsRetry = true
            throw error
        }
        guard isCurrent(uid, generation) else { return }
        claimedSession = (uid, generation)
        claimNeedsRetry = false
    }

    // MARK: - Local mutation triggers (2 s debounce)

    private func installMutationObserver() {
        let sessionSnapshot = auth.requestSnapshot
        let signal = mutationSignal
        let signalToken = NotificationCenter.default.addObserver(
            forName: MomentRepository.didMutateLocallyNotification,
            object: nil,
            queue: nil
        ) { notification in
            guard let ownerScope = notification.userInfo?["ownerScope"] as? String,
                  let sequence = notification.userInfo?["mutationSequence"] as? Int64,
                  ownerScope == (sessionSnapshot.current().uid ?? "")
            else { return }
            signal.record(ownerScope: ownerScope, sequence: sequence)
        }
        notificationTokens.append(signalToken)

        let token = NotificationCenter.default.addObserver(
            forName: MomentRepository.didMutateLocallyNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let ownerScope = notification.userInfo?["ownerScope"] as? String
            Task { @MainActor [weak self] in
                self?.handleLocalMutation(ownerScope: ownerScope)
            }
        }
        notificationTokens.append(token)
    }

    private func handleLocalMutation(ownerScope: String?) {
        guard let uid = auth.currentUID, !uid.isEmpty else {
            status = .signedOut
            return
        }
        guard ownerScope == uid else { return }
        guard !isStoppedDeletedSession(uid, auth.authGeneration),
              !unresolvedDeletionUIDs.contains(uid),
              stoppedAccountUID != uid
        else {
            status = .error
            return
        }
        status = .pending
        scheduleDebouncedSync(uid: uid)
    }

    private func scheduleDebouncedSync(uid: String) {
        debounceTask?.cancel()
        let generation = auth.authGeneration
        let delay = debounceDelay
        debounceTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            guard self.isCurrent(uid, generation) else { return }
            self.debounceTask = nil
            if self.claimNeedsRetry || !self.importGate.isResolved
                || self.unresolvedDeletionUIDs.contains(uid)
                || self.claimedSession?.uid != uid
                || self.claimedSession?.generation != generation {
                await self.prepareAndStart(uid: uid, generation: generation)
            } else {
                self.startSyncIfNeeded(uid: uid, generation: generation)
            }
        }
    }

    // MARK: - Account deletion coordination

    func accountDeletionPhase(for uid: String) async throws -> AccountDeletionPhase? {
        try await repository.accountDeletionPhase(for: uid)
    }

    /// Serializes behind pending local writes and durably records
    /// `pending_request` before any DELETE request leaves the device. Throws
    /// on storage failure so the flow aborts before sending DELETE.
    @discardableResult
    func beginAccountDeletion(uid: String) async throws -> DeletionBeginResult {
        guard !uid.isEmpty else { throw MomentRepositoryError.accountDeletionPending(uid) }
        cancelScheduledWork()
        let result: DeletionBeginResult
        do {
            result = try await writeQueue.enqueueBarrier { repository in
                if let existing = try await repository.accountDeletionPhase(for: uid) {
                    return DeletionBeginResult(
                        phase: existing,
                        createdPendingRequest: false
                    )
                }
                try await repository.setAccountDeletionPhase(.pendingRequest, for: uid)
                return DeletionBeginResult(
                    phase: .pendingRequest,
                    createdPendingRequest: true
                )
            }
        } catch {
            if let current = auth.currentUID, !current.isEmpty {
                let generation = auth.authGeneration
                Task { [weak self] in
                    await self?.prepareAndStart(uid: current, generation: generation)
                }
            }
            throw error
        }
        if result.phase == .pendingRequest
            || result.phase == .confirmedPurging
            || result.phase == .confirmedCleanup {
            unresolvedDeletionUIDs.insert(uid)
        }
        return result
    }

    /// Clears a `pending_request` marker that was created by a flow which
    /// aborted before any DELETE was ever dispatched. Existing/ambiguous
    /// markers are never cleared by this method's caller.
    @discardableResult
    func cancelUnsentAccountDeletion(uid: String) async throws -> Bool {
        guard !uid.isEmpty else { return false }
        let cleared = try await writeQueue.enqueueBarrier { repository -> Bool in
            guard let phase = try await repository.accountDeletionPhase(for: uid),
                  phase == .pendingRequest
            else { return false }
            try await repository.clearAccountDeletionPhase(for: uid)
            return true
        }
        if cleared { unresolvedDeletionUIDs.remove(uid) }
        return cleared
    }

    /// Positive server confirmation path: durably transitions to
    /// `confirmed_purging`, then atomically purges rows/cursor and cleans up
    /// only confirmed target-owned complete archives. Failures retain the
    /// durable marker for retry and throw so sign-out never happens early.
    func confirmAndPurgeAccountDeletion(
        uid: String,
        generation: UInt64? = nil
    ) async throws {
        guard !uid.isEmpty else { return }
        if let generation {
            stoppedDeletedSessions.insert(DeletedSessionKey(uid: uid, generation: generation))
        }
        cancelScheduledWork()
        try await writeQueue.enqueueBarrier { repository in
            try await repository.setAccountDeletionPhase(.confirmedPurging, for: uid)
        }
        unresolvedDeletionUIDs.insert(uid)
        try await performConfirmedCleanup(uid: uid)
    }

    /// Retries any durable deletion cleanup phases (called on foreground,
    /// start, and session preparation).
    func reconcilePendingAccountDeletions() async throws {
        let uid = auth.currentUID
        let generation = auth.authGeneration
        _ = try await reconcileAccountDeletions(currentUID: uid, generation: generation)
    }

    /// Returns true when the current `(uid, generation)` was confirmed
    /// deleted during this reconciliation and must not claim or sync.
    private func reconcileAccountDeletions(
        currentUID: String?,
        generation: UInt64
    ) async throws -> Bool {
        let phases = try await repository.allAccountDeletionPhases()
        unresolvedDeletionUIDs = Set(phases.keys)
        var currentSessionStopped = false
        for (uid, phase) in phases.sorted(by: { $0.key < $1.key }) {
            switch phase {
            case .pendingRequest:
                // Never infer deletion outcome from nil/switched auth state.
                guard let currentUID, currentUID == uid else { continue }
                guard isCurrent(uid, generation) else { continue }
                let confirmed = try await verifyPendingDeletion(
                    uid: uid, generation: generation
                )
                if confirmed, auth.currentUID == uid, auth.authGeneration == generation {
                    currentSessionStopped = true
                }
            case .confirmedPurging, .confirmedCleanup:
                let wasCurrentSession = currentUID == uid && isCurrent(uid, generation)
                if wasCurrentSession {
                    // Mark stopped BEFORE any irreversible cleanup so a
                    // failure or later preparation can never claim rows or
                    // restart sync for the deleted session.
                    stoppedDeletedSessions.insert(
                        DeletedSessionKey(uid: uid, generation: generation)
                    )
                    currentSessionStopped = true
                }
                try await performConfirmedCleanup(uid: uid)
                if wasCurrentSession {
                    try await performConfirmedDeletionSignOutIfConfigured(
                        uid: uid, generation: generation
                    )
                }
            }
        }
        return currentSessionStopped
    }

    private func verifyPendingDeletion(
        uid: String,
        generation: UInt64
    ) async throws -> Bool {
        guard auth.currentUID == uid, auth.authGeneration == generation else { return false }
        do {
            _ = try await api.syncMomentsV2(
                expectedUID: uid,
                expectedGeneration: generation,
                cursor: 0,
                upserts: []
            )
            // 200 proves the account is still active; retain the pending
            // request uncertainty and keep writes gated rather than purging.
            return false
        } catch let error as V2Error where error.code == "ACCOUNT_DELETING" {
            stoppedDeletedSessions.insert(DeletedSessionKey(uid: uid, generation: generation))
            try await confirmAndPurgeAccountDeletion(uid: uid, generation: generation)
            try await performConfirmedDeletionSignOutIfConfigured(
                uid: uid, generation: generation
            )
            return true
        } catch let error as APIClient.APIError where error == .uidMismatch {
            return false
        } catch {
            // Unauthorized/network/other failures remain uncertain; retry on a
            // later trigger without purging or signing out.
            return false
        }
    }

    private func performConfirmedDeletionSignOutIfConfigured(
        uid: String,
        generation: UInt64
    ) async throws {
        if let signOut = performConfirmedDeletionSignOut {
            try await signOut(uid, generation)
        }
    }

    private func performConfirmedCleanup(uid: String) async throws {
        let phase = try await repository.accountDeletionPhase(for: uid)
        guard phase != nil else {
            unresolvedDeletionUIDs.remove(uid)
            return
        }
        try await onConfirmedAccountDeletion?(uid)
        let items = try await repository.deletionArchiveCleanupItems(ownerScope: uid)
        if items.isEmpty {
            try await writeQueue.enqueueBarrier { repository in
                _ = try await repository.purgeConfirmedDeletion(
                    ownerScope: uid,
                    nextPhase: nil,
                    clearingImportDigests: []
                )
            }
            unresolvedDeletionUIDs.remove(uid)
            return
        }
        try await writeQueue.enqueueBarrier { repository in
            _ = try await repository.purgeConfirmedDeletion(
                ownerScope: uid,
                nextPhase: .confirmedCleanup,
                clearingImportDigests: []
            )
        }
        let fileManager = FileManager.default
        for item in items {
            for filename in item.filenames {
                let url = momentsDirectory.appendingPathComponent(filename)
                switch cleanupFileStatus(at: url, expectedDigest: item.digest) {
                case .missing:
                    continue
                case .preserved(let reason):
                    archiveCleanupRecovery.append(
                        ArchiveCleanupRecovery(
                            digest: item.digest,
                            filename: filename,
                            reason: reason
                        )
                    )
                case .deletable:
                    try fileManager.removeItem(at: url)
                }
            }
        }
        try await writeQueue.enqueueBarrier { repository in
            try await repository.finishDeletionCleanup(
                ownerScope: uid,
                clearedDigests: items.map(\.digest)
            )
        }
        unresolvedDeletionUIDs.remove(uid)
    }

    private enum CleanupFileStatus {
        case missing
        case deletable
        case preserved(String)
    }

    /// Only a regular file whose actual bytes match the imported legacy
    /// digest may be removed. Anything replaced or non-regular is preserved
    /// untouched and reported as recovery.
    private func cleanupFileStatus(
        at url: URL,
        expectedDigest: String
    ) -> CleanupFileStatus {
        var fileStat = stat()
        if lstat(url.path, &fileStat) != 0 {
            return errno == ENOENT ? .missing : .preserved("stat_failed")
        }
        guard (fileStat.st_mode & S_IFMT) == S_IFREG else {
            return .preserved("not_regular_file")
        }
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            return .preserved("read_failed")
        }
        guard LegacyMomentsMigrator.fingerprint(of: data) == expectedDigest else {
            return .preserved("digest_mismatch")
        }
        return .deletable
    }

    // MARK: - Sync loop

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

    private func isCurrent(_ uid: String, _ generation: UInt64) -> Bool {
        auth.currentUID == uid && auth.authGeneration == generation
    }

    private func isStoppedDeletedSession(_ uid: String, _ generation: UInt64) -> Bool {
        stoppedDeletedSessions.contains(DeletedSessionKey(uid: uid, generation: generation))
    }

    private func startSyncIfNeeded(uid: String, generation: UInt64) {
        guard isCurrent(uid, generation),
              importGate.isResolved,
              stoppedAccountUID != uid,
              !isStoppedDeletedSession(uid, generation),
              !unresolvedDeletionUIDs.contains(uid)
        else { return }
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
            await self.runSyncLoop(uid: uid, generation: generation)
            guard self.activeSyncID == runID else { return }
            self.activeSyncID = nil
            self.syncTask = nil
            if self.needsResync {
                self.needsResync = false
                if self.isCurrent(uid, generation) {
                    self.startSyncIfNeeded(uid: uid, generation: generation)
                }
            }
        }
    }

    private func runSyncLoop(uid: String, generation: UInt64) async {
        guard isCurrent(uid, generation),
              importGate.isResolved,
              stoppedAccountUID != uid,
              !isStoppedDeletedSession(uid, generation),
              !unresolvedDeletionUIDs.contains(uid)
        else { return }

        status = .syncing
        var sentAnyRequest = false
        var lastHasMore = false

        do {
            while true {
                try Task.checkCancellation()
                guard isCurrent(uid, generation),
                      importGate.isResolved,
                      stoppedAccountUID != uid,
                      !isStoppedDeletedSession(uid, generation),
                      !unresolvedDeletionUIDs.contains(uid)
                else { return }

                let pending = try await repository.pendingUploadRows(ownerScope: uid, limit: 40)
                guard isCurrent(uid, generation),
                      !unresolvedDeletionUIDs.contains(uid)
                else { return }

                if !pending.isEmpty {
                    let cursor = try await repository.momentsCursor(ownerScope: uid)
                    guard isCurrent(uid, generation) else { return }
                    let batch = try await makeBatch(
                        pending: pending, cursor: cursor, ownerScope: uid
                    )
                    guard isCurrent(uid, generation) else { return }
                    if batch.upserts.isEmpty {
                        continue
                    }
                    let response = try await api.syncMomentsV2(
                        expectedUID: uid,
                        expectedGeneration: generation,
                        cursor: cursor,
                        upserts: batch.upserts
                    )
                    guard isCurrent(uid, generation),
                          !unresolvedDeletionUIDs.contains(uid),
                          stoppedAccountUID != uid
                    else { return }
                    try await repository.applySyncResponse(
                        ownerScope: uid,
                        submittedRevisions: batch.revisions,
                        response: response
                    )
                    guard isCurrent(uid, generation) else { return }
                    sentAnyRequest = true
                    lastHasMore = response.hasMore
                    continue
                }

                if lastHasMore || !sentAnyRequest {
                    let cursor = try await repository.momentsCursor(ownerScope: uid)
                    guard isCurrent(uid, generation) else { return }
                    let response = try await api.syncMomentsV2(
                        expectedUID: uid,
                        expectedGeneration: generation,
                        cursor: cursor,
                        upserts: []
                    )
                    guard isCurrent(uid, generation),
                          !unresolvedDeletionUIDs.contains(uid),
                          stoppedAccountUID != uid
                    else { return }
                    try await repository.applySyncResponse(
                        ownerScope: uid,
                        submittedRevisions: [:],
                        response: response
                    )
                    guard isCurrent(uid, generation) else { return }
                    sentAnyRequest = true
                    lastHasMore = response.hasMore
                    continue
                }
                break
            }

            guard isCurrent(uid, generation) else { return }
            let snapshot = try await repository.syncSnapshot(ownerScope: uid)
            guard isCurrent(uid, generation),
                  !unresolvedDeletionUIDs.contains(uid),
                  stoppedAccountUID != uid
            else { return }
            rejectedCount = snapshot.rejectedCount
            if snapshot.localMutationSequence != mutationSignal.sequence(ownerScope: uid) {
                // A local mutation raced the snapshot; never report synced
                // from a stale all-clear.
                status = .pending
                needsResync = true
                return
            }
            if snapshot.pendingCount > 0 {
                status = .pending
                needsResync = true
            } else if snapshot.rejectedCount > 0 {
                status = .partial
            } else {
                status = .synced
            }
        } catch is CancellationError {
            return
        } catch MomentRepositoryError.accountDeletionPending {
            guard isCurrent(uid, generation) else { return }
            unresolvedDeletionUIDs.insert(uid)
            status = .error
        } catch MomentRepositoryError.staleAuthGeneration {
            return
        } catch let error as APIClient.APIError where error == .uidMismatch {
            return
        } catch {
            guard isCurrent(uid, generation),
                  !unresolvedDeletionUIDs.contains(uid)
            else { return }
            handleSyncError(error, uid: uid, generation: generation)
        }
    }

    private func makeBatch(
        pending: [MomentRow],
        cursor: Int,
        ownerScope: String
    ) async throws -> (upserts: [V2MomentUpsert], revisions: [String: Int64]) {
        var upserts: [V2MomentUpsert] = []
        var revisions: [String: Int64] = [:]
        for row in pending {
            let upsert = row.syncUpsert
            let candidate = upserts + [upsert]
            let bodyBytes = (try? APIClient.encodeMomentSyncRequest(cursor: cursor, upserts: candidate))?.count
                ?? Int.max
            if bodyBytes <= APIClient.momentSyncMaxBodyBytes {
                upserts = candidate
                revisions[upsert.id] = row.localRevision
                continue
            }
            if upserts.isEmpty {
                // One row cannot fit in any legal request: keep it locally
                // marked rejected only if its revision is still unchanged.
                _ = try await repository.markSyncRejected(
                    ownerScope: ownerScope,
                    id: row.id,
                    expectedRevision: row.localRevision
                )
                continue
            }
            break
        }
        return (upserts, revisions)
    }

    private func handleSyncError(_ error: Error, uid: String, generation: UInt64) {
        if let v2 = error as? V2Error {
            if v2.code == "ACCOUNT_DELETING" {
                stoppedAccountUID = uid
                status = .error
                return
            }
            if v2.status == 413 || v2.code == "PAYLOAD_TOO_LARGE" {
                status = .error
                return
            }
            if v2.isUnauthorized {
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
              stoppedAccountUID != uid,
              !isStoppedDeletedSession(uid, generation),
              !unresolvedDeletionUIDs.contains(uid)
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
            guard self.isCurrent(uid, generation),
                  self.stoppedAccountUID != uid,
                  !self.unresolvedDeletionUIDs.contains(uid)
            else { return }
            self.retryTask = nil
            self.startSyncIfNeeded(uid: uid, generation: generation)
        }
    }
}
