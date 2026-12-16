import Foundation
import GRDB

public enum MomentAddResult: Equatable, Sendable {
    case added
    case duplicate
    case failed
}

public enum MomentRepositoryError: Error, Equatable, Sendable {
    case accountDeletionPending(String)
    case staleAuthGeneration
}

public enum AccountDeletionPhase: String, Codable, Equatable, Sendable {
    case pendingRequest = "pending_request"
    case confirmedPurging = "confirmed_purging"
    case confirmedCleanup = "confirmed_cleanup"
}

public struct MomentArchiveCleanupItem: Equatable, Sendable {
    public let digest: String
    public let filenames: [String]

    public init(digest: String, filenames: [String]) {
        self.digest = digest
        self.filenames = filenames
    }
}

/// One atomic read of upload-queue health for an owner scope, paired with the
/// scope's local-mutation sequence so a concurrent local edit invalidates a
/// stale "all clear" result.
public struct MomentSyncSnapshot: Equatable, Sendable {
    public let pendingCount: Int
    public let rejectedCount: Int
    public let localMutationSequence: Int64

    public init(pendingCount: Int, rejectedCount: Int, localMutationSequence: Int64) {
        self.pendingCount = pendingCount
        self.rejectedCount = rejectedCount
        self.localMutationSequence = localMutationSequence
    }
}

/// Owner-scoped persistence for kept moments. Every read and write is keyed
/// by `(ownerScope, id)`: the empty scope holds signed-out local rows and a
/// signed-in scope holds that account's rows without ever mixing them.
public struct MomentRepository: Sendable {
    public static let didChangeNotification = Notification.Name("MomentRepository.didChange")
    public static let didMutateLocallyNotification = Notification.Name("MomentRepository.didMutateLocally")
    public static let accountDeletionPhaseKeyPrefix = "account_deletion_phase:"
    /// Device-level legacy marker kept in sync with the per-UID phase keys.
    public static let syncStateKeyPendingAccountDeletion = "pending_account_deletion_uid"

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

    // MARK: - Reads

    @concurrent
    public func fetch(ownerScope: String, id: String) async throws -> MomentRow? {
        let canonical = Self.lookupID(id)
        return try await database.queue.read { db in
            try MomentRow.fetchOne(
                db,
                sql: "SELECT * FROM moment WHERE ownerScope = ? AND id = ?",
                arguments: [ownerScope, canonical]
            )
        }
    }

    @concurrent
    public func fetch(ownerScope: String, id: UUID) async throws -> MomentRow? {
        try await fetch(ownerScope: ownerScope, id: id.uuidString.lowercased())
    }

    @concurrent
    public func listActive(ownerScope: String) async throws -> [MomentRow] {
        try await database.queue.read { db in
            try MomentRow.fetchAll(
                db,
                sql: """
                SELECT * FROM moment
                WHERE ownerScope = ? AND deletedAt IS NULL
                ORDER BY createdAt DESC, id ASC
                """,
                arguments: [ownerScope]
            )
        }
    }

    @concurrent
    public func listActiveMoments(ownerScope: String) async throws -> [Moment] {
        try await listActive(ownerScope: ownerScope).map(\.moment)
    }

    /// Active moments of one episode, newest first.
    @concurrent
    public func listActiveForEpisode(ownerScope: String, enclosureURL: String) async throws -> [MomentRow] {
        try await database.queue.read { db in
            try MomentRow.fetchAll(
                db,
                sql: """
                SELECT * FROM moment
                WHERE ownerScope = ? AND enclosureUrl = ? AND deletedAt IS NULL
                ORDER BY createdAt DESC, id ASC
                """,
                arguments: [ownerScope, enclosureURL]
            )
        }
    }

    @concurrent
    public func contains(ownerScope: String, enclosureURL: String, startMilliseconds: Int) async throws -> Bool {
        try await database.queue.read { db in
            try Bool.fetchOne(
                db,
                sql: """
                SELECT EXISTS(
                  SELECT 1 FROM moment
                  WHERE ownerScope = ? AND enclosureUrl = ? AND startMilliseconds = ?
                    AND deletedAt IS NULL
                )
                """,
                arguments: [ownerScope, enclosureURL, Int64(startMilliseconds)]
            ) ?? false
        }
    }

