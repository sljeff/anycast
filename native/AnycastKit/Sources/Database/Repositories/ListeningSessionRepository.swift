import Foundation
import GRDB

/// Durable intent for `DELETE /api/v2/listening/data`. Persisted before the
/// request leaves the device so an ambiguous timeout/crash can be reconciled
/// idempotently with the same key.
public struct PendingListeningClear: Codable, Equatable, Sendable {
    public let ownerScope: String
    public let idempotencyKey: String

    public init(ownerScope: String, idempotencyKey: String) {
        self.ownerScope = ownerScope
        self.idempotencyKey = idempotencyKey
    }
}

public enum ListeningSessionRepositoryError: Error, Equatable, Sendable {
    case staleAuthGeneration
    case staleClearEpoch
    case staleClearGeneration
    case accountDeletionPending
    case invalidRow(String)
}

/// Owner-scoped persistence for listening history plus device-level sync
/// metadata (`deviceId`, statistics opt-in, generation, cursor, pending
/// clear). Every row operation is keyed by `(ownerScope, id)`.
public struct ListeningSessionRepository: Sendable {
    public static let deviceIdKey = "listening_device_id"
    public static let statisticsEnabledKey = "listening_statistics_enabled"
    /// Legacy single-intent key (read-only compatibility); new intents are
    /// stored per owner scope under `listening_pending_clear:<scope>`.
    public static let pendingClearKey = "listening_pending_clear"
    public static let pendingClearKeyPrefix = "listening_pending_clear:"
    public static let clearGenerationKeyPrefix = "listening_clear_generation:"
    public static let cursorKeyPrefix = "listening_cursor:"
    public static let bootstrappedKeyPrefix = "listening_bootstrapped:"
    public static let clearEpochKeyPrefix = "listening_clear_epoch:"
    /// Posted after any write that can change listening rows, statistics opt-in,
    /// sync state or clear state. UI surfaces observe this to refresh.
    public static let didChangeNotification = Notification.Name("ListeningSessionRepository.didChange")
    /// Posted after a scope's listening rows are confirmed cleared/purged.
    public static let didClearNotification = Notification.Name("ListeningSessionRepository.didClear")

    public let database: AppDatabase
    private let nowMilliseconds: @Sendable () -> Int64

    init(
        database: AppDatabase,
        nowMilliseconds: @escaping @Sendable () -> Int64 = {
            Int64((Date().timeIntervalSince1970 * 1_000).rounded())
        }
    ) {
        self.database = database
        self.nowMilliseconds = nowMilliseconds
    }

    // MARK: - Device-level settings

    @concurrent
    public func isStatisticsEnabled() async throws -> Bool {
        let raw = try await syncStateValue(forKey: Self.statisticsEnabledKey)
        guard let raw else { return true }
        return raw != "0" && raw.lowercased() != "false"
    }

    @concurrent
    public func setStatisticsEnabled(_ enabled: Bool) async throws {
        try await setSyncStateValue(enabled ? "1" : "0", forKey: Self.statisticsEnabledKey)
        Self.postDidChange(ownerScope: nil)
    }

    /// Pseudonymous per-install device id, persisted on first use as a
    /// canonical lowercase UUID.
    @concurrent
    public func deviceId() async throws -> String {
        try await database.queue.write { db in
            if let raw = try Self.syncStateValue(db, key: Self.deviceIdKey),
               let canonical = ListeningSessionRow.canonicalUUID(raw) {
                if canonical != raw {
                    try Self.setSyncStateValue(db, key: Self.deviceIdKey, value: canonical)
                }
                return canonical
            }
            let created = UUID().uuidString.lowercased()
            try Self.setSyncStateValue(db, key: Self.deviceIdKey, value: created)
            return created
        }
    }

    /// Persists `proposed` when no valid device id exists yet, otherwise
    /// returns the already-persisted canonical id.
    @concurrent
    public func ensureDeviceId(_ proposed: String) async throws -> String {
        let candidate = ListeningSessionRow.canonicalUUID(proposed)
            ?? UUID().uuidString.lowercased()
        return try await database.queue.write { db in
            if let raw = try Self.syncStateValue(db, key: Self.deviceIdKey),
               let canonical = ListeningSessionRow.canonicalUUID(raw) {
                if canonical != raw {
                    try Self.setSyncStateValue(db, key: Self.deviceIdKey, value: canonical)
                }
                return canonical
            }
            try Self.setSyncStateValue(db, key: Self.deviceIdKey, value: candidate)
            return candidate
        }
    }

    // MARK: - Sync state

    @concurrent
    public func syncStateValue(forKey key: String) async throws -> String? {
        try await database.queue.read { db in
            try Self.syncStateValue(db, key: key)
        }
    }

    @concurrent
    public func setSyncStateValue(_ value: String, forKey key: String) async throws {
        try await database.queue.write { db in
            try Self.setSyncStateValue(db, key: key, value: value)
        }
    }

    @concurrent
    public func removeSyncStateValue(forKey key: String) async throws {
        try await database.queue.write { db in
            try db.execute(sql: "DELETE FROM syncState WHERE key = ?", arguments: [key])
        }
    }

