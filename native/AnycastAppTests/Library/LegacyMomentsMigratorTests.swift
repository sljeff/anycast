import CryptoKit
import Foundation
import GRDB
import Testing
@testable import AnycastKit

/// Receipt-guarded import of the retired v1 `moments.json` file into the
/// SQLite `moment` table (schema v7).
@Suite(.serialized)
@MainActor
struct LegacyMomentsMigratorTests {

    private func makeTempDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("legacy-moments-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func cleanup(_ database: AppDatabase, _ directory: URL) {
        try? database.queue.close()
        try? FileManager.default.removeItem(at: directory)
    }

    private func fixtureSandbox(_ relativePath: String) throws -> URL {
        let source = TestRepoAssets.repoRoot.appendingPathComponent("test/fixtures/\(relativePath)")
        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent("legacy-fixture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.copyItem(at: source, to: target)
        return target
    }

    private func writeLegacyFile(_ json: String, in directory: URL) throws -> URL {
        let momentsDirectory = directory.appendingPathComponent("Moments", isDirectory: true)
        try FileManager.default.createDirectory(at: momentsDirectory, withIntermediateDirectories: true)
        let file = momentsDirectory.appendingPathComponent("moments.json")
        try Data(json.utf8).write(to: file)
        return file
    }

    private func archivedFiles(in directory: URL, prefix: String) -> [URL] {
        let momentsDirectory = directory.appendingPathComponent("Moments", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: momentsDirectory.path)) ?? []
        return names.filter { $0.hasPrefix(prefix) && $0.hasSuffix(".json") }
            .sorted()
            .map { momentsDirectory.appendingPathComponent($0) }
    }