    /// Counts every row in the scope, including tombstones.
    @concurrent
    public func countRows(ownerScope: String) async throws -> Int {
        try await database.queue.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM moment WHERE ownerScope = ?",
                arguments: [ownerScope]
            ) ?? 0
        }
    }

    /// Counts rows preserved locally because the server rejected them or they
    /// could not fit in a legal request.
    @concurrent
    public func rejectedCount(ownerScope: String) async throws -> Int {
        try await database.queue.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM moment WHERE ownerScope = ? AND syncRejected = 1",
                arguments: [ownerScope]
            ) ?? 0
        }
    }

    /// Reads pending and rejected counts plus the local mutation sequence in
    /// one database snapshot.
    @concurrent
    public func syncSnapshot(ownerScope: String) async throws -> MomentSyncSnapshot {
        try await database.queue.read { db in
            let counts = try Row.fetchOne(
                db,
                sql: """
                SELECT
                  COALESCE(SUM(CASE WHEN dirty = 1 AND syncRejected = 0 THEN 1 ELSE 0 END), 0) AS pending,
                  COALESCE(SUM(CASE WHEN syncRejected = 1 THEN 1 ELSE 0 END), 0) AS rejected
                FROM moment
                WHERE ownerScope = ?
                """,
                arguments: [ownerScope]
            )
            let pending = (counts?["pending"] as Int64?).map(Int.init) ?? 0
            let rejected = (counts?["rejected"] as Int64?).map(Int.init) ?? 0
            let sequence = try Self.localMutationSequence(db, ownerScope: ownerScope)
            return MomentSyncSnapshot(
                pendingCount: pending,
                rejectedCount: rejected,
                localMutationSequence: sequence
            )
        }
    }

    @concurrent
    public func localMutationSequence(ownerScope: String) async throws -> Int64 {
        try await database.queue.read { db in
            try Self.localMutationSequence(db, ownerScope: ownerScope)
        }
    }

    /// Rows preserved because the server rejected them, newest first.
    @concurrent
    public func listRejected(ownerScope: String) async throws -> [MomentRow] {
        try await database.queue.read { db in
            try MomentRow.fetchAll(
                db,
                sql: """
                SELECT * FROM moment
                WHERE ownerScope = ? AND syncRejected = 1
                ORDER BY updatedAt DESC, id ASC
                """,
                arguments: [ownerScope]
            )
        }
    }

    /// Normalized quote text used to identify duplicate summary quotes while
    /// keeping distinct quotes that share the same second separate.
    public static func normalizedQuoteText(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
    }

    // MARK: - Local mutations (bump revision + updatedAt, mark dirty)

    @concurrent
    public func add(_ moment: Moment, ownerScope: String) async throws -> MomentAddResult {
        let canonicalID = moment.canonicalID
        let now = nowMilliseconds()
        let result: (inserted: Bool, sequence: Int64?) = try await database.queue.write { db in
            try Self.ensureWritable(db, ownerScope: ownerScope)
            let candidates = try MomentRow.fetchAll(
                db,
                sql: """
                SELECT * FROM moment
                WHERE ownerScope = ? AND enclosureUrl = ?
                  AND startMilliseconds = ? AND endMilliseconds = ?
                  AND source = ?
                  AND deletedAt IS NULL
                """,
                arguments: [
                    ownerScope, moment.enclosureURL,
                    Int64(moment.startMilliseconds), Int64(max(moment.startMilliseconds, moment.endMilliseconds)),
                    moment.source.rawValue,
                ]
            )
            let duplicate: Bool
            if moment.source == .summaryQuote {
                let normalized = Self.normalizedQuoteText(moment.text)
                duplicate = candidates.contains {
                    Self.normalizedQuoteText($0.quoteText) == normalized
                }
            } else {
                duplicate = !candidates.isEmpty
            }
            if duplicate { return (false, nil) }

            let created = MomentRow.epochMilliseconds(moment.createdAt)
            let row = MomentRow(
                ownerScope: ownerScope,
                id: canonicalID,
                enclosureUrl: moment.enclosureURL,
                rssFeedUrl: moment.rssFeedURL,
                episodeTitle: moment.episodeTitle,
                showTitle: moment.showTitle,
                artworkUrl: moment.artworkURL,
                startMilliseconds: Int64(moment.startMilliseconds),
                endMilliseconds: Int64(max(moment.startMilliseconds, moment.endMilliseconds)),
                quoteText: moment.text,
                translationText: moment.translation,
                note: moment.note,
                source: moment.source.rawValue,
                createdAt: created,
                updatedAt: max(now, created),
                deletedAt: nil,
                localRevision: 1,
                dirty: 1,
                syncRejected: 0,
                syncedAt: nil
            )
            try row.insert(db)
            let sequence = try Self.bumpLocalMutationSequence(db, ownerScope: ownerScope)
            return (true, sequence)
        }
        if result.inserted {
            postDidChange(ownerScope: ownerScope, localMutation: true, mutationSequence: result.sequence)
            return .added
        }
        return .duplicate
    }

    /// Resolves the active row that would make `moment` a duplicate in
    /// `ownerScope`, if one exists.
    @concurrent
    public func findDuplicate(of moment: Moment, ownerScope: String) async throws -> MomentRow? {
        try await database.queue.read { db in
            let candidates = try MomentRow.fetchAll(
                db,
                sql: """
                SELECT * FROM moment
                WHERE ownerScope = ? AND enclosureUrl = ?
                  AND startMilliseconds = ? AND endMilliseconds = ?
                  AND source = ?
                  AND deletedAt IS NULL
                ORDER BY createdAt DESC, id ASC
                """,
                arguments: [
                    ownerScope, moment.enclosureURL,
                    Int64(moment.startMilliseconds), Int64(max(moment.startMilliseconds, moment.endMilliseconds)),
                    moment.source.rawValue,
                ]
            )
            if moment.source == .summaryQuote {
                let normalized = Self.normalizedQuoteText(moment.text)
                return candidates.first {
                    Self.normalizedQuoteText($0.quoteText) == normalized
                }
            }
            return candidates.first
        }
    }

    /// Replaces a row's editable content from `row`, bumping `localRevision`
    /// and strictly advancing `updatedAt`. Missing rows return nil.
    @concurrent
    @discardableResult
    public func update(_ row: MomentRow) async throws -> MomentRow? {
        let canonical = Self.lookupID(row.id)
        let now = nowMilliseconds()
        let result: (MomentRow, String, Int64)? = try await database.queue.write { db in
            try Self.ensureWritable(db, ownerScope: row.ownerScope)
            guard let existing = try MomentRow.fetchOne(
                db, sql: "SELECT * FROM moment WHERE ownerScope = ? AND id = ?",
                arguments: [row.ownerScope, canonical]
            ) else { return nil }

            var updated = existing
            updated.enclosureUrl = row.enclosureUrl
            updated.rssFeedUrl = row.rssFeedUrl
            updated.episodeTitle = row.episodeTitle
            updated.showTitle = row.showTitle
            updated.artworkUrl = row.artworkUrl
            updated.startMilliseconds = row.startMilliseconds
            updated.endMilliseconds = row.endMilliseconds
            updated.quoteText = row.quoteText
            updated.translationText = row.translationText
            updated.note = row.note
            updated.source = row.source
            if let deletedAt = row.deletedAt {
                updated.deletedAt = deletedAt
            }
            updated.localRevision = existing.localRevision + 1
            updated.updatedAt = max(now, existing.updatedAt + 1)
            updated.dirty = 1
            updated.syncRejected = 0
            try updated.update(db)
            let sequence = try Self.bumpLocalMutationSequence(db, ownerScope: updated.ownerScope)
            return (updated, updated.ownerScope, sequence)
        }
        if let result {
            postDidChange(ownerScope: result.1, localMutation: true, mutationSequence: result.2)
        }
        return result?.0
    }

    /// Updates only the personal note of one row, keyed by `(ownerScope, id)`.
    /// Bumps the revision and marks the row dirty without touching its quote.
    @concurrent
    @discardableResult
    public func updateNote(
        ownerScope: String,
        id: String,
        note: String?
    ) async throws -> MomentRow? {
        let canonical = Self.lookupID(id)
        let now = nowMilliseconds()
        let result: (MomentRow, Int64)? = try await database.queue.write { db in
            try Self.ensureWritable(db, ownerScope: ownerScope)
            guard let existing = try MomentRow.fetchOne(
                db,
                sql: "SELECT * FROM moment WHERE ownerScope = ? AND id = ? AND deletedAt IS NULL",
                arguments: [ownerScope, canonical]
            ) else { return nil }
            var row = existing
            row.note = note
            row.localRevision = existing.localRevision + 1
            row.updatedAt = max(now, existing.updatedAt + 1)
            row.dirty = 1
            row.syncRejected = 0
            try row.update(db)
            let sequence = try Self.bumpLocalMutationSequence(db, ownerScope: ownerScope)
            return (row, sequence)
        }
        if let result {
            postDidChange(ownerScope: ownerScope, localMutation: true, mutationSequence: result.1)
        }
        return result?.0
    }

    @concurrent
    @discardableResult
    public func updateNote(
        ownerScope: String,
        id: UUID,
        note: String?
    ) async throws -> MomentRow? {
        try await updateNote(ownerScope: ownerScope, id: id.uuidString.lowercased(), note: note)
    }

    /// Updates the user-editable text fields and bumps the revision.
    @concurrent
    @discardableResult
    public func update(
        ownerScope: String,
        id: String,
        quoteText: String,
        translationText: String?,
        note: String?
    ) async throws -> MomentRow? {
        let canonical = Self.lookupID(id)
        let now = nowMilliseconds()
        let result: (MomentRow, Int64)? = try await database.queue.write { db in
            try Self.ensureWritable(db, ownerScope: ownerScope)
            guard let existing = try MomentRow.fetchOne(
                db, sql: "SELECT * FROM moment WHERE ownerScope = ? AND id = ?",
                arguments: [ownerScope, canonical]
            ) else { return nil }
            var row = existing
            row.quoteText = quoteText
            row.translationText = translationText
            row.note = note
            row.localRevision = existing.localRevision + 1
            row.updatedAt = max(now, existing.updatedAt + 1)
            row.dirty = 1
            row.syncRejected = 0
            try row.update(db)
            let sequence = try Self.bumpLocalMutationSequence(db, ownerScope: ownerScope)
            return (row, sequence)
        }
        if let result {
            postDidChange(ownerScope: ownerScope, localMutation: true, mutationSequence: result.1)
        }
        return result?.0
    }

    /// Soft-deletes one row (tombstone), preserving it for sync.
    @concurrent
    @discardableResult
    public func softDelete(ownerScope: String, id: String) async throws -> Bool {
        let canonical = Self.lookupID(id)
        let now = nowMilliseconds()
        let result: (changed: Bool, sequence: Int64?) = try await database.queue.write { db in
            try Self.ensureWritable(db, ownerScope: ownerScope)
            guard let existing = try MomentRow.fetchOne(
                db, sql: "SELECT * FROM moment WHERE ownerScope = ? AND id = ?",
                arguments: [ownerScope, canonical]
            ), existing.deletedAt == nil else { return (false, nil) }
            var row = existing
            row.deletedAt = now
            row.localRevision = existing.localRevision + 1
            row.updatedAt = max(now, existing.updatedAt + 1)
            row.dirty = 1
            row.syncRejected = 0
            try row.update(db)
            let sequence = try Self.bumpLocalMutationSequence(db, ownerScope: ownerScope)
            return (true, sequence)
        }
        if result.changed {
            postDidChange(ownerScope: ownerScope, localMutation: true, mutationSequence: result.sequence)
        }
        return result.changed
    }

    @concurrent
    @discardableResult
    public func softDelete(ownerScope: String, id: UUID) async throws -> Bool {
        try await softDelete(ownerScope: ownerScope, id: id.uuidString.lowercased())
    }

    @concurrent
    @discardableResult
    public func remove(ownerScope: String, id: String) async throws -> Bool {
        try await softDelete(ownerScope: ownerScope, id: id)
    }

    @concurrent
    @discardableResult
    public func remove(id: UUID, ownerScope: String) async throws -> Bool {
        try await softDelete(ownerScope: ownerScope, id: id.uuidString.lowercased())
    }

    /// Re-queues locally rejected rows at the user's explicit request,
    /// bumping their revision so the next sync attempt uploads them again.
    @concurrent
    @discardableResult
    public func requeueRejected(ownerScope: String) async throws -> Int {
        let now = nowMilliseconds()
        let result: (count: Int, sequence: Int64?) = try await database.queue.write { db in
            try Self.ensureWritable(db, ownerScope: ownerScope)
            let count = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM moment WHERE ownerScope = ? AND syncRejected = 1",
                arguments: [ownerScope]
            ) ?? 0
            guard count > 0 else { return (0, nil) }
            try db.execute(
                sql: """
                UPDATE moment
                SET dirty = 1, syncRejected = 0,
                    localRevision = localRevision + 1,
                    updatedAt = MAX(?, updatedAt + 1)
                WHERE ownerScope = ? AND syncRejected = 1
                """,
                arguments: [now, ownerScope]
            )
            let sequence = try Self.bumpLocalMutationSequence(db, ownerScope: ownerScope)
            return (count, sequence)
        }
        if result.count > 0 {
            postDidChange(ownerScope: ownerScope, localMutation: true, mutationSequence: result.sequence)
        }
        return result.count
    }

    // MARK: - Ownership transitions

    /// Re-keys signed-out rows (`ownerScope == ""`) to `uid`, skipping any
    /// `(uid, id)` row that already exists so an account row is never
    /// clobbered. Claimed rows are marked dirty for upload.
    @concurrent
    @discardableResult
    public func claimAnonymous(
        ownerScope uid: String,
        isValid: (@Sendable () -> Bool)? = nil
    ) async throws -> Int {
        guard !uid.isEmpty else { return 0 }
        let claimed: Int = try await database.queue.write { db in
            try Self.ensureWritable(db, ownerScope: uid)
            if let isValid, !isValid() {
                throw MomentRepositoryError.staleAuthGeneration
            }
            let anonymous = try MomentRow.fetchAll(
                db,
                sql: "SELECT * FROM moment WHERE ownerScope = '' ORDER BY id"
            )
            var moved = 0
            for row in anonymous {
                let exists = try Bool.fetchOne(
                    db,
                    sql: "SELECT EXISTS(SELECT 1 FROM moment WHERE ownerScope = ? AND id = ?)",
                    arguments: [uid, row.id]
                ) ?? false
                if exists { continue }
                var newRow = row
                newRow.ownerScope = uid
                newRow.dirty = 1
                try newRow.insert(db, onConflict: .replace)
                try db.execute(
                    sql: "DELETE FROM moment WHERE ownerScope = '' AND id = ?",
                    arguments: [row.id]
                )
                moved += 1
            }
            try Self.updateImportOwnership(db, ownerScope: uid)
            return moved
        }
        if claimed > 0 {
            postDidChange(ownerScope: uid, localMutation: false)
        }
        return claimed
    }

    /// Physically removes an account's rows and cursor. Device-level state
    /// such as the legacy import receipt is intentionally left untouched.
    @concurrent
    @discardableResult
    public func purge(ownerScope uid: String) async throws -> Int {
        guard !uid.isEmpty else { return 0 }
        let deleted: Int = try await database.queue.write { db in
            try Self.deleteMomentsAndCursor(db, ownerScope: uid)
        }
        postDidChange(ownerScope: uid, localMutation: false)
        return deleted
    }

    /// Atomically removes confirmed-deleted rows and cursor and transitions
    /// the durable deletion phase (or clears it when `nextPhase` is nil).
    @concurrent
    public func purgeConfirmedDeletion(
        ownerScope uid: String,
        nextPhase: AccountDeletionPhase?,
        clearingImportDigests: [String] = []
    ) async throws -> Int {
        guard !uid.isEmpty else { return 0 }
        let deleted: Int = try await database.queue.write { db in
            let count = try Self.deleteMomentsAndCursor(db, ownerScope: uid)
            if let nextPhase {
                try Self.setDeletionPhase(db, phase: nextPhase, uid: uid)
            } else {
                try Self.deleteDeletionPhase(db, uid: uid)
            }
            for digest in clearingImportDigests {
                try Self.deleteImportMetadata(db, digest: digest)
            }
            return count
        }
        postDidChange(ownerScope: uid, localMutation: false)
        return deleted
    }

    /// Clears the deletion phase after archive cleanup and removes the
    /// per-digest import metadata for the cleaned archives in one write.
    @concurrent
    public func finishDeletionCleanup(ownerScope uid: String, clearedDigests: [String]) async throws {
        try await database.queue.write { db in
            try Self.deleteDeletionPhase(db, uid: uid)
            for digest in clearedDigests {
                try Self.deleteImportMetadata(db, digest: digest)
            }
        }
        postDidChange(ownerScope: uid, localMutation: false)
    }

    // MARK: - Account deletion state

    @concurrent
    public func accountDeletionPhase(for uid: String) async throws -> AccountDeletionPhase? {
        guard !uid.isEmpty else { return nil }
        if let raw = try await syncStateValue(forKey: Self.deletionPhaseKey(uid)) {
            return AccountDeletionPhase(rawValue: raw) ?? .pendingRequest
        }
        if try await syncStateValue(forKey: Self.syncStateKeyPendingAccountDeletion) == uid {
            return .pendingRequest
        }
        return nil
    }

    @concurrent
    public func setAccountDeletionPhase(_ phase: AccountDeletionPhase, for uid: String) async throws {
        guard !uid.isEmpty else { return }
        try await database.queue.write { db in
            try Self.setDeletionPhase(db, phase: phase, uid: uid)
        }
        postDidChange(ownerScope: uid, localMutation: false)
    }

    @concurrent
    public func clearAccountDeletionPhase(for uid: String) async throws {
        guard !uid.isEmpty else { return }
        try await database.queue.write { db in
            try Self.deleteDeletionPhase(db, uid: uid)
        }
        postDidChange(ownerScope: uid, localMutation: false)
    }

    @concurrent
    public func allAccountDeletionPhases() async throws -> [String: AccountDeletionPhase] {
        let entries = try await syncStateEntries(withPrefix: Self.accountDeletionPhaseKeyPrefix)
        var phases: [String: AccountDeletionPhase] = [:]
        for (key, value) in entries {
            let uid = String(key.dropFirst(Self.accountDeletionPhaseKeyPrefix.count))
            guard !uid.isEmpty else { continue }
            phases[uid] = AccountDeletionPhase(rawValue: value) ?? .pendingRequest
        }
        if let legacyUID = try await syncStateValue(forKey: Self.syncStateKeyPendingAccountDeletion),
           !legacyUID.isEmpty,
           AccountDeletionPhase(rawValue: legacyUID) == nil,
           phases[legacyUID] == nil {
            phases[legacyUID] = .pendingRequest
        }
        return phases
    }

    /// Fully imported archives explicitly owned by `uid` whose files can be
    /// deleted safely. Metadata corruption or unknown ownership skips the
    /// archive rather than guessing; database read failures propagate.
    @concurrent
    public func deletionArchiveCleanupItems(ownerScope uid: String) async throws -> [MomentArchiveCleanupItem] {
        guard !uid.isEmpty else { return [] }
        return try await database.queue.read { db in
            let entries = try Self.fetchSyncStateEntries(db, prefix: "legacy_moments_import_")
            var digests = Set<String>()
            for key in entries.keys {
                for prefix in [
                    LegacyMomentsMigrator.dispositionKeyPrefix,
                    LegacyMomentsMigrator.idsKeyPrefix,
                    LegacyMomentsMigrator.ownerKeyPrefix,
                    LegacyMomentsMigrator.archiveKeyPrefix,
                    LegacyMomentsMigrator.archivePendingKeyPrefix,
                ] where key.hasPrefix(prefix) {
                    digests.insert(String(key.dropFirst(prefix.count)))
                }
            }
            var items: [MomentArchiveCleanupItem] = []
            for digest in digests.sorted() {
                guard entries[LegacyMomentsMigrator.dispositionKeyPrefix + digest] == "complete",
                      entries[LegacyMomentsMigrator.ownerKeyPrefix + digest] == uid,
                      let idsJSON = entries[LegacyMomentsMigrator.idsKeyPrefix + digest],
                      let idsData = idsJSON.data(using: .utf8),
                      let ids = try? JSONDecoder().decode([String].self, from: idsData),
                      !ids.isEmpty,
                      let archiveName = entries[LegacyMomentsMigrator.archiveKeyPrefix + digest],
                      Self.isSafeArchiveFilename(archiveName)
                else { continue }

                var reliesOnAnonymous = false
                for id in ids {
                    let exists = try Bool.fetchOne(
                        db,
                        sql: "SELECT EXISTS(SELECT 1 FROM moment WHERE ownerScope = '' AND id = ?)",
                        arguments: [id]
                    ) ?? false
                    if exists {
                        reliesOnAnonymous = true
                        break
                    }
                }
                if reliesOnAnonymous { continue }

                var filenames = [archiveName]
                if entries[LegacyMomentsMigrator.archivePendingKeyPrefix + digest] != nil {
                    let sourceName = "moments.json"
                    if !filenames.contains(sourceName) {
                        filenames.append(sourceName)
                    }
                }
                items.append(MomentArchiveCleanupItem(digest: digest, filenames: filenames))
            }
            return items
        }
    }

    // MARK: - Sync state / cursor

    @concurrent
    public func syncStateValue(forKey key: String) async throws -> String? {
        try await database.queue.read { db in
            try String.fetchOne(
                db, sql: "SELECT value FROM syncState WHERE key = ?", arguments: [key]
            )
        }
    }

    @concurrent
    public func setSyncStateValue(_ value: String, forKey key: String) async throws {
        try await database.queue.write { db in
            try Self.upsertSyncState(db, key: key, value: value)
        }
    }

    @concurrent
    public func removeSyncStateValue(forKey key: String) async throws {
        try await database.queue.write { db in
            try db.execute(sql: "DELETE FROM syncState WHERE key = ?", arguments: [key])
        }
    }

    @concurrent
    public func syncStateEntries(withPrefix prefix: String) async throws -> [String: String] {
        try await database.queue.read { db in
            try Self.fetchSyncStateEntries(db, prefix: prefix)
        }
    }

    @concurrent
    public func momentsCursor(ownerScope: String) async throws -> Int {
        let raw = try await syncStateValue(forKey: "moments_cursor:\(ownerScope)")
        return max(0, raw.flatMap(Int.init) ?? 0)
    }

    @concurrent
    public func setMomentsCursor(_ cursor: Int, ownerScope: String) async throws {
        try await setSyncStateValue(String(max(0, cursor)), forKey: "moments_cursor:\(ownerScope)")
    }

    @concurrent
    public func pendingUploadRows(ownerScope: String, limit: Int = 40) async throws -> [MomentRow] {
        let capped = max(1, min(limit, 40))
        return try await database.queue.read { db in
            try MomentRow.fetchAll(
                db,
                sql: """
                SELECT * FROM moment
                WHERE ownerScope = ? AND dirty = 1 AND syncRejected = 0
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
                SELECT COUNT(*) FROM moment
                WHERE ownerScope = ? AND dirty = 1 AND syncRejected = 0
                """,
                arguments: [ownerScope]
            ) ?? 0
        }
    }

    /// Locally rejects one row that cannot fit in any request so it remains
    /// preserved without blocking the rest of the queue. A newer local edit
    /// (different localRevision) is never cleared or marked rejected.
    @concurrent
    @discardableResult
    public func markSyncRejected(
        ownerScope: String,
        id: String,
        expectedRevision: Int64
    ) async throws -> Bool {
        let canonical = Self.lookupID(id)
        return try await database.queue.write { db in
            try Self.ensureWritable(db, ownerScope: ownerScope)
            guard let stored = try MomentRow.fetchOne(
                db,
                sql: "SELECT * FROM moment WHERE ownerScope = ? AND id = ?",
                arguments: [ownerScope, canonical]
            ), stored.localRevision == expectedRevision,
                  stored.dirty == 1, stored.syncRejected == 0
            else { return false }
            try db.execute(
                sql: """
                UPDATE moment SET dirty = 0, syncRejected = 1
                WHERE ownerScope = ? AND id = ? AND localRevision = ?
                """,
                arguments: [ownerScope, canonical, expectedRevision]
            )
            return true
        }
    }

    // MARK: - Transactional sync apply

    /// Applies acknowledgements, remote changes, and the next cursor in one
    /// database write transaction.
    @concurrent
    public func applySyncResponse(
        ownerScope: String,
        submittedRevisions: [String: Int64],
        response: V2MomentSyncResponse
    ) async throws {
        try await applySync(
            ownerScope: ownerScope,
            submittedRevisions: submittedRevisions,
            acks: response.acks,
            changes: response.changes,
            nextCursor: response.nextCursor,
            serverTimeMs: response.serverTimeMs
        )
    }

    @concurrent
    public func applySync(
        ownerScope: String,
        submittedRevisions: [String: Int64],
        acks: [V2MomentAck],
        changes: [V2MomentDTO],
        nextCursor: Int,
        serverTimeMs: Int64
    ) async throws {
        var normalized: [String: Int64] = [:]
        for (key, value) in submittedRevisions {
            normalized[Self.lookupID(key)] = value
        }
        let normalizedRevisions = normalized
        try await database.queue.write { db in
            try Self.ensureWritable(db, ownerScope: ownerScope)

            // Acks first: they resolve the rows this client submitted. Every
            // ack is revision-guarded so a newer in-flight local edit or
            // delete is never overwritten or marked clean/rejected.
            for ack in acks {
                let id = Self.lookupID(ack.id)
                guard let stored = try MomentRow.fetchOne(
                    db,
                    sql: "SELECT * FROM moment WHERE ownerScope = ? AND id = ?",
                    arguments: [ownerScope, id]
                ) else { continue }
                guard let submitted = normalizedRevisions[id],
                      stored.localRevision == submitted
                else { continue }

                switch ack.status {
                case .applied:
                    try db.execute(
                        sql: """
                        UPDATE moment SET dirty = 0, syncRejected = 0, syncedAt = ?
                        WHERE ownerScope = ? AND id = ? AND localRevision = ?
                        """,
                        arguments: [serverTimeMs, ownerScope, id, submitted]
                    )
                case .conflictServerWon:
                    guard let authoritative = ack.authoritative else { continue }
                    let remote = Self.remoteRow(
                        authoritative,
                        ownerScope: ownerScope,
                        localRevision: stored.localRevision,
                        syncedAt: serverTimeMs
                    )
                    try remote.insert(db, onConflict: .replace)
                case .rejected:
                    try db.execute(
                        sql: """
                        UPDATE moment SET dirty = 0, syncRejected = 1
                        WHERE ownerScope = ? AND id = ? AND localRevision = ?
                        """,
                        arguments: [ownerScope, id, submitted]
                    )
                }
            }

            // Remote changes: never clobber an unacknowledged local edit or a
            // locally rejected row.
            for change in changes {
                let id = Self.lookupID(change.id)
                let stored = try MomentRow.fetchOne(
                    db,
                    sql: "SELECT * FROM moment WHERE ownerScope = ? AND id = ?",
                    arguments: [ownerScope, id]
                )
                if stored?.dirty == 1 { continue }
                if stored?.syncRejected == 1 { continue }
                let remote = Self.remoteRow(
                    change,
                    ownerScope: ownerScope,
                    localRevision: stored?.localRevision ?? 1,
                    syncedAt: serverTimeMs
                )
                try remote.insert(db, onConflict: .replace)
            }

            try Self.upsertSyncState(
                db,
                key: "moments_cursor:\(ownerScope)",
                value: String(max(0, nextCursor))
            )
        }
        postDidChange(ownerScope: ownerScope, localMutation: false)
    }

    // MARK: - Helpers

    private static func lookupID(_ raw: String) -> String {
        MomentRow.canonicalID(raw) ?? raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private static func deletionPhaseKey(_ uid: String) -> String {
        accountDeletionPhaseKeyPrefix + uid
    }

    private static let localMutationSequenceKeyPrefix = "moment_local_mutation_seq:"

    private static func localMutationSequenceKey(_ ownerScope: String) -> String {
        localMutationSequenceKeyPrefix + ownerScope
    }

    private static func localMutationSequence(_ db: Database, ownerScope: String) throws -> Int64 {
        let raw = try String.fetchOne(
            db,
            sql: "SELECT value FROM syncState WHERE key = ?",
            arguments: [localMutationSequenceKey(ownerScope)]
        )
        return max(0, raw.flatMap(Int64.init) ?? 0)
    }

    private static func bumpLocalMutationSequence(_ db: Database, ownerScope: String) throws -> Int64 {
        let next = try localMutationSequence(db, ownerScope: ownerScope) + 1
        try upsertSyncState(
            db,
            key: localMutationSequenceKey(ownerScope),
            value: String(next)
        )
        return next
    }

    private static func ensureWritable(_ db: Database, ownerScope: String) throws {
        guard !ownerScope.isEmpty else { return }
        let raw = try String.fetchOne(
            db,
            sql: "SELECT value FROM syncState WHERE key = ?",
            arguments: [deletionPhaseKey(ownerScope)]
        )
        if raw != nil {
            throw MomentRepositoryError.accountDeletionPending(ownerScope)
        }
    }

    private static func setDeletionPhase(_ db: Database, phase: AccountDeletionPhase, uid: String) throws {
        try upsertSyncState(db, key: deletionPhaseKey(uid), value: phase.rawValue)
        try upsertSyncState(db, key: syncStateKeyPendingAccountDeletion, value: uid)
    }

    private static func deleteDeletionPhase(_ db: Database, uid: String) throws {
        try db.execute(
            sql: "DELETE FROM syncState WHERE key = ?",
            arguments: [deletionPhaseKey(uid)]
        )
        let legacy = try String.fetchOne(
            db,
            sql: "SELECT value FROM syncState WHERE key = ?",
            arguments: [syncStateKeyPendingAccountDeletion]
        )
        guard legacy == uid else { return }
        if let nextKey = try String.fetchOne(
            db,
            sql: """
            SELECT key FROM syncState
            WHERE substr(key, 1, length(?)) = ?
            ORDER BY key LIMIT 1
            """,
            arguments: [accountDeletionPhaseKeyPrefix, accountDeletionPhaseKeyPrefix]
        ) {
            let nextUID = String(nextKey.dropFirst(accountDeletionPhaseKeyPrefix.count))
            try upsertSyncState(db, key: syncStateKeyPendingAccountDeletion, value: nextUID)
        } else {
            try db.execute(
                sql: "DELETE FROM syncState WHERE key = ?",
                arguments: [syncStateKeyPendingAccountDeletion]
            )
        }
    }

    private static func deleteImportMetadata(_ db: Database, digest: String) throws {
        let keys = [
            LegacyMomentsMigrator.dispositionKeyPrefix + digest,
            LegacyMomentsMigrator.idsKeyPrefix + digest,
            LegacyMomentsMigrator.ownerKeyPrefix + digest,
            LegacyMomentsMigrator.archiveKeyPrefix + digest,
            LegacyMomentsMigrator.archivePendingKeyPrefix + digest,
        ]
        for key in keys {
            try db.execute(sql: "DELETE FROM syncState WHERE key = ?", arguments: [key])
        }
    }

    private static func upsertSyncState(_ db: Database, key: String, value: String) throws {
        try db.execute(
            sql: """
            INSERT INTO syncState (key, value) VALUES (?, ?)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value
            """,
            arguments: [key, value]
        )
    }

    private static func fetchSyncStateEntries(_ db: Database, prefix: String) throws -> [String: String] {
        let rows = try Row.fetchAll(
            db,
            sql: """
            SELECT key, value FROM syncState
            WHERE substr(key, 1, length(?)) = ?
            ORDER BY key
            """,
            arguments: [prefix, prefix]
        )
        var entries: [String: String] = [:]
        for row in rows {
            if let key = row["key"] as String?, let value = row["value"] as String? {
                entries[key] = value
            }
        }
        return entries
    }

    private static func deleteMomentsAndCursor(_ db: Database, ownerScope uid: String) throws -> Int {
        let count = try Int.fetchOne(
            db, sql: "SELECT COUNT(*) FROM moment WHERE ownerScope = ?", arguments: [uid]
        ) ?? 0
        try db.execute(sql: "DELETE FROM moment WHERE ownerScope = ?", arguments: [uid])
        try db.execute(
            sql: "DELETE FROM syncState WHERE key = ?",
            arguments: ["moments_cursor:\(uid)"]
        )
        return count
    }

    private static func updateImportOwnership(_ db: Database, ownerScope uid: String) throws {
        let entries = try fetchSyncStateEntries(db, prefix: "legacy_moments_import_")
        var digests = Set<String>()
        for key in entries.keys where key.hasPrefix(LegacyMomentsMigrator.dispositionKeyPrefix) {
            digests.insert(String(key.dropFirst(LegacyMomentsMigrator.dispositionKeyPrefix.count)))
        }
        for digest in digests {
            guard entries[LegacyMomentsMigrator.dispositionKeyPrefix + digest] == "complete",
                  let idsJSON = entries[LegacyMomentsMigrator.idsKeyPrefix + digest],
                  let idsData = idsJSON.data(using: .utf8),
                  let ids = try? JSONDecoder().decode([String].self, from: idsData),
                  !ids.isEmpty
            else { continue }
            if let currentOwner = entries[LegacyMomentsMigrator.ownerKeyPrefix + digest],
               !currentOwner.isEmpty, currentOwner != uid {
                continue
            }
            var allOwned = true
            for id in ids {
                let owned = try Bool.fetchOne(
                    db,
                    sql: "SELECT EXISTS(SELECT 1 FROM moment WHERE ownerScope = ? AND id = ?)",
                    arguments: [uid, id]
                ) ?? false
                if !owned {
                    allOwned = false
                    break
                }
                let stillAnonymous = try Bool.fetchOne(
                    db,
                    sql: "SELECT EXISTS(SELECT 1 FROM moment WHERE ownerScope = '' AND id = ?)",
                    arguments: [id]
                ) ?? false
                if stillAnonymous {
                    allOwned = false
                    break
                }
            }
            if allOwned {
                try upsertSyncState(
                    db,
                    key: LegacyMomentsMigrator.ownerKeyPrefix + digest,
                    value: uid
                )
            }
        }
    }

    private static func isSafeArchiveFilename(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != "..",
              !name.contains("/"), !name.contains("\\"),
              URL(fileURLWithPath: name).lastPathComponent == name
        else { return false }
        return name == "moments.json"
            || (name.hasPrefix("moments.migrated-") && name.hasSuffix(".json"))
    }

    private static func remoteRow(
        _ dto: V2MomentDTO,
        ownerScope: String,
        localRevision: Int64,
        syncedAt: Int64
    ) -> MomentRow {
        let id = lookupID(dto.id)
        let start = dto.startMs
        return MomentRow(
            ownerScope: ownerScope,
            id: id,
            enclosureUrl: dto.enclosureURL,
            rssFeedUrl: dto.rssFeedURL,
            episodeTitle: dto.episodeTitle,
            showTitle: dto.showTitle,
            artworkUrl: dto.artworkURL,
            startMilliseconds: start,
            endMilliseconds: max(start, dto.endMs),
            quoteText: dto.quoteText,
            translationText: dto.translationText,
            note: dto.note,
            source: dto.source,
            createdAt: dto.createdAtMs,
            updatedAt: dto.updatedAtMs,
            deletedAt: dto.deletedAtMs,
            localRevision: localRevision,
            dirty: 0,
            syncRejected: 0,
            syncedAt: syncedAt
        )
    }

    private func postDidChange(
        ownerScope: String,
        localMutation: Bool,
        mutationSequence: Int64? = nil
    ) {
        var userInfo: [AnyHashable: Any] = ["ownerScope": ownerScope]
        if let mutationSequence {
            userInfo["mutationSequence"] = mutationSequence
        }
        NotificationCenter.default.post(
            name: Self.didChangeNotification,
            object: nil,
            userInfo: userInfo
        )
        if localMutation {
            NotificationCenter.default.post(
                name: Self.didMutateLocallyNotification,
                object: nil,
                userInfo: userInfo
            )
        }
    }
}
