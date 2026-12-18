import Foundation
import Testing
import AnycastKit

/// Owner-scoped kept moments in SQLite: round-trips, dedupe, soft delete,
/// revision/updatedAt bumps, notifications, claim, and purge.
@MainActor
struct MomentRepositoryTests {

    private func cleanup(_ database: AppDatabase, _ directory: URL) {
        try? database.queue.close()
        try? FileManager.default.removeItem(at: directory)
    }

    private func openDatabase() async throws -> (AppDatabase, MomentRepository, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("moment-repo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try await AppDatabase.openAt(
            directory.appendingPathComponent("anycast.db"), localeIdentifier: "en_US"
        )
        return (database, database.momentRepository(), directory)
    }

    private func moment(
        _ text: String = "A sentence worth keeping.",
        id: UUID = UUID(),
        episode: String = "https://example.test/one.mp3",
        start: Int = 12_000,
        end: Int? = nil,
        at created: TimeInterval = 1_000,
        source: MomentSource = .transcript
    ) -> Moment {
        Moment(
            id: id,
            enclosureURL: episode,
            rssFeedURL: "https://example.test/feed.xml",
            episodeTitle: "Episode One",
            showTitle: "Night Kitchen",
            artworkURL: "https://example.test/cover.jpg",
            startMilliseconds: start,
            endMilliseconds: end,
            text: text,
            translation: "A translated sentence.",
            source: source,
            createdAt: Date(timeIntervalSince1970: created)
        )
    }

    @Test("A moment round-trips through SQLite with all fields and newest-first ordering")
    func roundTripAndOrdering() async throws {
        let (database, repository, directory) = try await openDatabase()
        defer { cleanup(database, directory) }

        let first = moment("first", start: 1_000, at: 100)
        let second = moment("second", start: 2_000, at: 200)
        let third = moment("third", start: 3_000, end: 4_500, at: 300)
        #expect(try await repository.add(first, ownerScope: "") == .added)
        #expect(try await repository.add(second, ownerScope: "") == .added)
        #expect(try await repository.add(third, ownerScope: "") == .added)

        let rows = try await repository.listActive(ownerScope: "")
        #expect(rows.map(\.quoteText) == ["third", "second", "first"])
        let stored = rows[0]
        #expect(stored.id == third.canonicalID)
        #expect(stored.enclosureUrl == third.enclosureURL)
        #expect(stored.rssFeedUrl == third.rssFeedURL)
        #expect(stored.episodeTitle == third.episodeTitle)
        #expect(stored.showTitle == third.showTitle)
        #expect(stored.artworkUrl == third.artworkURL)
        #expect(stored.startMilliseconds == 3_000)
        #expect(stored.endMilliseconds == 4_500)
        #expect(stored.quoteText == "third")
        #expect(stored.translationText == "A translated sentence.")
        #expect(stored.note == nil)
        #expect(stored.source == "transcript")
        #expect(stored.createdAt == 300_000)
        #expect(stored.localRevision == 1)
        #expect(stored.dirty == 1)
        #expect(stored.syncRejected == 0)
        #expect(stored.deletedAt == nil)

        #expect(try await repository.contains(ownerScope: "", enclosureURL: third.enclosureURL, startMilliseconds: 3_000))
        #expect(!(try await repository.contains(ownerScope: "", enclosureURL: third.enclosureURL, startMilliseconds: 1)))
        #expect(try await repository.listActiveForEpisode(ownerScope: "", enclosureURL: third.enclosureURL).count == 3)
    }

    @Test("The same episode and start are kept once; other episodes and starts are separate")
    func dedupe() async throws {
        let (database, repository, directory) = try await openDatabase()
        defer { cleanup(database, directory) }

        #expect(try await repository.add(moment(), ownerScope: "") == .added)
        #expect(try await repository.add(moment("Same place, new id"), ownerScope: "") == .duplicate)
        #expect(try await repository.add(moment(start: 13_000), ownerScope: "") == .added)
        #expect(try await repository.add(moment(episode: "https://example.test/two.mp3"), ownerScope: "") == .added)
        #expect(try await repository.listActive(ownerScope: "").count == 3)
    }