    @concurrent
    public func clearGeneration(ownerScope: String) async throws -> Int {
        let raw = try await syncStateValue(forKey: Self.clearGenerationKey(ownerScope))
        return max(0, raw.flatMap(Int.init) ?? 0)
    }

    @concurrent
    public func setClearGeneration(_ generation: Int, ownerScope: String) async throws {
        try await setSyncStateValue(
            String(max(0, generation)),
            forKey: Self.clearGenerationKey(ownerScope)
        )
    }

    @concurrent
    public func isGenerationBootstrapped(ownerScope: String) async throws -> Bool {
        try await syncStateValue(forKey: Self.bootstrappedKey(ownerScope)) == "1"
    }

    @concurrent
    public func markGenerationBootstrapped(ownerScope: String, generation: Int) async throws {
        try await database.queue.write { db in
            try Self.setSyncStateValue(
                db, key: Self.clearGenerationKey(ownerScope), value: String(max(0, generation))
            )
            try Self.setSyncStateValue(
                db, key: Self.bootstrappedKey(ownerScope), value: "1"
            )
        }
    }

    @concurrent
    public func cursor(ownerScope: String) async throws -> Int64 {
        let raw = try await syncStateValue(forKey: Self.cursorKey(ownerScope))
        return max(0, raw.flatMap(Int64.init) ?? 0)
    }

    @concurrent
    public func setCursor(_ cursor: Int64, ownerScope: String) async throws {
        try await setSyncStateValue(
            String(max(0, cursor)),
            forKey: Self.cursorKey(ownerScope)
        )
    }

    @concurrent
    public func clearEpoch(ownerScope: String) async throws -> Int64 {
        let raw = try await syncStateValue(forKey: Self.clearEpochKey(ownerScope))
        return max(0, raw.flatMap(Int64.init) ?? 0)
    }

    @concurrent
    public func pendingListeningClear(ownerScope: String) async throws -> PendingListeningClear? {
        try await pendingClear(ownerScope: ownerScope)
    }

    /// The pending clear intent for one owner scope (falling back to the
    /// legacy single-intent record when it belongs to that same scope).
    @concurrent
    public func pendingClear(ownerScope: String) async throws -> PendingListeningClear? {
        try await database.queue.read { db in
            try Self.pendingClear(db, ownerScope: ownerScope)
        }
    }

    /// All outstanding clear intents across scopes, ordered by scope.
    @concurrent
    public func pendingClears() async throws -> [PendingListeningClear] {
        try await database.queue.read { db in
            var results: [PendingListeningClear] = []
            var seenScopes = Set<String>()
            let rows = try Row.fetchAll(
                db,
                sql: """
                SELECT key, value FROM syncState
                WHERE substr(key, 1, length(?)) = ?
                ORDER BY key
                """,
                arguments: [Self.pendingClearKeyPrefix, Self.pendingClearKeyPrefix]
            )
            for row in rows {
                guard let value = row["value"] as String?,
                      let data = value.data(using: .utf8),
                      let pending = try? JSONDecoder().decode(PendingListeningClear.self, from: data)
                else { continue }
                seenScopes.insert(pending.ownerScope)
                results.append(pending)
            }
            if let legacy = try Self.legacyPendingClear(db),
               !seenScopes.contains(legacy.ownerScope) {
                results.append(legacy)
            }
            return results.sorted { $0.ownerScope < $1.ownerScope }
        }
    }

    /// Backwards-compatible single-intent accessor; when multiple scopes have
    /// outstanding intents it returns the first by scope order.
    @concurrent
    public func pendingClear() async throws -> PendingListeningClear? {
        try await pendingClears().first
    }

    /// Persists the pending clear intent for `ownerScope`; an existing intent
    /// for that exact scope is returned unchanged so retries reuse the same
    /// idempotency key. Intents for other scopes are never overwritten.
    @concurrent
    @discardableResult
    public func beginPendingClear(
        ownerScope: String,
        idempotencyKey: String? = nil
    ) async throws -> PendingListeningClear {
        let key = idempotencyKey ?? UUID().uuidString.lowercased()
        return try await database.queue.write { db in
            if let existing = try Self.pendingClear(db, ownerScope: ownerScope),
               existing.ownerScope == ownerScope {
                return existing
            }
            let pending = PendingListeningClear(ownerScope: ownerScope, idempotencyKey: key)
            let data = try JSONEncoder().encode(pending)
            try Self.setSyncStateValue(
                db,
                key: Self.pendingClearKey(ownerScope: ownerScope),
                value: String(decoding: data, as: UTF8.self)
            )
            return pending
        }
    }

    @concurrent
    public func clearPendingClear(ownerScope: String, idempotencyKey: String) async throws {
        try await database.queue.write { db in
            let storageKey = Self.pendingClearKey(ownerScope: ownerScope)
            if let raw = try Self.syncStateValue(db, key: storageKey),
               let data = raw.data(using: .utf8),
               let existing = try? JSONDecoder().decode(PendingListeningClear.self, from: data),
               existing.ownerScope == ownerScope,
               existing.idempotencyKey == idempotencyKey {
                try db.execute(
                    sql: "DELETE FROM syncState WHERE key = ?",
                    arguments: [storageKey]
                )
            }
            if let legacy = try Self.legacyPendingClear(db),
               legacy.ownerScope == ownerScope,
               legacy.idempotencyKey == idempotencyKey {
                try db.execute(
                    sql: "DELETE FROM syncState WHERE key = ?",
                    arguments: [Self.pendingClearKey]
                )
            }
        }
    }