    @Test("v5 rc-2.0.0+45 database upgrades to the latest schema and imports legacy moments.json atomically")
    func v5FixtureLegacyImport() async throws {
        let sandbox = try fixtureSandbox("moments/v5_rc45")
        let dbURL = sandbox.appendingPathComponent("anycast.db")
        let momentsURL = sandbox.appendingPathComponent("Moments/moments.json")
        let rawBytes = try Data(contentsOf: momentsURL)
        let expectedDigest = SHA256.hash(data: rawBytes).map { String(format: "%02x", $0) }.joined()

        let database = try await AppDatabase.openAt(dbURL, localeIdentifier: "en_US")
        defer { cleanup(database, sandbox) }

        let version = try await database.queue.read { db in
            try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
        }
        #expect(version == Schema.version)

        let migrator = LegacyMomentsMigrator(database: database, fileURL: momentsURL)
        let outcome = try await migrator.migrate()
        #expect(outcome.kind == .imported)
        #expect(outcome.importedCount == 2)
        #expect(outcome.archivedURL != nil)
        #expect(outcome.disposition == .complete)

        let repository = database.momentRepository()
        let rows = try await repository.listActive(ownerScope: "")
        #expect(rows.count == 2)

        let first = try #require(rows.first { $0.id == "a1b2c3d4-e5f6-4a7b-8c9d-0e1f2a3b4c5d" })
        #expect(first.ownerScope == "")
        #expect(first.enclosureUrl == "https://example.test/rc45-ep.mp3")
        #expect(first.rssFeedUrl == "https://example.test/rc45-feed.xml")
        #expect(first.episodeTitle == "RC45 Episode")
        #expect(first.showTitle == "RC45 Show")
        #expect(first.artworkUrl == "https://example.test/cover.jpg")
        #expect(first.startMilliseconds == 42_000)
        #expect(first.endMilliseconds == 42_000, "legacy rows end at their start")
        #expect(first.quoteText == "A sentence kept in the legacy JSON file.")
        #expect(first.translationText == "A sentence translated from the legacy file.")
        #expect(first.note == nil)
        #expect(first.source == "migrated")
        #expect(first.createdAt == 1_700_000_000_123, "original epoch milliseconds preserved")
        #expect(first.updatedAt == 1_700_000_000_123)
        #expect(first.deletedAt == nil)
        #expect(first.localRevision == 1)
        #expect(first.dirty == 1)
        #expect(first.syncRejected == 0)
        #expect(first.syncedAt == nil)

        let second = try #require(rows.first { $0.id == "b2c3d4e5-f6a7-4b8c-9d0e-1f2a3b4c5d6e" })
        #expect(second.createdAt == 1_700_000_000_999)
        #expect(second.translationText == nil)
        #expect(second.rssFeedUrl == nil)

        let receipt = try await repository.syncStateValue(forKey: LegacyMomentsMigrator.receiptKey)
        #expect(receipt == expectedDigest)
        #expect(try await repository.syncStateValue(
            forKey: LegacyMomentsMigrator.dispositionKeyPrefix + expectedDigest
        ) == "complete")
        #expect(!FileManager.default.fileExists(atPath: momentsURL.path), "imported file was archived")
        let migrated = archivedFiles(in: sandbox, prefix: "moments.migrated-")
        #expect(migrated.count == 1)
        #expect(try Data(contentsOf: migrated[0]) == rawBytes, "archived bytes are intact")
        #expect(archivedFiles(in: sandbox, prefix: "moments.unreadable-").isEmpty)

        let subscriptions = try await database.subscriptionRepository().listAll()
        #expect(subscriptions.map(\.title) == ["RC45 Show"])
    }

    @Test("Failed rename after commit leaves the receipt; retry archives without re-inserting after account purge")
    func failedRenameRetryAndAccountPurgeNeverReimports() async throws {
        let directory = try makeTempDirectory()
        let dbURL = directory.appendingPathComponent("anycast.db")
        let fileURL = try writeLegacyFile(
            """
            {"version":1,"moments":[{
              "id":"11111111-2222-4333-8444-555555555555",
              "enclosureURL":"https://example.test/retry.mp3",
              "episodeTitle":"Retry Episode",
              "showTitle":"Retry Show",
              "startMilliseconds":5000,
              "text":"Survives rename failure without re-import.",
              "createdAt":1700000100000
            }]}
            """,
            in: directory
        )
        let rawBytes = try Data(contentsOf: fileURL)
        let digest = LegacyMomentsMigrator.fingerprint(of: rawBytes)
        let database = try await AppDatabase.openAt(dbURL, localeIdentifier: "en_US")
        defer { cleanup(database, directory) }
        let repository = database.momentRepository()

        let failingMigrator = LegacyMomentsMigrator(
            database: database,
            fileURL: fileURL,
            now: { Date(timeIntervalSince1970: 1_700_000_200) },
            moveItem: { _, _ in throw CocoaError(.fileWriteNoPermission) }
        )
        let first = try await failingMigrator.migrate()
        #expect(first.kind == .imported)
        #expect(first.importedCount == 1)
        #expect(first.archiveFailed)
        #expect(FileManager.default.fileExists(atPath: fileURL.path), "file remains for retry")
        #expect(try await repository.listActive(ownerScope: "").count == 1)
        #expect(try await repository.syncStateValue(forKey: LegacyMomentsMigrator.receiptKey) == digest)

        // Sign in as A, claim the imported rows and ownership metadata, then
        // purge A's local data as a deleted account.
        #expect(try await repository.claimAnonymous(ownerScope: "uid-A") == 1)
        #expect(try await repository.listActive(ownerScope: "uid-A").count == 1)
        #expect(try await repository.syncStateValue(
            forKey: LegacyMomentsMigrator.ownerKeyPrefix + digest
        ) == "uid-A")
        try await repository.setMomentsCursor(99, ownerScope: "uid-A")
        #expect(try await repository.purge(ownerScope: "uid-A") == 1)
        #expect(try await repository.listActive(ownerScope: "uid-A").isEmpty)
        #expect(try await repository.momentsCursor(ownerScope: "uid-A") == 0)
        #expect(try await repository.syncStateValue(forKey: LegacyMomentsMigrator.receiptKey) == digest,
                "device receipt survives purge")

        // Retry with a working rename: receipt matches, so only archiving runs.
        let retryMigrator = LegacyMomentsMigrator(
            database: database,
            fileURL: fileURL,
            now: { Date(timeIntervalSince1970: 1_700_000_300) }
        )
        let second = try await retryMigrator.migrate()
        #expect(second.kind == .receiptMatched)
        #expect(second.importedCount == 0)
        #expect(second.archivedURL != nil)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        #expect(archivedFiles(in: directory, prefix: "moments.migrated-").count == 1)
        #expect(try await repository.listActive(ownerScope: "").isEmpty,
                "receipt retry must not re-insert rows purged with account A")

        #expect(try await repository.claimAnonymous(ownerScope: "uid-B") == 0)
        #expect(try await repository.listActive(ownerScope: "uid-B").isEmpty)
        #expect(try await repository.listActive(ownerScope: "").isEmpty)
    }

    @Test("Partially invalid v1 files import valid rows and preserve the original aside as unreadable")
    func partiallyInvalidFilePreservesValidRowsAndOriginal() async throws {
        let directory = try makeTempDirectory()
        let dbURL = directory.appendingPathComponent("anycast.db")
        let json = """
        {"version":1,"moments":[
          {
            "id":"22222222-3333-4444-8555-666666666666",
            "enclosureURL":"https://example.test/valid.mp3",
            "episodeTitle":"Valid",
            "showTitle":"Show",
            "startMilliseconds":7,
            "text":"Valid row",
            "createdAt":1700000100000
          },
          {
            "id":"not-a-uuid",
            "enclosureURL":"https://example.test/invalid.mp3",
            "episodeTitle":"Invalid",
            "showTitle":"Show",
            "startMilliseconds":9,
            "text":"Invalid row",
            "createdAt":1700000100000
          }
        ]}
        """
        let fileURL = try writeLegacyFile(json, in: directory)
        let rawBytes = try Data(contentsOf: fileURL)
        let database = try await AppDatabase.openAt(dbURL, localeIdentifier: "en_US")
        defer { cleanup(database, directory) }

        let outcome = try await LegacyMomentsMigrator(
            database: database,
            fileURL: fileURL,
            now: { Date(timeIntervalSince1970: 1_700_000_400) }
        ).migrate()
        #expect(outcome.kind == .partialImport)
        #expect(outcome.importedCount == 1)
        #expect(outcome.disposition == .partial)

        let rows = try await database.momentRepository().listActive(ownerScope: "")
        #expect(rows.map(\.quoteText) == ["Valid row"])
        #expect(rows.first?.id == "22222222-3333-4444-8555-666666666666")
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
        let unreadable = archivedFiles(in: directory, prefix: "moments.unreadable-")
        #expect(unreadable.count == 1)
        #expect(try Data(contentsOf: unreadable[0]) == rawBytes, "original bytes preserved aside")
        #expect(archivedFiles(in: directory, prefix: "moments.migrated-").isEmpty)
        #expect(try await database.momentRepository().syncStateValue(forKey: LegacyMomentsMigrator.receiptKey)
            == LegacyMomentsMigrator.fingerprint(of: rawBytes))
    }

    @Test("Unreadable and newer-version files are preserved intact and never overwrite earlier archives")
    func unreadableAndNewerVersionPreservedWithoutOverwrite() async throws {
        let directory = try makeTempDirectory()
        let dbURL = directory.appendingPathComponent("anycast.db")
        let database = try await AppDatabase.openAt(dbURL, localeIdentifier: "en_US")
        defer { cleanup(database, directory) }
        let repository = database.momentRepository()
        let momentsDirectory = directory.appendingPathComponent("Moments", isDirectory: true)
        try FileManager.default.createDirectory(at: momentsDirectory, withIntermediateDirectories: true)

        let fixedNow = Date(timeIntervalSince1970: 1_700_000_500)
        let stamp = Int64((fixedNow.timeIntervalSince1970 * 1_000).rounded())

        let olderURL = momentsDirectory.appendingPathComponent("moments.unreadable-\(stamp).json")
        let olderBytes = Data("older archive".utf8)
        try olderBytes.write(to: olderURL)

        let futureBytes = Data(#"{"version": 99, "moments": [{"shape": "unknown"}]}"#.utf8)
        let futureURL = momentsDirectory.appendingPathComponent("moments.json")
        try futureBytes.write(to: futureURL)

        let futureOutcome = try await LegacyMomentsMigrator(
            database: database,
            fileURL: futureURL,
            now: { fixedNow }
        ).migrate()
        #expect(futureOutcome.kind == .unreadable)
        #expect(futureOutcome.importedCount == 0)
        #expect(futureOutcome.archivedURL != nil)
        #expect(try Data(contentsOf: olderURL) == olderBytes, "older archive not overwritten")
        #expect(futureOutcome.archivedURL != olderURL)
        #expect(try Data(contentsOf: #require(futureOutcome.archivedURL)) == futureBytes)
        #expect(!FileManager.default.fileExists(atPath: futureURL.path))
        #expect(try await repository.listActive(ownerScope: "").isEmpty)
        #expect(try await repository.syncStateValue(forKey: LegacyMomentsMigrator.receiptKey) == nil,
                "unparseable files do not claim an import receipt")

        let garbage = Data("{ this is not json".utf8)
        try garbage.write(to: futureURL)
        let garbageOutcome = try await LegacyMomentsMigrator(
            database: database,
            fileURL: futureURL,
            now: { fixedNow }
        ).migrate()
        #expect(garbageOutcome.kind == .unreadable)
        #expect(try Data(contentsOf: #require(garbageOutcome.archivedURL)) == garbage)
        #expect(try Data(contentsOf: olderURL) == olderBytes)
        #expect(try await repository.listActive(ownerScope: "").isEmpty)
    }

    @Test("Concurrent migrator calls insert rows once and archive the file once")
    func concurrentOpenSerializesImport() async throws {
        let directory = try makeTempDirectory()
        let dbURL = directory.appendingPathComponent("anycast.db")
        let fileURL = try writeLegacyFile(
            """
            {"version":1,"moments":[
              {"id":"33333333-4444-4555-8666-777777777777","enclosureURL":"https://example.test/a.mp3","episodeTitle":"A","showTitle":"S","startMilliseconds":1,"text":"A","createdAt":1000},
              {"id":"44444444-5555-4666-8777-888888888888","enclosureURL":"https://example.test/b.mp3","episodeTitle":"B","showTitle":"S","startMilliseconds":2,"text":"B","createdAt":2000},
              {"id":"55555555-6666-4777-8888-999999999999","enclosureURL":"https://example.test/c.mp3","episodeTitle":"C","showTitle":"S","startMilliseconds":3,"text":"C","createdAt":3000}
            ]}
            """,
            in: directory
        )
        let database = try await AppDatabase.openAt(dbURL, localeIdentifier: "en_US")
        defer { cleanup(database, directory) }

        let first = LegacyMomentsMigrator(
            database: database,
            fileURL: fileURL,
            now: { Date(timeIntervalSince1970: 1_700_000_600) }
        )
        let second = LegacyMomentsMigrator(
            database: database,
            fileURL: fileURL,
            now: { Date(timeIntervalSince1970: 1_700_000_600) }
        )
        async let outcomeA = first.migrate()
        async let outcomeB = second.migrate()
        let results = [try await outcomeA, try await outcomeB]

        #expect(results.filter { $0.kind == .imported }.count == 1)
        #expect(results.allSatisfy { $0.importedCount <= 3 })
        let rows = try await database.momentRepository().listActive(ownerScope: "")
        #expect(rows.count == 3, "rows are inserted exactly once")
        #expect(Set(rows.map(\.quoteText)) == ["A", "B", "C"])
        #expect(archivedFiles(in: directory, prefix: "moments.migrated-").count == 1)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    @Test("Strict parsing rejects boolean/fractional versions and out-of-range dates while preserving valid rows")
    func strictValidation() async throws {
        let directory = try makeTempDirectory()
        let dbURL = directory.appendingPathComponent("anycast.db")
        let fileURL = directory.appendingPathComponent("Moments/moments.json")
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        let database = try await AppDatabase.openAt(dbURL, localeIdentifier: "en_US")
        defer { cleanup(database, directory) }
        let repository = database.momentRepository()

        for badVersion in ["true", "1.5", "\"1\""] {
            let bytes = Data(#"{"version":\#(badVersion),"moments":[]}"#.utf8)
            try bytes.write(to: fileURL)
            let outcome = try await LegacyMomentsMigrator(
                database: database, fileURL: fileURL,
                now: { Date(timeIntervalSince1970: 1_700_001_000) }
            ).migrate()
            #expect(outcome.kind == .unreadable, "version \(badVersion) rejected")
            #expect(outcome.importedCount == 0)
            #expect(try await repository.listActive(ownerScope: "").isEmpty)
            #expect(try await repository.syncStateValue(forKey: LegacyMomentsMigrator.receiptKey) == nil)
            try? FileManager.default.removeItem(at: fileURL)
        }

        // Out-of-range and non-finite dates are invalid rows; the valid row
        // still imports and the original file is preserved aside.
        let mixed = """
        {"version":1,"moments":[
          {"id":"11111111-1111-4111-8111-111111111111","enclosureURL":"https://example.test/huge-date.mp3","episodeTitle":"Huge","showTitle":"S","startMilliseconds":1,"text":"huge","createdAt":1e30},
          {"id":"22222222-2222-4222-8222-222222222222","enclosureURL":"https://example.test/max-date.mp3","episodeTitle":"Max","showTitle":"S","startMilliseconds":2,"text":"near-max","createdAt":9223372036854775807},
          {"id":"33333333-3333-4333-8333-333333333333","enclosureURL":"https://example.test/string-date.mp3","episodeTitle":"String","showTitle":"S","startMilliseconds":3,"text":"string date","createdAt":"bad"},
          {"id":"44444444-4444-4444-8444-444444444444","enclosureURL":"https://example.test/ok.mp3","episodeTitle":"OK","showTitle":"S","startMilliseconds":4,"text":"valid","createdAt":1700000000123}
        ]}
        """
        let mixedBytes = Data(mixed.utf8)
        let unreadableBefore = archivedFiles(in: directory, prefix: "moments.unreadable-").count
        try mixedBytes.write(to: fileURL)
        let outcome = try await LegacyMomentsMigrator(
            database: database, fileURL: fileURL,
            now: { Date(timeIntervalSince1970: 1_700_001_100) }
        ).migrate()
        #expect(outcome.kind == .partialImport)
        #expect(outcome.importedCount == 1)
        #expect(outcome.disposition == .partial)
        let rows = try await repository.listActive(ownerScope: "")
        #expect(rows.map(\.quoteText) == ["valid"])
        #expect(rows.first?.createdAt == 1_700_000_000_123)
        let unreadable = archivedFiles(in: directory, prefix: "moments.unreadable-")
        #expect(unreadable.count == unreadableBefore + 1)
        #expect(unreadable.contains { (try? Data(contentsOf: $0)) == mixedBytes })
    }

    @Test("Duplicate IDs and existing anonymous edits or tombstones are never overwritten on digest change")
    func duplicateAndExistingRowsProtected() async throws {
        let directory = try makeTempDirectory()
        let database = try await AppDatabase.openAt(
            directory.appendingPathComponent("anycast.db"), localeIdentifier: "en_US"
        )
        defer { cleanup(database, directory) }
        let repository = database.momentRepository()
        let x = "11111111-2222-4333-8444-555555555555"
        let y = "22222222-3333-4444-8555-666666666666"
        let z = "33333333-4444-4555-8666-777777777777"
        let firstFile = try writeLegacyFile(
            """
            {"version":1,"moments":[
              {"id":"\(x)","enclosureURL":"https://example.test/x.mp3","episodeTitle":"X","showTitle":"S","startMilliseconds":1,"text":"archive v1 x","createdAt":1000},
              {"id":"\(y)","enclosureURL":"https://example.test/y.mp3","episodeTitle":"Y","showTitle":"S","startMilliseconds":2,"text":"archive v1 y","createdAt":2000}
            ]}
            """,
            in: directory
        )
        let firstOutcome = try await LegacyMomentsMigrator(
            database: database, fileURL: firstFile,
            now: { Date(timeIntervalSince1970: 1_700_002_000) }
        ).migrate()
        #expect(firstOutcome.kind == .imported)

        _ = try await repository.update(
            ownerScope: "", id: x, quoteText: "user edited x", translationText: nil, note: nil
        )
        _ = try await repository.remove(id: UUID(uuidString: y)!, ownerScope: "")
        let editedBefore = try #require(try await repository.fetch(ownerScope: "", id: x))
        let tombstoneBefore = try #require(try await repository.fetch(ownerScope: "", id: y))

        let secondFile = directory.appendingPathComponent("Moments/moments.json")
        let secondJSON = """
        {"version":1,"moments":[
          {"id":"\(x)","enclosureURL":"https://example.test/x.mp3","episodeTitle":"X","showTitle":"S","startMilliseconds":1,"text":"archive v2 x","createdAt":1000},
          {"id":"\(y)","enclosureURL":"https://example.test/y.mp3","episodeTitle":"Y","showTitle":"S","startMilliseconds":2,"text":"archive v2 y","createdAt":2000},
          {"id":"\(z)","enclosureURL":"https://example.test/z.mp3","episodeTitle":"Z","showTitle":"S","startMilliseconds":3,"text":"new z","createdAt":3000},
          {"id":"\(z)","enclosureURL":"https://example.test/z2.mp3","episodeTitle":"Z2","showTitle":"S","startMilliseconds":4,"text":"duplicate z","createdAt":4000}
        ]}
        """
        let secondBytes = Data(secondJSON.utf8)
        try secondBytes.write(to: secondFile)
        let secondOutcome = try await LegacyMomentsMigrator(
            database: database, fileURL: secondFile,
            now: { Date(timeIntervalSince1970: 1_700_002_100) }
        ).migrate()
        #expect(secondOutcome.kind == .partialImport)
        #expect(secondOutcome.importedCount == 1, "only new z imported; duplicate z is a conflict")
        #expect(secondOutcome.disposition == .partial)

        let edited = try #require(try await repository.fetch(ownerScope: "", id: x))
        #expect(edited.quoteText == "user edited x")
        #expect(edited.localRevision == editedBefore.localRevision)
        let tombstone = try #require(try await repository.fetch(ownerScope: "", id: y))
        #expect(tombstone.deletedAt == tombstoneBefore.deletedAt)
        #expect(tombstone.quoteText == "archive v1 y")
        let newZ = try #require(try await repository.fetch(ownerScope: "", id: z))
        #expect(newZ.quoteText == "new z")
        #expect(try await repository.listActive(ownerScope: "").allSatisfy { $0.quoteText != "duplicate z" })
        let unreadable = archivedFiles(in: directory, prefix: "moments.unreadable-")
        #expect(unreadable.count == 1)
        #expect(try Data(contentsOf: unreadable[0]) == secondBytes)
        #expect(try await repository.syncStateValue(
            forKey: LegacyMomentsMigrator.receiptKey
        ) == LegacyMomentsMigrator.fingerprint(of: secondBytes))
    }

    @Test("Retrying a partially invalid rename archives it as unreadable, never migrated")
    func partialRetryNeverRelabelsAsMigrated() async throws {
        let directory = try makeTempDirectory()
        let database = try await AppDatabase.openAt(
            directory.appendingPathComponent("anycast.db"), localeIdentifier: "en_US"
        )
        defer { cleanup(database, directory) }
        let fileURL = try writeLegacyFile(
            """
            {"version":1,"moments":[
              {"id":"aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee","enclosureURL":"https://example.test/ok.mp3","episodeTitle":"OK","showTitle":"S","startMilliseconds":1,"text":"valid","createdAt":1000},
              {"id":"not-a-uuid","enclosureURL":"https://example.test/bad.mp3","episodeTitle":"Bad","showTitle":"S","startMilliseconds":2,"text":"bad","createdAt":2000}
            ]}
            """,
            in: directory
        )
        let raw = try Data(contentsOf: fileURL)
        let first = try await LegacyMomentsMigrator(
            database: database, fileURL: fileURL,
            now: { Date(timeIntervalSince1970: 1_700_003_000) },
            moveItem: { _, _ in throw CocoaError(.fileWriteNoPermission) }
        ).migrate()
        #expect(first.kind == .partialImport)
        #expect(first.archiveFailed)
        #expect(first.disposition == .partial)
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        let retry = try await LegacyMomentsMigrator(
            database: database, fileURL: fileURL,
            now: { Date(timeIntervalSince1970: 1_700_003_100) }
        ).migrate()
        #expect(retry.kind == .receiptMatched)
        #expect(retry.disposition == .partial)
        let archived = try #require(retry.archivedURL)
        #expect(archived.lastPathComponent.hasPrefix("moments.unreadable-"))
        #expect(archivedFiles(in: directory, prefix: "moments.migrated-").isEmpty)
        #expect(try Data(contentsOf: archived) == raw)
    }

    @Test("Archive cleanup only targets fully imported archives owned by the deleted UID")
    func cleanupOwnershipTargeting() async throws {
        let directory = try makeTempDirectory()
        let database = try await AppDatabase.openAt(
            directory.appendingPathComponent("anycast.db"), localeIdentifier: "en_US"
        )
        defer { cleanup(database, directory) }
        let repository = database.momentRepository()
        let momentsDirectory = directory.appendingPathComponent("Moments", isDirectory: true)
        try FileManager.default.createDirectory(at: momentsDirectory, withIntermediateDirectories: true)

        let ownedFile = try writeLegacyFile(
            """
            {"version":1,"moments":[{"id":"bbbbbbbb-cccc-4ddd-8eee-ffffffffffff","enclosureURL":"https://example.test/owned.mp3","episodeTitle":"Owned","showTitle":"S","startMilliseconds":1,"text":"owned","createdAt":1000}]}
            """,
            in: directory
        )
        let ownedDigest = LegacyMomentsMigrator.fingerprint(of: try Data(contentsOf: ownedFile))
        // Failed rename leaves moments.json pending for retry.
        _ = try await LegacyMomentsMigrator(
            database: database, fileURL: ownedFile,
            now: { Date(timeIntervalSince1970: 1_700_004_000) },
            moveItem: { _, _ in throw CocoaError(.fileWriteNoPermission) }
        ).migrate()
        #expect(try await repository.claimAnonymous(ownerScope: "uid-A") == 1)
        #expect(try await repository.syncStateValue(
            forKey: LegacyMomentsMigrator.ownerKeyPrefix + ownedDigest
        ) == "uid-A")

        // A second complete archive owned by B (file existence synthetic) and
        // an unowned archive are never selected for A.
        let bDigest = String(repeating: "b", count: 64)
        let unknownDigest = String(repeating: "c", count: 64)
        let bFile = "moments.migrated-9991.json"
        let unknownFile = "moments.migrated-9992.json"
        try Data("b".utf8).write(to: momentsDirectory.appendingPathComponent(bFile))
        try Data("u".utf8).write(to: momentsDirectory.appendingPathComponent(unknownFile))
        for (digest, owner, filename) in [
            (bDigest, "uid-B", bFile),
            (unknownDigest, nil, unknownFile),
        ] {
            try await repository.setSyncStateValue("complete", forKey: LegacyMomentsMigrator.dispositionKeyPrefix + digest)
            try await repository.setSyncStateValue("[\"id\"]", forKey: LegacyMomentsMigrator.idsKeyPrefix + digest)
            try await repository.setSyncStateValue(filename, forKey: LegacyMomentsMigrator.archiveKeyPrefix + digest)
            if let owner {
                try await repository.setSyncStateValue(owner, forKey: LegacyMomentsMigrator.ownerKeyPrefix + digest)
            }
        }

        let items = try await repository.deletionArchiveCleanupItems(ownerScope: "uid-A")
        #expect(items.map(\.digest) == [ownedDigest])
        #expect(items[0].filenames.contains("moments.json"),
                "receipt-matched pending source left by rename failure is cleaned for its owner")
        #expect(!items.contains { $0.filenames.contains(bFile) })
        #expect(!items.contains { $0.filenames.contains(unknownFile) })
    }

    @Test("Archive cleanup propagates read failures instead of assuming zero anonymous rows")
    func cleanupReadFailurePropagates() async throws {
        let directory = try makeTempDirectory()
        let database = try await AppDatabase.openAt(
            directory.appendingPathComponent("anycast.db"), localeIdentifier: "en_US"
        )
        defer { cleanup(database, directory) }
        let repository = database.momentRepository()
        try await repository.setSyncStateValue("complete", forKey: LegacyMomentsMigrator.dispositionKeyPrefix + "d")
        try await repository.setSyncStateValue("[\"id\"]", forKey: LegacyMomentsMigrator.idsKeyPrefix + "d")
        try await repository.setSyncStateValue("uid-A", forKey: LegacyMomentsMigrator.ownerKeyPrefix + "d")
        try await repository.setSyncStateValue("moments.migrated-1.json", forKey: LegacyMomentsMigrator.archiveKeyPrefix + "d")
        try database.queue.close()
        await #expect(throws: (any Error).self) {
            _ = try await repository.deletionArchiveCleanupItems(ownerScope: "uid-A")
        }
    }
}