    @Test("Remove by id and by episode/start soft-deletes with a bumped revision; unknown ones change nothing")
    func removes() async throws {
        let (database, repository, directory) = try await openDatabase()
        defer { cleanup(database, directory) }

        let first = moment("one", start: 1_000)
        let second = moment("two", start: 2_000)
        try await repository.add(first, ownerScope: "")
        try await repository.add(second, ownerScope: "")

        #expect(try await repository.remove(id: UUID(), ownerScope: "") == false)
        #expect(try await repository.remove(episode: first.enclosureURL, startMilliseconds: 99, ownerScope: "") == false)
        #expect(try await repository.remove(id: first.id, ownerScope: "") == true)
        #expect(try await repository.remove(episode: second.enclosureURL, startMilliseconds: 2_000, ownerScope: "") == true)
        #expect(try await repository.listActive(ownerScope: "").isEmpty)

        let firstRow = try #require(try await repository.fetch(ownerScope: "", id: first.canonicalID))
        #expect(firstRow.deletedAt != nil, "soft delete keeps a tombstone")
        #expect(firstRow.localRevision == 2)
        #expect(firstRow.updatedAt > firstRow.createdAt)
        #expect(firstRow.dirty == 1)
        #expect(try await repository.remove(id: first.id, ownerScope: "") == false, "already deleted is a no-op")
    }