    /// Atomically confirms a clear receipt: verifies auth generation AND that
    /// the exact `(ownerScope, idempotencyKey)` pending intent is still
    /// present before deleting rows, updating generation/cursor and clearing
    /// the intent. Returns the deleted row count for the single winning
    /// transaction, or nil when the intent no longer matches (a duplicate or
    /// stale receipt must not purge later data).
    @concurrent
    @discardableResult
    public func commitConfirmedClear(
        ownerScope: String,
        idempotencyKey: String,
        newClearGeneration: Int,
        cursor: Int64 = 0,
        isValid: (@Sendable () -> Bool)? = nil
    ) async throws -> Int? {
        let clearedCount = try await database.queue.write { db -> Int? in
            if let isValid, !isValid() {
                throw ListeningSessionRepositoryError.staleAuthGeneration
            }
            guard let pending = try Self.pendingClear(db, ownerScope: ownerScope),
                  pending.ownerScope == ownerScope,
                  pending.idempotencyKey == idempotencyKey
            else { return nil }

            let count = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM listeningSession WHERE ownerScope = ?",
                arguments: [ownerScope]
            ) ?? 0
            try db.execute(
                sql: "DELETE FROM listeningSession WHERE ownerScope = ?",
                arguments: [ownerScope]
            )
            try Self.setSyncStateValue(
                db, key: Self.clearGenerationKey(ownerScope),
                value: String(max(0, newClearGeneration))
            )
            try Self.setSyncStateValue(
                db, key: Self.cursorKey(ownerScope),
                value: String(max(0, cursor))
            )
            try Self.setSyncStateValue(
                db, key: Self.bootstrappedKey(ownerScope), value: "1"
            )
            try Self.bumpClearEpoch(db, ownerScope: ownerScope)
            try Self.deletePendingClear(db, ownerScope: ownerScope)
            return count
        }
        if let clearedCount {
            Self.postDidChange(ownerScope: ownerScope)
            Self.postDidClear(ownerScope: ownerScope)
        }
        return clearedCount
    }

    // MARK: - Reads

    @concurrent
    public func fetch(ownerScope: String, id: String) async throws -> ListeningSessionRow? {
        let canonical = ListeningSessionRow.canonicalUUID(id) ?? id
        return try await database.queue.read { db in
            try ListeningSessionRow.fetchOne(
                db,
                sql: "SELECT * FROM listeningSession WHERE ownerScope = ? AND id = ?",
                arguments: [ownerScope, canonical]
            )
        }
    }

    @concurrent
    public func list(ownerScope: String, state: ListeningSessionState? = nil) async throws -> [ListeningSessionRow] {
        try await database.queue.read { db in
            if let state {
                return try ListeningSessionRow.fetchAll(
                    db,
                    sql: """
                    SELECT * FROM listeningSession
                    WHERE ownerScope = ? AND state = ?
                    ORDER BY startedAtMs ASC, id ASC
                    """,
                    arguments: [ownerScope, state.rawValue]
                )
            }
            return try ListeningSessionRow.fetchAll(
                db,
                sql: """
                SELECT * FROM listeningSession
                WHERE ownerScope = ?
                ORDER BY startedAtMs ASC, id ASC
                """,
                arguments: [ownerScope]
            )
        }
    }

    @concurrent
    public func listFinalized(ownerScope: String) async throws -> [ListeningSessionRow] {
        try await list(ownerScope: ownerScope, state: .finalized)
    }

    @concurrent
    public func activeDraft(ownerScope: String) async throws -> ListeningSessionRow? {
        try await database.queue.read { db in
            try ListeningSessionRow.fetchOne(
                db,
                sql: """
                SELECT * FROM listeningSession
                WHERE ownerScope = ? AND state = 'draft'
                ORDER BY createdAtMs DESC, id DESC
                LIMIT 1
                """,
                arguments: [ownerScope]
            )
        }
    }

    @concurrent
    public func count(ownerScope: String) async throws -> Int {
        try await database.queue.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM listeningSession WHERE ownerScope = ?",
                arguments: [ownerScope]
            ) ?? 0
        }
    }

    @concurrent
    public func pendingUploadRows(
        ownerScope: String,
        limit: Int = ListeningSessionLimits.maxBatchSessions
    ) async throws -> [ListeningSessionRow] {
        let capped = max(1, min(limit, ListeningSessionLimits.maxBatchSessions))
        return try await database.queue.read { db in
            try ListeningSessionRow.fetchAll(
                db,
                sql: """
                SELECT * FROM listeningSession
                WHERE ownerScope = ? AND state = 'finalized'
                  AND syncedAtMs IS NULL AND syncRejected = 0
                ORDER BY id
                LIMIT ?
                """,
                arguments: [ownerScope, capped]
            )
        }
    }

    @concurrent
    public func pendingCount(ownerScope: String) async throws -> Int {
        try await database.queue.read { db in
            try Int.fetchOne(
                db,
                sql: """
                SELECT COUNT(*) FROM listeningSession
                WHERE ownerScope = ? AND state = 'finalized'
                  AND syncedAtMs IS NULL AND syncRejected = 0
                """,
                arguments: [ownerScope]
            ) ?? 0
        }
    }

    @concurrent
    public func rejectedCount(ownerScope: String) async throws -> Int {
        try await database.queue.read { db in
            try Int.fetchOne(
                db,
                sql: """
                SELECT COUNT(*) FROM listeningSession
                WHERE ownerScope = ? AND state = 'finalized' AND syncRejected = 1
                """,
                arguments: [ownerScope]
            ) ?? 0
        }
    }

    /// Finalized rows for statistics aggregation, ordered by localDay.
    @concurrent
    public func statisticsRows(ownerScope: String) async throws -> [ListeningSessionRow] {
        try await database.queue.read { db in
            try ListeningSessionRow.fetchAll(
                db,
                sql: """
                SELECT * FROM listeningSession
                WHERE ownerScope = ? AND state = 'finalized'
                ORDER BY localDay ASC, startedAtMs ASC, id ASC
                """,
                arguments: [ownerScope]
            )
        }
    }

    // MARK: - Local writes

    @concurrent
    public func insertOrReplace(_ row: ListeningSessionRow) async throws {
        try await database.queue.write { db in
            try Self.ensureWritable(db, ownerScope: row.ownerScope)
            var normalized = row
            if let canonical = ListeningSessionRow.canonicalUUID(normalized.id) {
                normalized.id = canonical
            }
            let projection = ListeningSessionRow.localProjection(
                startedAtMs: normalized.startedAtMs,
                timezoneOffsetMinutes: normalized.timezoneOffsetMinutes
            )
            normalized.localDay = projection.localDay
            normalized.localHour = projection.localHour
            normalized.timezoneOffsetMinutes = ListeningSessionRow.clampedOffsetMinutes(
                normalized.timezoneOffsetMinutes
            )
            let storedGeneration = Int(
                try Self.syncStateValue(db, key: Self.clearGenerationKey(normalized.ownerScope)) ?? "0"
            ) ?? 0
            if normalized.clearGeneration < storedGeneration {
                throw ListeningSessionRepositoryError.staleClearGeneration
            }
            try normalized.insert(db, onConflict: .replace)
        }
        // Draft checkpoints do not affect finalized statistics or sync; only
        // finalized rows should wake observing screens.
        if row.state == ListeningSessionState.finalized.rawValue {
            Self.postDidChange(ownerScope: row.ownerScope)
        }
    }

    @concurrent
    public func upsertDraft(_ row: ListeningSessionRow) async throws {
        var draft = row
        draft.state = ListeningSessionState.draft.rawValue
        draft.syncedAtMs = nil
        draft.syncRejected = 0
        try await insertOrReplace(draft)
    }

    /// Finalizes one draft row in place. Returns the updated row when found.
    @concurrent
    @discardableResult
    public func finalizeDraft(
        ownerScope: String,
        id: String,
        endedAtMs: Int64,
        audibleSeconds: Int,
        completed: Bool,
        startPositionSeconds: Int? = nil,
        endPositionSeconds: Int? = nil,
        episodeDurationSeconds: Int? = nil
    ) async throws -> ListeningSessionRow? {
        let canonical = ListeningSessionRow.canonicalUUID(id) ?? id
        let updated = try await database.queue.write { db -> ListeningSessionRow? in
            try Self.ensureWritable(db, ownerScope: ownerScope)
            guard var row = try ListeningSessionRow.fetchOne(
                db,
                sql: "SELECT * FROM listeningSession WHERE ownerScope = ? AND id = ?",
                arguments: [ownerScope, canonical]
            ) else { return nil }
            row.state = ListeningSessionState.finalized.rawValue
            row.endedAtMs = max(row.startedAtMs, endedAtMs)
            row.audibleSeconds = min(
                ListeningSessionLimits.maxAudibleSeconds,
                max(ListeningSessionLimits.minAudibleSeconds, audibleSeconds)
            )
            row.completed = completed ? 1 : (row.completed == 1 ? 1 : 0)
            if let startPositionSeconds { row.startPositionSeconds = max(0, startPositionSeconds) }
            if let endPositionSeconds { row.endPositionSeconds = max(0, endPositionSeconds) }
            if let episodeDurationSeconds { row.episodeDurationSeconds = max(0, episodeDurationSeconds) }
            row.syncedAtMs = nil
            row.syncRejected = 0
            try row.update(db)
            return row
        }
        if updated != nil { Self.postDidChange(ownerScope: ownerScope) }
        return updated
    }

    @concurrent
    @discardableResult
    public func markCompleted(ownerScope: String, id: String) async throws -> Bool {
        let canonical = ListeningSessionRow.canonicalUUID(id) ?? id
        let changed = try await database.queue.write { db -> Bool in
            try Self.ensureWritable(db, ownerScope: ownerScope)
            try db.execute(
                sql: """
                UPDATE listeningSession SET completed = 1
                WHERE ownerScope = ? AND id = ?
                """,
                arguments: [ownerScope, canonical]
            )
            return db.changesCount > 0
        }
        if changed { Self.postDidChange(ownerScope: ownerScope) }
        return changed
    }

    @concurrent
    public func delete(ownerScope: String, id: String) async throws -> Bool {
        let canonical = ListeningSessionRow.canonicalUUID(id) ?? id
        let deleted = try await database.queue.write { db -> Bool in
            try db.execute(
                sql: "DELETE FROM listeningSession WHERE ownerScope = ? AND id = ?",
                arguments: [ownerScope, canonical]
            )
            return db.changesCount > 0
        }
        if deleted { Self.postDidChange(ownerScope: ownerScope) }
        return deleted
    }

    @concurrent
    public func markSyncRejected(ownerScope: String, id: String) async throws -> Bool {
        let canonical = ListeningSessionRow.canonicalUUID(id) ?? id
        let rejected = try await database.queue.write { db -> Bool in
            try Self.ensureWritable(db, ownerScope: ownerScope)
            guard let row = try ListeningSessionRow.fetchOne(
                db,
                sql: "SELECT * FROM listeningSession WHERE ownerScope = ? AND id = ?",
                arguments: [ownerScope, canonical]
            ), row.isFinalized, row.syncedAtMs == nil, row.syncRejected == 0
            else { return false }
            try db.execute(
                sql: """
                UPDATE listeningSession SET syncRejected = 1
                WHERE ownerScope = ? AND id = ? AND syncedAtMs IS NULL
                """,
                arguments: [ownerScope, canonical]
            )
            return true
        }
        if rejected { Self.postDidChange(ownerScope: ownerScope) }
        return rejected
    }

    // MARK: - Crash recovery

    /// Finalizes leftover `draft` rows once on launch using only their last
    /// persisted progress (never app downtime). Drafts under the 5-second
    /// logical minimum are discarded. Returns `(finalized, discarded)`.
    @concurrent
    @discardableResult
    public func finalizeAbandonedDrafts() async throws -> (finalized: Int, discarded: Int) {
        let result = try await database.queue.write { db -> (finalized: Int, discarded: Int) in
            let drafts = try ListeningSessionRow.fetchAll(
                db, sql: "SELECT * FROM listeningSession WHERE state = 'draft' ORDER BY id"
            )
            var finalized = 0
            var discarded = 0
            for var row in drafts {
                let logicalMs = Int64(row.audibleSeconds) * 1_000
                if row.audibleSeconds < 5 || logicalMs < ListeningSessionLimits.minimumLogicalIntervalMilliseconds {
                    try db.execute(
                        sql: "DELETE FROM listeningSession WHERE ownerScope = ? AND id = ?",
                        arguments: [row.ownerScope, row.id]
                    )
                    discarded += 1
                    continue
                }
                row.state = ListeningSessionState.finalized.rawValue
                row.endedAtMs = max(row.startedAtMs, row.endedAtMs)
                row.audibleSeconds = min(ListeningSessionLimits.maxAudibleSeconds, row.audibleSeconds)
                row.syncedAtMs = nil
                row.syncRejected = 0
                try row.update(db)
                finalized += 1
            }
            return (finalized, discarded)
        }
        if result.finalized > 0 {
            Self.postDidChange(ownerScope: nil)
        }
        return result
    }

    // MARK: - Sync transaction apply

    @concurrent
    public func applySyncResponse(
        ownerScope: String,
        expectedClearEpoch: Int64? = nil,
        expectedClearGeneration: Int? = nil,
        isValid: (@Sendable () -> Bool)? = nil,
        submittedIDs: Set<String> = [],
        acks: [ListeningSessionSyncAck] = [],
        rows: [ListeningSessionWireRow] = [],
        nextCursor: Int64,
        clearGeneration: Int,
        serverTimeMs: Int64,
        markBootstrapped: Bool = true
    ) async throws {
        let normalizedSubmitted = Set(submittedIDs.map { ListeningSessionRow.canonicalUUID($0) ?? $0 })
        try await database.queue.write { db in
            try Self.ensureWritable(db, ownerScope: ownerScope)
            if let isValid, !isValid() {
                throw ListeningSessionRepositoryError.staleAuthGeneration
            }
            if let expectedClearEpoch {
                let storedEpoch = Int64(try Self.syncStateValue(db, key: Self.clearEpochKey(ownerScope)) ?? "0") ?? 0
                guard storedEpoch == expectedClearEpoch else {
                    throw ListeningSessionRepositoryError.staleClearEpoch
                }
            }
            let storedGeneration = Int(try Self.syncStateValue(db, key: Self.clearGenerationKey(ownerScope)) ?? "0") ?? 0
            if let expectedClearGeneration, storedGeneration != expectedClearGeneration {
                throw ListeningSessionRepositoryError.staleClearGeneration
            }

            let ackIDs = Set(acks.map { ListeningSessionRow.canonicalUUID($0.id) ?? $0.id })
            for ack in acks {
                let id = ListeningSessionRow.canonicalUUID(ack.id) ?? ack.id
                guard let stored = try ListeningSessionRow.fetchOne(
                    db,
                    sql: "SELECT * FROM listeningSession WHERE ownerScope = ? AND id = ?",
                    arguments: [ownerScope, id]
                ), stored.isFinalized, stored.syncedAtMs == nil else { continue }
                switch ack.status {
                case .inserted, .duplicate:
                    try db.execute(
                        sql: """
                        UPDATE listeningSession SET syncedAtMs = ?, syncRejected = 0
                        WHERE ownerScope = ? AND id = ? AND syncedAtMs IS NULL
                        """,
                        arguments: [serverTimeMs, ownerScope, id]
                    )
                case .rejected:
                    try db.execute(
                        sql: """
                        UPDATE listeningSession SET syncRejected = 1
                        WHERE ownerScope = ? AND id = ? AND syncedAtMs IS NULL
                        """,
                        arguments: [ownerScope, id]
                    )
                }
            }

            for wire in rows {
                guard let id = ListeningSessionRow.canonicalUUID(wire.id) else { continue }
                let existing = try ListeningSessionRow.fetchOne(
                    db,
                    sql: "SELECT * FROM listeningSession WHERE ownerScope = ? AND id = ?",
                    arguments: [ownerScope, id]
                )
                if let existing {
                    if existing.isDraft { continue }
                    if existing.syncedAtMs == nil && !ackIDs.contains(id) && !normalizedSubmitted.contains(id) {
                        // Preserve a local pending/finalized row that is not
                        // part of this response's acknowledgements.
                        if existing.clearGeneration >= clearGeneration { continue }
                    }
                }
                let row = Self.row(from: wire, ownerScope: ownerScope, clearGeneration: clearGeneration, serverTimeMs: serverTimeMs)
                try row.insert(db, onConflict: .replace)
            }

            try Self.setSyncStateValue(
                db, key: Self.cursorKey(ownerScope), value: String(max(0, nextCursor))
            )
            try Self.setSyncStateValue(
                db, key: Self.clearGenerationKey(ownerScope), value: String(max(0, clearGeneration))
            )
            if markBootstrapped {
                try Self.setSyncStateValue(db, key: Self.bootstrappedKey(ownerScope), value: "1")
            }
        }
        Self.postDidChange(ownerScope: ownerScope)
    }

    /// Applies `reset_required: true`: atomically removes `ownerScope` rows
    /// from older clear generations (never unclaimed `""` rows), records the
    /// new generation, resets the cursor to zero and bumps the local clear
    /// epoch so stale in-flight responses cannot commit.
    @concurrent
    @discardableResult
    public func applyResetRequired(
        ownerScope: String,
        expectedClearEpoch: Int64? = nil,
        isValid: (@Sendable () -> Bool)? = nil,
        clearGeneration: Int
    ) async throws -> Int {
        let deleted = try await database.queue.write { db -> Int in
            if let isValid, !isValid() {
                throw ListeningSessionRepositoryError.staleAuthGeneration
            }
            if let expectedClearEpoch {
                let storedEpoch = Int64(try Self.syncStateValue(db, key: Self.clearEpochKey(ownerScope)) ?? "0") ?? 0
                guard storedEpoch == expectedClearEpoch else {
                    throw ListeningSessionRepositoryError.staleClearEpoch
                }
            }
            let generation = max(0, clearGeneration)
            try db.execute(
                sql: """
                DELETE FROM listeningSession
                WHERE ownerScope = ? AND clearGeneration < ?
                """,
                arguments: [ownerScope, generation]
            )
            var deleted = db.changesCount
            if deleted < 0 { deleted = 0 }
            try Self.setSyncStateValue(
                db, key: Self.clearGenerationKey(ownerScope), value: String(generation)
            )
            try Self.setSyncStateValue(db, key: Self.cursorKey(ownerScope), value: "0")
            try Self.setSyncStateValue(db, key: Self.bootstrappedKey(ownerScope), value: "1")
            try Self.bumpClearEpoch(db, ownerScope: ownerScope)
            return deleted
        }
        Self.postDidChange(ownerScope: ownerScope)
        Self.postDidClear(ownerScope: ownerScope)
        return deleted
    }

    @concurrent
    @discardableResult
    public func claimAnonymous(
        ownerScope uid: String,
        clearGeneration: Int,
        isValid: (@Sendable () -> Bool)? = nil
    ) async throws -> Int {
        try await claimAnonymousFinalized(
            ownerScope: uid, clearGeneration: clearGeneration, isValid: isValid
        )
    }

    /// Claims signed-out finalized rows into `uid` stamped with the
    /// bootstrapped `clearGeneration`, skipping any `(uid, id)` collision.
    @concurrent
    @discardableResult
    public func claimAnonymousFinalized(
        ownerScope uid: String,
        clearGeneration: Int,
        isValid: (@Sendable () -> Bool)? = nil
    ) async throws -> Int {
        guard !uid.isEmpty else { return 0 }
        let moved = try await database.queue.write { db -> Int in
            try Self.ensureWritable(db, ownerScope: uid)
            if let isValid, !isValid() {
                throw ListeningSessionRepositoryError.staleAuthGeneration
            }
            // An outstanding anonymous clear intent must never be bypassed by
            // a concurrent sign-in claim: cleared rows cannot be claimed or
            // uploaded before the intent is resolved.
            guard try Self.pendingClear(db, ownerScope: "") == nil else { return 0 }
            let anonymous = try ListeningSessionRow.fetchAll(
                db,
                sql: """
                SELECT * FROM listeningSession
                WHERE ownerScope = '' AND state = 'finalized'
                ORDER BY id
                """
            )
            var moved = 0
            for var row in anonymous {
                let exists = try Bool.fetchOne(
                    db,
                    sql: "SELECT EXISTS(SELECT 1 FROM listeningSession WHERE ownerScope = ? AND id = ?)",
                    arguments: [uid, row.id]
                ) ?? false
                if exists { continue }
                row.ownerScope = uid
                row.clearGeneration = max(0, clearGeneration)
                row.syncedAtMs = nil
                row.syncRejected = 0
                row.state = ListeningSessionState.finalized.rawValue
                try row.insert(db, onConflict: .replace)
                try db.execute(
                    sql: "DELETE FROM listeningSession WHERE ownerScope = '' AND id = ?",
                    arguments: [row.id]
                )
                moved += 1
            }
            return moved
        }
        if moved > 0 {
            Self.postDidChange(ownerScope: "")
            Self.postDidChange(ownerScope: uid)
        }
        return moved
    }

    @concurrent
    @discardableResult
    public func purgeForClear(
        ownerScope: String,
        newClearGeneration: Int,
        cursor: Int64 = 0
    ) async throws -> Int {
        let cleared = try await database.queue.write { db -> Int in
            let count = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM listeningSession WHERE ownerScope = ?",
                arguments: [ownerScope]
            ) ?? 0
            try db.execute(
                sql: "DELETE FROM listeningSession WHERE ownerScope = ?",
                arguments: [ownerScope]
            )
            try Self.setSyncStateValue(
                db, key: Self.clearGenerationKey(ownerScope),
                value: String(max(0, newClearGeneration))
            )
            try Self.setSyncStateValue(db, key: Self.cursorKey(ownerScope), value: String(max(0, cursor)))
            try Self.setSyncStateValue(db, key: Self.bootstrappedKey(ownerScope), value: "1")
            try Self.bumpClearEpoch(db, ownerScope: ownerScope)
            try Self.deletePendingClear(db, ownerScope: ownerScope)
            return count
        }
        Self.postDidChange(ownerScope: ownerScope)
        Self.postDidClear(ownerScope: ownerScope)
        return cleared
    }

    /// Full account-deletion purge: removes rows, cursor, clear generation,
    /// bootstrap marker, local epoch and any pending clear for `uid`.
    @concurrent
    @discardableResult
    public func purgeAllForAccount(_ uid: String) async throws -> Int {
        guard !uid.isEmpty else { return 0 }
        let cleared = try await database.queue.write { db -> Int in
            let count = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM listeningSession WHERE ownerScope = ?",
                arguments: [uid]
            ) ?? 0
            try db.execute(
                sql: "DELETE FROM listeningSession WHERE ownerScope = ?",
                arguments: [uid]
            )
            let keys = [
                Self.cursorKey(uid),
                Self.clearGenerationKey(uid),
                Self.bootstrappedKey(uid),
                Self.clearEpochKey(uid),
            ]
            for key in keys {
                try db.execute(sql: "DELETE FROM syncState WHERE key = ?", arguments: [key])
            }
            try Self.deletePendingClear(db, ownerScope: uid)
            return count
        }
        Self.postDidChange(ownerScope: uid)
        Self.postDidClear(ownerScope: uid)
        return cleared
    }

    /// Full owner-scoped purge convenience: signed-in scopes remove rows and
    /// all listening metadata; the anonymous scope clears rows and resets its
    /// cursor/generation.
    @concurrent
    @discardableResult
    public func purge(ownerScope: String) async throws -> Int {
        if ownerScope.isEmpty {
            return try await purgeForClear(ownerScope: "", newClearGeneration: 0, cursor: 0)
        }
        return try await purgeAllForAccount(ownerScope)
    }

    /// Deletes only local rows for `ownerScope` while preserving metadata
    /// needed for pending clear reconciliation.
    @concurrent
    @discardableResult
    public func deleteAllRows(ownerScope: String) async throws -> Int {
        let count = try await database.queue.write { db -> Int in
            let count = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM listeningSession WHERE ownerScope = ?",
                arguments: [ownerScope]
            ) ?? 0
            try db.execute(
                sql: "DELETE FROM listeningSession WHERE ownerScope = ?",
                arguments: [ownerScope]
            )
            try Self.bumpClearEpoch(db, ownerScope: ownerScope)
            return count
        }
        Self.postDidChange(ownerScope: ownerScope)
        Self.postDidClear(ownerScope: ownerScope)
        return count
    }

    // MARK: - Keys

    public static func clearGenerationKey(_ ownerScope: String) -> String {
        clearGenerationKeyPrefix + ownerScope
    }

    public static func cursorKey(_ ownerScope: String) -> String {
        cursorKeyPrefix + ownerScope
    }

    public static func bootstrappedKey(_ ownerScope: String) -> String {
        bootstrappedKeyPrefix + ownerScope
    }

    public static func clearEpochKey(_ ownerScope: String) -> String {
        clearEpochKeyPrefix + ownerScope
    }

    public static func pendingClearKey(ownerScope: String) -> String {
        pendingClearKeyPrefix + ownerScope
    }

    // MARK: - Helpers

    private static func postDidChange(ownerScope: String?) {
        var userInfo: [AnyHashable: Any] = [:]
        if let ownerScope { userInfo["ownerScope"] = ownerScope }
        NotificationCenter.default.post(
            name: Self.didChangeNotification, object: nil, userInfo: userInfo
        )
    }

    private static func postDidClear(ownerScope: String) {
        NotificationCenter.default.post(
            name: Self.didClearNotification,
            object: nil,
            userInfo: ["ownerScope": ownerScope]
        )
    }

    private static func ensureWritable(_ db: Database, ownerScope: String) throws {
        guard !ownerScope.isEmpty else { return }
        // Reuse the shared durable account-deletion phases: an unresolved
        // deletion blocks listening writes just like Moments writes.
        let key = MomentRepository.accountDeletionPhaseKeyPrefix + ownerScope
        if try syncStateValue(db, key: key) != nil {
            throw ListeningSessionRepositoryError.accountDeletionPending
        }
    }

    private static func syncStateValue(_ db: Database, key: String) throws -> String? {
        try String.fetchOne(db, sql: "SELECT value FROM syncState WHERE key = ?", arguments: [key])
    }

    private static func setSyncStateValue(_ db: Database, key: String, value: String) throws {
        try db.execute(
            sql: """
            INSERT INTO syncState (key, value) VALUES (?, ?)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value
            """,
            arguments: [key, value]
        )
    }

    private static func bumpClearEpoch(_ db: Database, ownerScope: String) throws {
        let current = Int64(try syncStateValue(db, key: clearEpochKey(ownerScope)) ?? "0") ?? 0
        try setSyncStateValue(db, key: clearEpochKey(ownerScope), value: String(current + 1))
    }

    private static func legacyPendingClear(_ db: Database) throws -> PendingListeningClear? {
        guard let raw = try syncStateValue(db, key: pendingClearKey),
              let data = raw.data(using: .utf8)
        else { return nil }
        return try? JSONDecoder().decode(PendingListeningClear.self, from: data)
    }

    private static func pendingClear(
        _ db: Database,
        ownerScope: String
    ) throws -> PendingListeningClear? {
        let storageKey = pendingClearKey(ownerScope: ownerScope)
        if let raw = try syncStateValue(db, key: storageKey),
           let data = raw.data(using: .utf8),
           let pending = try? JSONDecoder().decode(PendingListeningClear.self, from: data) {
            return pending.ownerScope == ownerScope ? pending : nil
        }
        if let legacy = try legacyPendingClear(db), legacy.ownerScope == ownerScope {
            return legacy
        }
        return nil
    }

    private static func deletePendingClear(_ db: Database, ownerScope: String) throws {
        try db.execute(
            sql: "DELETE FROM syncState WHERE key = ?",
            arguments: [pendingClearKey(ownerScope: ownerScope)]
        )
        if let legacy = try legacyPendingClear(db), legacy.ownerScope == ownerScope {
            try db.execute(
                sql: "DELETE FROM syncState WHERE key = ?",
                arguments: [pendingClearKey]
            )
        }
    }

    private static func row(
        from wire: ListeningSessionWireRow,
        ownerScope: String,
        clearGeneration: Int,
        serverTimeMs: Int64
    ) -> ListeningSessionRow {
        ListeningSessionRow(
            ownerScope: ownerScope,
            id: ListeningSessionRow.canonicalUUID(wire.id) ?? wire.id,
            state: .finalized,
            clearGeneration: clearGeneration,
            deviceId: wire.deviceId,
            enclosureUrl: wire.enclosureUrl,
            episodeKey: wire.episodeKey,
            rssFeedUrl: wire.rssFeedUrl,
            showTitle: wire.showTitle,
            episodeTitle: wire.episodeTitle,
            artworkUrl: wire.artworkUrl,
            startedAtMs: wire.startedAtMs,
            endedAtMs: wire.endedAtMs,
            timezoneOffsetMinutes: wire.timezoneOffsetMinutes,
            localDay: wire.localDay,
            localHour: wire.localHour,
            audibleSeconds: wire.audibleSeconds,
            playbackRate: wire.playbackRate,
            startPositionSeconds: wire.startPositionSeconds,
            endPositionSeconds: wire.endPositionSeconds,
            episodeDurationSeconds: wire.episodeDurationSeconds,
            completed: wire.completed,
            createdAtMs: wire.createdAtMs,
            syncRejected: 0,
            syncedAtMs: serverTimeMs
        )
    }
}