    @Test("Edits strictly advance updatedAt and bump localRevision; soft delete keeps dirty")
    func revisionAndTimestampBumps() async throws {
        let (database, repository, directory) = try await openDatabase()
        defer { cleanup(database, directory) }

        let kept = moment("original", start: 5_000)
        try await repository.add(kept, ownerScope: "")
        let before = try #require(try await repository.fetch(ownerScope: "", id: kept.canonicalID))

        let edited = try #require(try await repository.update(
            ownerScope: "", id: kept.canonicalID,
            quoteText: "edited", translationText: "changed", note: "a note"
        ))
        #expect(edited.quoteText == "edited")
        #expect(edited.translationText == "changed")
        #expect(edited.note == "a note")
        #expect(edited.localRevision == before.localRevision + 1)
        #expect(edited.updatedAt > before.updatedAt)
        #expect(edited.dirty == 1)

        let editedAgain = try #require(try await repository.update(
            ownerScope: "", id: kept.canonicalID,
            quoteText: "edited again", translationText: nil, note: nil
        ))
        #expect(editedAgain.localRevision == edited.localRevision + 1)
        #expect(editedAgain.updatedAt > edited.updatedAt)

        #expect(try await repository.remove(id: kept.id, ownerScope: "") == true)
        let tombstone = try #require(try await repository.fetch(ownerScope: "", id: kept.canonicalID))
        #expect(tombstone.localRevision == editedAgain.localRevision + 1)
        #expect(tombstone.updatedAt > editedAgain.updatedAt)
        #expect(tombstone.dirty == 1)
    }

    @Test("Changes post a change notification; duplicates do not")
    func notifies() async throws {
        let (database, repository, directory) = try await openDatabase()
        defer { cleanup(database, directory) }

        let observed = LockedInt()
        let token = NotificationCenter.default.addObserver(
            forName: MomentRepository.didChangeNotification, object: nil, queue: nil
        ) { _ in observed.increment() }
        defer { NotificationCenter.default.removeObserver(token) }

        let kept = moment()
        #expect(try await repository.add(kept, ownerScope: "") == .added)
        #expect(try await repository.add(kept, ownerScope: "") == .duplicate)
        #expect(try await repository.remove(id: kept.id, ownerScope: "") == true)
        #expect(observed.value == 2, "a duplicate add changes nothing")
    }

    @Test("Owner scopes isolate reads, writes, edit and delete; the same UUID can exist in two scopes")
    func ownerScopeIsolation() async throws {
        let (database, repository, directory) = try await openDatabase()
        defer { cleanup(database, directory) }

        let sharedID = UUID()
        let anonymous = moment("anonymous copy", id: sharedID, at: 100)
        let account = moment("account copy", id: sharedID, at: 200)
        try await repository.add(anonymous, ownerScope: "")
        try await repository.add(account, ownerScope: "uid-A")

        let anonRows = try await repository.listActive(ownerScope: "")
        let accountRows = try await repository.listActive(ownerScope: "uid-A")
        #expect(anonRows.map(\.quoteText) == ["anonymous copy"])
        #expect(accountRows.map(\.quoteText) == ["account copy"])
        #expect(try await repository.listActive(ownerScope: "uid-B").isEmpty)

        #expect(try await repository.update(
            ownerScope: "uid-A", id: sharedID.uuidString, quoteText: "changed A",
            translationText: nil, note: nil
        )?.quoteText == "changed A")
        #expect(try await repository.fetch(ownerScope: "", id: sharedID.uuidString)?.quoteText == "anonymous copy")

        #expect(try await repository.remove(id: sharedID, ownerScope: "uid-A") == true)
        #expect(try await repository.listActive(ownerScope: "uid-A").isEmpty)
        #expect(try await repository.listActive(ownerScope: "").count == 1, "delete in one scope leaves the other")
    }

    @Test("Claim moves anonymous rows without clobbering existing account rows and marks claimed rows dirty")
    func claimWithoutClobbering() async throws {
        let (database, repository, directory) = try await openDatabase()
        defer { cleanup(database, directory) }

        let sharedID = UUID()
        let onlyAnonymousID = UUID()
        try await repository.add(
            moment("account row", id: sharedID, episode: "https://example.test/account.mp3", at: 100),
            ownerScope: "uid-A"
        )
        try await repository.add(
            moment("anonymous row", id: sharedID, episode: "https://example.test/anon-collision.mp3", at: 200),
            ownerScope: ""
        )
        try await repository.add(
            moment("anonymous only", id: onlyAnonymousID, episode: "https://example.test/anon-only.mp3", at: 300),
            ownerScope: ""
        )
        // Make the account row clean and the anonymous rows clean so claim's dirty flag is visible.
        let accountRow = try #require(try await repository.fetch(ownerScope: "uid-A", id: sharedID.uuidString))
        try await database.queue.write { db in
            try db.execute(
                sql: "UPDATE moment SET dirty = 0 WHERE ownerScope = 'uid-A' AND id = ?",
                arguments: [sharedID.uuidString.lowercased()]
            )
            try db.execute(sql: "UPDATE moment SET dirty = 0 WHERE ownerScope = ''")
        }
        _ = accountRow

        #expect(try await repository.claimAnonymous(ownerScope: "uid-A") == 1)

        let accountRows = try await repository.listActive(ownerScope: "uid-A")
        #expect(accountRows.count == 2)
        #expect(accountRows.first { $0.id == sharedID.uuidString.lowercased() }?.quoteText == "account row",
                "existing account row is not clobbered")
        let claimed = try #require(accountRows.first { $0.id == onlyAnonymousID.uuidString.lowercased() })
        #expect(claimed.quoteText == "anonymous only")
        #expect(claimed.dirty == 1)
        // The colliding anonymous row is preserved for signed-out reads.
        #expect(try await repository.listActive(ownerScope: "").map(\.quoteText) == ["anonymous row"])
    }

    private func moment(
        id: UUID,
        quote: String,
        episode: String = "https://example.test/one.mp3",
        start: Int = 12_000,
        at created: TimeInterval = 1_000
    ) -> Moment {
        moment(quote, id: id, episode: episode, start: start, at: created)
    }

    private func remoteDTO(
        id: UUID,
        quote: String,
        updatedAt: Int64,
        deletedAt: Int64? = nil,
        start: Int64 = 12_000
    ) -> V2MomentDTO {
        V2MomentDTO(
            id: id.uuidString.lowercased(),
            enclosureURL: "https://example.test/one.mp3",
            rssFeedURL: "https://example.test/feed.xml",
            episodeTitle: "Episode One",
            showTitle: "Night Kitchen",
            artworkURL: "https://example.test/cover.jpg",
            startMs: start,
            endMs: start,
            quoteText: quote,
            translationText: nil,
            note: nil,
            source: "transcript",
            createdAtMs: 1_000,
            updatedAtMs: updatedAt,
            deletedAtMs: deletedAt,
            serverSeq: updatedAt
        )
    }

    @Test("All acks and local oversize rejection are protected by localRevision")
    func ackRevisionProtection() async throws {
        let (database, repository, directory) = try await openDatabase()
        defer { cleanup(database, directory) }

        // conflict_server_won with a stale submitted revision must not clobber rev2.
        let conflictID = UUID()
        try await repository.add(moment(id: conflictID, quote: "local"), ownerScope: "uid-A")
        let conflictBefore = try #require(try await repository.fetch(ownerScope: "uid-A", id: conflictID.uuidString))
        let conflictEdited = try #require(try await repository.update(
            ownerScope: "uid-A", id: conflictID.uuidString, quoteText: "newer local",
            translationText: nil, note: nil
        ))
        #expect(conflictEdited.localRevision == 2)
        try await repository.applySync(
            ownerScope: "uid-A",
            submittedRevisions: [conflictID.uuidString.lowercased(): conflictBefore.localRevision],
            acks: [V2MomentAck(
                id: conflictID.uuidString.lowercased(), status: .conflictServerWon,
                authoritative: remoteDTO(id: conflictID, quote: "stale server", updatedAt: 5_000)
            )],
            changes: [], nextCursor: 1, serverTimeMs: 9_000
        )
        let conflictProtected = try #require(try await repository.fetch(ownerScope: "uid-A", id: conflictID.uuidString))
        #expect(conflictProtected.quoteText == "newer local")
        #expect(conflictProtected.dirty == 1)
        #expect(conflictProtected.localRevision == 2)

        // Equal-time authoritative winner applies while localRevision matches.
        let equalTime = conflictEdited.updatedAt
        try await repository.applySync(
            ownerScope: "uid-A",
            submittedRevisions: [conflictID.uuidString.lowercased(): conflictEdited.localRevision],
            acks: [V2MomentAck(
                id: conflictID.uuidString.lowercased(), status: .conflictServerWon,
                authoritative: remoteDTO(id: conflictID, quote: "server tie winner", updatedAt: equalTime)
            )],
            changes: [], nextCursor: 2, serverTimeMs: 9_001
        )
        let tieWinner = try #require(try await repository.fetch(ownerScope: "uid-A", id: conflictID.uuidString))
        #expect(tieWinner.quoteText == "server tie winner")
        #expect(tieWinner.dirty == 0)
        #expect(tieWinner.syncedAt == 9_001)
        #expect(tieWinner.localRevision == 2)

        // rejected with a stale revision keeps dirty; with matching revision marks rejected.
        let rejectedID = UUID()
        try await repository.add(moment(id: rejectedID, quote: "bad", episode: "https://example.test/r.mp3"), ownerScope: "uid-A")
        let rejectedBefore = try #require(try await repository.fetch(ownerScope: "uid-A", id: rejectedID.uuidString))
        let rejectedEdited = try #require(try await repository.update(
            ownerScope: "uid-A", id: rejectedID.uuidString, quoteText: "edited bad",
            translationText: nil, note: nil
        ))
        try await repository.applySync(
            ownerScope: "uid-A",
            submittedRevisions: [rejectedID.uuidString.lowercased(): rejectedBefore.localRevision],
            acks: [V2MomentAck(id: rejectedID.uuidString.lowercased(), status: .rejected)],
            changes: [], nextCursor: 3, serverTimeMs: 9_002
        )
        let rejectedProtected = try #require(try await repository.fetch(ownerScope: "uid-A", id: rejectedID.uuidString))
        #expect(rejectedProtected.dirty == 1)
        #expect(rejectedProtected.syncRejected == 0)
        #expect(rejectedProtected.quoteText == "edited bad")

        try await repository.applySync(
            ownerScope: "uid-A",
            submittedRevisions: [rejectedID.uuidString.lowercased(): rejectedEdited.localRevision],
            acks: [V2MomentAck(id: rejectedID.uuidString.lowercased(), status: .rejected)],
            changes: [remoteDTO(
                id: rejectedID, quote: "remote must not overwrite rejected",
                updatedAt: 50_000, start: 12_000
            )],
            nextCursor: 4, serverTimeMs: 9_003
        )
        let rejectedFinal = try #require(try await repository.fetch(ownerScope: "uid-A", id: rejectedID.uuidString))
        #expect(rejectedFinal.dirty == 0)
        #expect(rejectedFinal.syncRejected == 1)
        #expect(rejectedFinal.quoteText == "edited bad", "same-page changes do not overwrite syncRejected rows")

        // Local oversize rejection only applies to the expected revision.
        let oversizeID = UUID()
        try await repository.add(moment(id: oversizeID, quote: "size", episode: "https://example.test/o.mp3"), ownerScope: "uid-A")
        let oversizeBefore = try #require(try await repository.fetch(ownerScope: "uid-A", id: oversizeID.uuidString))
        let oversizeEdited = try #require(try await repository.update(
            ownerScope: "uid-A", id: oversizeID.uuidString, quoteText: "edit while rejecting",
            translationText: nil, note: nil
        ))
        #expect(try await repository.markSyncRejected(
            ownerScope: "uid-A", id: oversizeID.uuidString, expectedRevision: oversizeBefore.localRevision
        ) == false)
        let oversizeProtected = try #require(try await repository.fetch(ownerScope: "uid-A", id: oversizeID.uuidString))
        #expect(oversizeProtected.dirty == 1)
        #expect(oversizeProtected.syncRejected == 0)
        #expect(oversizeProtected.quoteText == "edit while rejecting")
        #expect(try await repository.markSyncRejected(
            ownerScope: "uid-A", id: oversizeID.uuidString, expectedRevision: oversizeEdited.localRevision
        ) == true)
        let oversizeRejected = try #require(try await repository.fetch(ownerScope: "uid-A", id: oversizeID.uuidString))
        #expect(oversizeRejected.dirty == 0)
        #expect(oversizeRejected.syncRejected == 1)
        try await repository.applySync(
            ownerScope: "uid-A",
            submittedRevisions: [:],
            acks: [],
            changes: [remoteDTO(id: oversizeID, quote: "remote oversize overwrite", updatedAt: 60_000)],
            nextCursor: 5, serverTimeMs: 9_004
        )
        let oversizeFinal = try #require(try await repository.fetch(ownerScope: "uid-A", id: oversizeID.uuidString))
        #expect(oversizeFinal.quoteText == "edit while rejecting")
        #expect(oversizeFinal.syncRejected == 1)

        // applied is revision-guarded too.
        let appliedID = UUID()
        try await repository.add(moment(id: appliedID, quote: "apply", episode: "https://example.test/p.mp3"), ownerScope: "uid-A")
        let appliedBefore = try #require(try await repository.fetch(ownerScope: "uid-A", id: appliedID.uuidString))
        let appliedEdited = try #require(try await repository.update(
            ownerScope: "uid-A", id: appliedID.uuidString, quoteText: "apply newer",
            translationText: nil, note: nil
        ))
        try await repository.applySync(
            ownerScope: "uid-A",
            submittedRevisions: [appliedID.uuidString.lowercased(): appliedBefore.localRevision],
            acks: [V2MomentAck(id: appliedID.uuidString.lowercased(), status: .applied)],
            changes: [], nextCursor: 6, serverTimeMs: 9_005
        )
        let appliedProtected = try #require(try await repository.fetch(ownerScope: "uid-A", id: appliedID.uuidString))
        #expect(appliedProtected.dirty == 1)
        #expect(appliedProtected.syncedAt == nil)
        try await repository.applySync(
            ownerScope: "uid-A",
            submittedRevisions: [appliedID.uuidString.lowercased(): appliedEdited.localRevision],
            acks: [V2MomentAck(id: appliedID.uuidString.lowercased(), status: .applied)],
            changes: [], nextCursor: 7, serverTimeMs: 9_006
        )
        let appliedFinal = try #require(try await repository.fetch(ownerScope: "uid-A", id: appliedID.uuidString))
        #expect(appliedFinal.dirty == 0)
        #expect(appliedFinal.syncedAt == 9_006)
    }

    @Test("Pull changes never overwrite channel dirty rows")
    func changesProtectDirtyRow() async throws {
        let (database, repository, directory) = try await openDatabase()
        defer { cleanup(database, directory) }
        let id = UUID()
        try await repository.add(moment(id: id, quote: "local"), ownerScope: "uid-A")
        _ = try await repository.update(
            ownerScope: "uid-A", id: id.uuidString, quoteText: "local newer",
            translationText: nil, note: nil
        )
        try await repository.applySync(
            ownerScope: "uid-A", submittedRevisions: [:], acks: [],
            changes: [remoteDTO(id: id, quote: "remote", updatedAt: 99_000)],
            nextCursor: 1, serverTimeMs: 9_000
        )
        let row = try #require(try await repository.fetch(ownerScope: "uid-A", id: id.uuidString))
        #expect(row.quoteText == "local newer")
        #expect(row.dirty == 1)
    }

    @Test("Purge removes rows and cursor for one UID while preserving other scopes and the legacy receipt")
    func purgeScope() async throws {
        let (database, repository, directory) = try await openDatabase()
        defer { cleanup(database, directory) }

        try await repository.add(moment("A", at: 100), ownerScope: "uid-A")
        try await repository.add(moment("B", at: 200), ownerScope: "uid-B")
        try await repository.add(moment("anon", at: 300), ownerScope: "")
        try await repository.setMomentsCursor(42, ownerScope: "uid-A")
        try await repository.setMomentsCursor(7, ownerScope: "uid-B")
        try await repository.setSyncStateValue("receipt-digest", forKey: LegacyMomentsMigrator.receiptKey)
        try await repository.setAccountDeletionPhase(.pendingRequest, for: "uid-A")

        #expect(try await repository.purgeConfirmedDeletion(ownerScope: "uid-A", nextPhase: nil) == 1)
        #expect(try await repository.listActive(ownerScope: "uid-A").isEmpty)
        #expect(try await repository.momentsCursor(ownerScope: "uid-A") == 0)
        #expect(try await repository.listActive(ownerScope: "uid-B").count == 1)
        #expect(try await repository.momentsCursor(ownerScope: "uid-B") == 7)
        #expect(try await repository.listActive(ownerScope: "").count == 1)
        #expect(try await repository.syncStateValue(forKey: LegacyMomentsMigrator.receiptKey) == "receipt-digest")
        #expect(try await repository.accountDeletionPhase(for: "uid-A") == nil)
        #expect(try await repository.listActive(ownerScope: "uid-A").isEmpty)
        // Writes for a UID with an unresolved deletion phase are gated.
        try await repository.setAccountDeletionPhase(.pendingRequest, for: "uid-A")
        await #expect(throws: MomentRepositoryError.accountDeletionPending("uid-A")) {
            _ = try await repository.add(moment("blocked"), ownerScope: "uid-A")
        }
        #expect(try await repository.accountDeletionPhase(for: "uid-A") == .pendingRequest)
    }
}

/// Thread-safe counter for notification observer assertions.
private final class LockedInt: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0
    func increment() {
        lock.lock(); stored += 1; lock.unlock()
    }
    var value: Int {
        lock.lock(); defer { lock.unlock() }; return stored
    }
}
