import Foundation
import GRDB
import Testing
@testable import AnycastKit

/// Schema v9 additions to the latest schema: Inbox episode GUIDs plus per-feed sync cursors. Fresh installs
/// and every supported historical schema (frozen v3/v4 fixtures and
/// hard-coded v5/v6/v7/v8 shapes) must land on the exact same schema without
/// touching existing rows.
@Suite(.serialized)
struct FeedSyncMigrationTests {

    // MARK: - Fresh install

    @Test("Fresh install is the latest schema with feedEpisode.guid and feedSyncState")
    func freshInstallIsSchema9() async throws {
        let (database, directory) = try await makeFresh()
        defer { SandboxCleanup.remove(directory, closing: [database.queue]) }

        let version = try await database.queue.read { db in
            try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
        }
        #expect(version == 10)
        #expect(Schema.version == 10)

        let shape = try await database.queue.read { db -> (Bool, [String], [String], [String]) in
            let feedColumns = try String.fetchAll(
                db, sql: "SELECT name FROM pragma_table_info('feedEpisode') ORDER BY cid"
            )
            let syncColumns = try String.fetchAll(
                db, sql: "SELECT name FROM pragma_table_info('feedSyncState') ORDER BY cid"
            )
            let syncInfo = try Row.fetchAll(db, sql: "PRAGMA table_info('feedSyncState')")
            let notNull = syncInfo.compactMap { row -> String? in
                let notNullFlag: Int = row["notnull"] ?? 0
                let name: String = row["name"] ?? ""
                return notNullFlag == 1 ? name : nil
            }
            let pk = syncInfo.compactMap { row -> String? in
                let pkFlag: Int = row["pk"] ?? 0
                let name: String = row["name"] ?? ""
                return pkFlag > 0 ? name : nil
            }
            return (feedColumns.last == "guid", feedColumns, syncColumns, notNull + pk)
        }
        #expect(shape.0)
        #expect(shape.2 == ["rssFeedUrl", "feedId", "syncCursor", "syncedAt"])
        #expect(shape.3.contains("rssFeedUrl"))
        #expect(shape.3.contains("feedId"))
        #expect(shape.3.contains("syncCursor"))
        #expect(shape.3.contains("syncedAt"))
    }

    // MARK: - Frozen fixtures

    @Test("Frozen db_v3 and db_light fixtures upgrade to the latest schema with exact parity")
    func frozenFixturesUpgradeToV9() async throws {
        let (fresh, freshDirectory) = try await makeFresh()
        defer { SandboxCleanup.remove(freshDirectory, closing: [fresh.queue]) }
        let freshSnapshot = try await schemaSnapshot(fresh)

        for bucket in ["db_v3", "db_light"] {
            let sandbox = try RepoAssets.sandboxedCopy(ofFixtureDirectory: "db/\(bucket)")
            let database = try await AppDatabase.openAt(
                sandbox.appendingPathComponent("anycast.db"), localeIdentifier: "en_US"
            )
            defer { SandboxCleanup.remove(sandbox, closing: [database.queue]) }

            let version = try await database.queue.read { db in
                try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
            }
            #expect(version == 10, "\(bucket): upgraded to v10")
            #expect(try await schemaSnapshot(database) == freshSnapshot, "\(bucket): schema parity")

            let guidState = try await database.queue.read { db -> (Bool, Int) in
                let guidExists = try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(
                      SELECT 1 FROM pragma_table_info('feedEpisode') WHERE name = 'guid'
                    )
                """) ?? false
                let nonNull = try Int.fetchOne(
                    db, sql: "SELECT COUNT(*) FROM feedEpisode WHERE guid IS NOT NULL"
                ) ?? -1
                return (guidExists, nonNull)
            }
            #expect(guidState.0, "\(bucket): guid column present")
            #expect(guidState.1 == 0, "\(bucket): migrated rows keep NULL guid")
            let stateCount = try await database.queue.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM feedSyncState") ?? -1
            }
            #expect(stateCount == 0, "\(bucket): no sync cursors created during migration")
        }
    }

    // MARK: - Hard-coded historical v5...v8

    @Test("Hard-coded v5, v6, v7 and v8 databases upgrade to the latest schema with parity and rows preserved")
    func historicalV5ThroughV8Upgrade() async throws {
        let (fresh, freshDirectory) = try await makeFresh()
        defer { SandboxCleanup.remove(freshDirectory, closing: [fresh.queue]) }
        let freshSnapshot = try await schemaSnapshot(fresh)

        for version in 5...8 {
            let directory = try makeDirectory("anycast-feed-v\(version)")
            let url = directory.appendingPathComponent("anycast.db")
            try HistoricalSchema.createDatabase(at: url, version: version)
            defer { try? FileManager.default.removeItem(at: directory) }

            let before = try HistoricalSchema.snapshot(url: url, version: version)
            let database = try await AppDatabase.openAt(url, localeIdentifier: "en_US")
            defer { SandboxCleanup.remove(directory, closing: [database.queue]) }

            let migratedVersion = try await database.queue.read { db in
                try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
            }
            #expect(migratedVersion == 10, "v\(version): upgraded to v10")
            #expect(try await schemaSnapshot(database) == freshSnapshot, "v\(version): schema parity")

            let after = try await HistoricalSchema.snapshot(database: database, version: version)
            for (table, expected) in before {
                #expect(after[table] == expected, "v\(version): \(table) rows changed")
            }
            let feedRows = try await database.feedRepository().listAll()
            #expect(feedRows.count == 1, "v\(version): existing feed row kept")
            #expect(feedRows.first?.guid == nil, "v\(version): migrated row guid is NULL")
            #expect(feedRows.first?.title == "Old Title")
            let rowsWithGuid = try await database.queue.read { db in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM feedEpisode WHERE guid IS NOT NULL") ?? -1
            }
            #expect(rowsWithGuid == 0, "v\(version): guid NULL for all existing rows")

            // Reopen applies no migration again and preserves rows/cursor.
            try await database.feedSyncStateRepository().upsert(
                FeedSyncStateRow(
                    rssFeedUrl: "https://old.example/feed.xml",
                    feedId: "feed-old",
                    syncCursor: "cursor-old",
                    syncedAt: 1_700_000_000_000
                )
            )
            try database.queue.close()
            let reopened = try await AppDatabase.openAt(url, localeIdentifier: "en_US")
            defer { SandboxCleanup.remove(directory, closing: [reopened.queue]) }
            let reopenedVersion = try await reopened.queue.read { db in
                try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
            }
            #expect(reopenedVersion == 10, "v\(version): reopen stays v10")
            let state = try await reopened.feedSyncStateRepository()
                .get(rssFeedURL: "https://old.example/feed.xml")
            #expect(state?.feedId == "feed-old")
            #expect(state?.syncCursor == "cursor-old")
            let reopenedAfter = try await HistoricalSchema.snapshot(database: reopened, version: version)
            for (table, expected) in before {
                #expect(reopenedAfter[table] == expected, "v\(version): reopen changed \(table) rows")
            }
        }
    }

    @Test("FeedEpisodeRow reads and writes rows with and without guid after upgrade")
    func feedEpisodeGuidReadWrite() async throws {
        let directory = try makeDirectory("anycast-feed-guid")
        let url = directory.appendingPathComponent("anycast.db")
        try HistoricalSchema.createDatabase(at: url, version: 8)
        let database = try await AppDatabase.openAt(url, localeIdentifier: "en_US")
        defer { SandboxCleanup.remove(directory, closing: [database.queue]) }

        let repository = database.feedRepository()
        let existing = try await repository.listAll()
        #expect(existing.count == 1)
        #expect(existing.first?.guid == nil, "upgraded row has no guid")

        try await repository.insertMany([
            FeedEpisodeRow(
                title: "With Guid", description: "desc", duration: 30_000,
                enclosureUrl: "https://new.example/with-guid.mp3",
                pubDate: 1_700_000_100_000,
                imageUrl: "https://new.example/img.jpg",
                channelTitle: "Old Show",
                rssFeedUrl: "https://old.example/feed.xml",
                guid: "guid-123"
            ),
            FeedEpisodeRow(
                title: "Without Guid", description: "desc", duration: 31_000,
                enclosureUrl: "https://new.example/no-guid.mp3",
                pubDate: 1_700_000_200_000,
                imageUrl: nil,
                channelTitle: "Old Show",
                rssFeedUrl: "https://old.example/feed.xml",
                guid: nil
            ),
        ])

        let rows = try await repository.listAll()
        let withGuid = rows.first { $0.enclosureUrl == "https://new.example/with-guid.mp3" }
        let withoutGuid = rows.first { $0.enclosureUrl == "https://new.example/no-guid.mp3" }
        #expect(withGuid?.guid == "guid-123")
        #expect(withoutGuid?.guid == nil)
        let identities = try await repository.identityKeys()
        #expect(identities.enclosureUrls.contains("https://new.example/with-guid.mp3"))
        #expect(identities.guidKeys.contains(FeedSyncGuidKey(
            rssFeedUrl: "https://old.example/feed.xml", guid: "guid-123"
        )))
    }

    @Test("Idempotent reopen does not re-migrate or disturb sync state")
    func idempotentReopen() async throws {
        let directory = try makeDirectory("anycast-feed-reopen")
        let url = directory.appendingPathComponent("anycast.db")
        try HistoricalSchema.createDatabase(at: url, version: 8)
        defer { try? FileManager.default.removeItem(at: directory) }

        let first = try await AppDatabase.openAt(url, localeIdentifier: "en_US")
        try await first.feedSyncStateRepository().upsert(
            FeedSyncStateRow(
                rssFeedUrl: "https://old.example/feed.xml",
                feedId: "feed-1",
                syncCursor: "cursor-1",
                syncedAt: 42
            )
        )
        let firstRows = try await first.feedRepository().listAll()
        try first.queue.close()

        let second = try await AppDatabase.openAt(url, localeIdentifier: "en_US")
        defer { SandboxCleanup.remove(directory, closing: [second.queue]) }
        let version = try await second.queue.read { db in
            try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
        }
        #expect(version == 10)
        #expect(try await second.feedRepository().listAll() == firstRows)
        let state = try await second.feedSyncStateRepository()
            .get(rssFeedURL: "https://old.example/feed.xml")
        #expect(state == FeedSyncStateRow(
            rssFeedUrl: "https://old.example/feed.xml",
            feedId: "feed-1",
            syncCursor: "cursor-1",
            syncedAt: 42
        ))
    }

    @Test("A v5 guid conflict rolls back every intervening migration without replacing the file")
    func schema5WithExistingGuidRollsBackAllSteps() async throws {
        let directory = try makeDirectory("anycast-v5-guid-conflict")
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("anycast.db")
        try HistoricalSchema.createDatabase(at: url, version: 5)
        let setup = try DatabaseQueue(path: url.path)
        try await setup.write { db in
            try db.execute(sql: "ALTER TABLE feedEpisode ADD COLUMN guid TEXT")
            try db.execute(sql: "UPDATE feedEpisode SET guid = 'original-guid' WHERE id = 1")
        }
        // Compare the entire catalog: even the earlier subtitle ALTERs and
        // Moments/Listening tables and indexes must disappear on rollback.
        let catalogSQL = "SELECT sql FROM sqlite_master WHERE sql IS NOT NULL ORDER BY type, name"
        let catalog = try await setup.read { try String.fetchAll($0, sql: catalogSQL) }
        try setup.close()
        let rows = try HistoricalSchema.snapshot(url: url, version: 5)
        let files = FileManager.default
        let inode = try #require(try files.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber)
        let siblings = try files.contentsOfDirectory(atPath: directory.path).sorted()

        await #expect(throws: (any Error).self) {
            _ = try await AppDatabase.openAt(url, localeIdentifier: "en_US") { _, _ in
                Issue.record("A migration conflict must not quarantine the database")
            }
        }

        #expect(try files.contentsOfDirectory(atPath: directory.path).sorted() == siblings)
        #expect(try files.attributesOfItem(atPath: url.path)[.systemFileNumber] as? NSNumber == inode)
        var config = Configuration()
        config.readonly = true
        let check = try DatabaseQueue(path: url.path, configuration: config)
        defer { try? check.close() }
        let (version, afterCatalog, guid) = try await check.read { db in
            try (
                Int.fetchOne(db, sql: "PRAGMA user_version"),
                String.fetchAll(db, sql: catalogSQL),
                String.fetchOne(db, sql: "SELECT guid FROM feedEpisode WHERE id = 1")
            )
        }
        #expect(version == 5)
        #expect(afterCatalog == catalog)
        #expect(guid == "original-guid")
        #expect(try HistoricalSchema.snapshot(url: url, version: 5) == rows)
    }

    @Test("v8 database whose feedEpisode already has guid fails atomically and is not quarantined")
    func schema8WithExistingGuidFailsAtomically() async throws {
        let directory = try makeDirectory("anycast-feed-conflict")
        let url = directory.appendingPathComponent("anycast.db")
        try HistoricalSchema.createDatabase(at: url, version: 8)
        defer { try? FileManager.default.removeItem(at: directory) }

        let setup = try DatabaseQueue(path: url.path)
        try await setup.write { db in
            try db.execute(sql: "ALTER TABLE feedEpisode ADD COLUMN guid TEXT")
            try db.execute(sql: "UPDATE feedEpisode SET guid = 'existing-guid' WHERE id = 1")
        }
        try setup.close()

        await #expect(throws: (any Error).self) {
            _ = try await AppDatabase.openAt(url, localeIdentifier: "en_US")
        }

        let check = try DatabaseQueue(path: url.path)
        defer { try? check.close() }
        let state = try await check.read { db -> (Int, String?, String?, Bool, String?) in
            let version = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? -1
            let title = try String.fetchOne(db, sql: "SELECT title FROM feedEpisode WHERE id = 1")
            let guid = try String.fetchOne(db, sql: "SELECT guid FROM feedEpisode WHERE id = 1")
            let hasSyncState = try Bool.fetchOne(
                db,
                sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = 'feedSyncState')"
            ) ?? true
            let subscriptionTitle = try String.fetchOne(
                db, sql: "SELECT title FROM subscription WHERE id = 1"
            )
            return (version, title, guid, hasSyncState, subscriptionTitle)
        }
        #expect(state.0 == 8, "version stays at 8 after failed v9 step")
        #expect(state.1 == "Old Title", "user row unchanged")
        #expect(state.2 == "existing-guid", "pre-existing guid column untouched")
        #expect(!state.3, "feedSyncState was not created by the rolled-back step")
        #expect(state.4 == "Old Show", "unrelated subscription row unchanged")

        let siblings = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(!siblings.contains { $0.contains("corrupt") }, "not quarantined")
        #expect(FileManager.default.fileExists(atPath: url.path), "file was not recreated")
    }

    // MARK: - Transactions

    @Test("Sync merge rolls back episodes and sync state when the subscription write fails")
    func syncMergeRollback() async throws {
        let (database, directory) = try await makeFresh()
        defer { SandboxCleanup.remove(directory, closing: [database.queue]) }

        try await database.subscriptionRepository().addMany([
            SubscriptionRow(
                rssFeedUrl: "https://rollback.example/feed.xml",
                title: "Existing Rollback Subscription"
            ),
        ])
        let rollbackSubscriptionId = try await database.subscriptionRepository()
            .listAll().first?.id
        let rollbackSnapshot = try await snapshot(database, "https://rollback.example/feed.xml")

        try await database.queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_subscription_insert
                BEFORE INSERT ON subscription
                BEGIN
                  SELECT RAISE(ABORT, 'forced subscription failure');
                END
            """)
        }

        let merge = FeedSyncMerge(
            rssFeedUrl: "https://rollback.example/feed.xml",
            subscription: SubscriptionRow(
                id: rollbackSubscriptionId,
                rssFeedUrl: "https://rollback.example/feed.xml",
                title: "Rollback Show",
                lastUpdated: 1_700_000_000_000
            ),
            episodes: [
                FeedEpisodeRow(
                    title: "Rollback Episode",
                    enclosureUrl: "https://rollback.example/ep.mp3",
                    pubDate: 1_700_000_000_000,
                    channelTitle: "Rollback Show",
                    rssFeedUrl: "https://rollback.example/feed.xml",
                    guid: "rollback-guid"
                ),
            ],
            syncState: FeedSyncStateRow(
                rssFeedUrl: "https://rollback.example/feed.xml",
                feedId: "feed-rollback",
                syncCursor: "cursor-rollback",
                syncedAt: 1_700_000_000_000
            ),
            expectedSubscriptionId: rollbackSubscriptionId,
            expectedLifecycleToken: rollbackSnapshot.lifecycleToken
        )

        await #expect(throws: (any Error).self) {
            try await database.feedRepository().applySyncMerge(merge)
        }

        let counts = try await database.queue.read { db -> (Int, Int, Int) in
            let episodes = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM feedEpisode") ?? -1
            let subscriptions = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM subscription") ?? -1
            let states = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM feedSyncState") ?? -1
            return (episodes, subscriptions, states)
        }
        #expect(counts.0 == 0, "episodes rolled back")
        #expect(counts.1 == 1, "existing subscription untouched; new write rolled back")
        #expect(counts.2 == 0, "feedSyncState rolled back")

        // Removing the failing trigger lets the same merge land all three writes.
        try await database.queue.write { db in
            try db.execute(sql: "DROP TRIGGER fail_subscription_insert")
        }
        try await database.feedRepository().applySyncMerge(merge)
        let countsAfter = try await database.queue.read { db -> (Int, Int, Int) in
            let episodes = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM feedEpisode") ?? -1
            let subscriptions = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM subscription") ?? -1
            let states = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM feedSyncState") ?? -1
            return (episodes, subscriptions, states)
        }
        #expect(countsAfter == (1, 1, 1))
    }

    @Test("v8 DB with preexisting feedSyncState fails statement 2 and rolls back the guid ALTER")
    func schema8PreexistingFeedSyncStateRollsBackAlter() async throws {
        let directory = try makeDirectory("anycast-feed-statement2")
        let url = directory.appendingPathComponent("anycast.db")
        try HistoricalSchema.createDatabase(at: url, version: 8)
        defer { try? FileManager.default.removeItem(at: directory) }

        let setup = try DatabaseQueue(path: url.path)
        try await setup.write { db in
            try db.execute(sql: """
                CREATE TABLE feedSyncState (
                  rssFeedUrl TEXT PRIMARY KEY,
                  feedId TEXT NOT NULL,
                  syncCursor TEXT NOT NULL,
                  syncedAt INTEGER NOT NULL
                )
                """)
            try db.execute(sql: """
                INSERT INTO feedSyncState (rssFeedUrl, feedId, syncCursor, syncedAt)
                VALUES ('https://existing.example/feed.xml', 'existing-feed', 'existing-cursor', 7)
                """)
        }
        try setup.close()

        await #expect(throws: (any Error).self) {
            _ = try await AppDatabase.openAt(url, localeIdentifier: "en_US")
        }

        let check = try DatabaseQueue(path: url.path)
        defer { try? check.close() }
        let state = try await check.read { db -> (Int, [String], String?, String?, Int) in
            let version = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? -1
            let feedColumns = try String.fetchAll(
                db, sql: "SELECT name FROM pragma_table_info('feedEpisode') ORDER BY cid"
            )
            let title = try String.fetchOne(db, sql: "SELECT title FROM feedEpisode WHERE id = 1")
            let cursor = try String.fetchOne(
                db, sql: "SELECT syncCursor FROM feedSyncState WHERE rssFeedUrl = 'https://existing.example/feed.xml'"
            )
            let syncCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM feedSyncState") ?? -1
            return (version, feedColumns, title, cursor, syncCount)
        }
        #expect(state.0 == 8, "version stays at 8")
        #expect(!state.1.contains("guid"), "statement 1 ALTER rolled back with statement 2 failure")
        #expect(state.2 == "Old Title", "existing feed row untouched")
        #expect(state.3 == "existing-cursor", "preexisting feedSyncState row untouched")
        #expect(state.4 == 1, "no rows added or removed from preexisting table")

        let siblings = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(!siblings.contains { $0.contains("corrupt") }, "not quarantined")
        #expect(FileManager.default.fileExists(atPath: url.path), "file was not recreated")
    }

    @Test("Merge skips cleanly when the subscription was removed while the request was in flight")
    func unsubscribeWhileInFlightSkipsMerge() async throws {
        let (database, directory) = try await makeFresh()
        defer { SandboxCleanup.remove(directory, closing: [database.queue]) }

        let feedURL = "https://in-flight.example/feed.xml"
        let subscription = SubscriptionRow(rssFeedUrl: feedURL, title: "In Flight Show")
        try await database.subscriptionRepository().addMany([subscription])
        let expectedId = try await database.subscriptionRepository().listAll().first?.id
        let expectedSnapshot = try await snapshot(database, feedURL)
        try await database.subscriptionRepository().remove(subscription)

        let merge = FeedSyncMerge(
            rssFeedUrl: feedURL,
            subscription: SubscriptionRow(id: expectedId, rssFeedUrl: feedURL, title: "In Flight Show"),
            episodes: [
                FeedEpisodeRow(
                    title: "Late Episode",
                    enclosureUrl: "https://in-flight.example/late.mp3",
                    pubDate: 1_700_000_000_000,
                    channelTitle: "In Flight Show",
                    rssFeedUrl: feedURL,
                    guid: "late-guid"
                ),
            ],
            syncState: FeedSyncStateRow(
                rssFeedUrl: feedURL, feedId: "late-feed", syncCursor: "late-cursor", syncedAt: 1
            ),
            expectedSubscriptionId: expectedId,
            expectedLifecycleToken: expectedSnapshot.lifecycleToken
        )

        let applied = try await database.feedRepository().applySyncMerge(merge)
        #expect(applied == false, "unsubscribed feed merge is skipped")
        let batchApplied = try await database.feedRepository().applySyncMerges([merge])
        #expect(batchApplied.appliedURLs.isEmpty)

        let counts = try await database.queue.read { db -> (Int, Int, Int) in
            let episodes = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM feedEpisode") ?? -1
            let subscriptions = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM subscription") ?? -1
            let states = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM feedSyncState") ?? -1
            return (episodes, subscriptions, states)
        }
        #expect(counts.0 == 0, "no episodes written for a removed subscription")
        #expect(counts.1 == 0, "subscription not recreated")
        #expect(counts.2 == 0, "sync cursor not written")
    }

    @Test("Auth guard suppresses a queued merge or cursor deletion for a stale session")
    func authGuardSuppressesQueuedWrites() async throws {
        let (database, directory) = try await makeFresh()
        defer { SandboxCleanup.remove(directory, closing: [database.queue]) }

        let feedURL = "https://guarded.example/feed.xml"
        try await database.subscriptionRepository().addMany([
            SubscriptionRow(rssFeedUrl: feedURL, title: "Guarded Show"),
        ])
        let guardedId = try await database.subscriptionRepository().listAll().first?.id
        let guardedSnapshot = try await snapshot(database, feedURL)
        try await database.feedSyncStateRepository().upsert(FeedSyncStateRow(
            rssFeedUrl: feedURL, feedId: "old-feed", syncCursor: "old-cursor", syncedAt: 1
        ))
        let merge = FeedSyncMerge(
            rssFeedUrl: feedURL,
            subscription: SubscriptionRow(id: guardedId, rssFeedUrl: feedURL, title: "Guarded Show"),
            episodes: [
                FeedEpisodeRow(
                    title: "Guarded Episode",
                    enclosureUrl: "https://guarded.example/ep.mp3",
                    pubDate: 1_700_000_000_000,
                    channelTitle: "Guarded Show",
                    rssFeedUrl: feedURL,
                    guid: "guarded-guid"
                ),
            ],
            syncState: FeedSyncStateRow(
                rssFeedUrl: feedURL, feedId: "new-feed", syncCursor: "new-cursor", syncedAt: 2
            ),
            expectedSubscriptionId: guardedId,
            expectedLifecycleToken: guardedSnapshot.lifecycleToken
        )

        let applied = try await database.feedRepository().applySyncMerge(
            merge, authGuard: { false }
        )
        #expect(applied == false)
        #expect(try await database.feedRepository().count() == 0)
        #expect(try await database.feedSyncStateRepository().get(rssFeedURL: feedURL)?.syncCursor == "old-cursor")

        try await database.feedSyncStateRepository().delete(
            rssFeedURLs: [feedURL], authGuard: { false }
        )
        #expect(try await database.feedSyncStateRepository().get(rssFeedURL: feedURL)?.syncCursor == "old-cursor")
    }

    @Test("Direct refresh transaction guards auth, skips unsubscribed feeds, and cleans K13 cursors")
    func directRefreshTransactionGuards() async throws {
        let (database, directory) = try await makeFresh()
        defer { SandboxCleanup.remove(directory, closing: [database.queue]) }

        let feedURL = "https://refresh.example/feed.xml"
        let sameTitleURL = "https://same-title.example/feed.xml"
        try await database.subscriptionRepository().addMany([
            SubscriptionRow(rssFeedUrl: feedURL, title: "Initial Title"),
            SubscriptionRow(rssFeedUrl: sameTitleURL, title: "Fetched Title"),
        ])
        let feedStoredId = try await database.subscriptionRepository()
            .get(byRSSFeedURL: feedURL)?.id
        let feedSnapshot = try await snapshot(database, feedURL)
        try await database.feedSyncStateRepository().upsert(FeedSyncStateRow(
            rssFeedUrl: sameTitleURL, feedId: "same-title", syncCursor: "same-cursor", syncedAt: 1
        ))
        let updatedSubscription = SubscriptionRow(
            id: feedStoredId, rssFeedUrl: feedURL, title: "Fetched Title"
        )
        let episode = FeedEpisodeRow(
            title: "Direct Episode",
            enclosureUrl: "https://refresh.example/ep.mp3",
            pubDate: 1_700_000_000_000,
            channelTitle: "Fetched Title",
            rssFeedUrl: feedURL,
            guid: "direct-guid"
        )

        // A stale auth guard aborts the whole transaction, including K13 cleanup.
        let aborted = try await database.feedRepository().applyDirectRefresh(
            subscriptions: [updatedSubscription],
            episodes: [episode],
            expectedSyncCursors: [feedURL: .absent],
            expectedLifecycleTokens: [feedURL: feedSnapshot.lifecycleToken],
            authGuard: { false }
        )
        #expect(aborted == DirectRefreshApplyResult())
        #expect(try await database.feedRepository().count() == 0)
        var subscriptions = try await database.subscriptionRepository().listAll()
        #expect(subscriptions.contains { $0.rssFeedUrl == sameTitleURL })
        #expect(try await database.feedSyncStateRepository().get(rssFeedURL: sameTitleURL)?.syncCursor == "same-cursor")

        // A current session applies the update, K13 replacement and cursor cleanup.
        let applied = try await database.feedRepository().applyDirectRefresh(
            subscriptions: [updatedSubscription],
            episodes: [episode],
            expectedSyncCursors: [feedURL: .absent],
            expectedLifecycleTokens: [feedURL: feedSnapshot.lifecycleToken],
            authGuard: { true }
        )
        #expect(applied == DirectRefreshApplyResult(subscriptionsSaved: true, episodesSaved: true))
        subscriptions = try await database.subscriptionRepository().listAll()
        #expect(subscriptions.map(\.rssFeedUrl) == [feedURL])
        #expect(subscriptions.first?.title == "Fetched Title")
        #expect(try await database.feedSyncStateRepository().get(rssFeedURL: sameTitleURL) == nil)
        #expect(try await database.feedRepository().count() == 1)

        // Membership re-check inside the transaction skips an unsubscribed feed
        // and its episodes without touching the surviving subscription.
        try await database.subscriptionRepository().remove(SubscriptionRow(
            rssFeedUrl: feedURL, title: "Fetched Title"
        ))
        let removedResult = try await database.feedRepository().applyDirectRefresh(
            subscriptions: [SubscriptionRow(id: feedStoredId, rssFeedUrl: feedURL, title: "Fetched Title")],
            episodes: [
                FeedEpisodeRow(
                    title: "Skipped Episode",
                    enclosureUrl: "https://refresh.example/skipped.mp3",
                    rssFeedUrl: feedURL,
                    guid: "skipped-guid"
                ),
            ],
            expectedSyncCursors: [feedURL: .absent],
            expectedLifecycleTokens: [feedURL: feedSnapshot.lifecycleToken],
            authGuard: { true }
        )
        #expect(removedResult == DirectRefreshApplyResult())
        #expect(try await database.subscriptionRepository().listAll().isEmpty)
        #expect(try await database.feedRepository().count() == 1)
    }

    @Test("K13 same-title replacement deletes the displaced URL's feedSyncState atomically")
    func k13DisplacedURLCursorCleanup() async throws {
        let (database, directory) = try await makeFresh()
        defer { SandboxCleanup.remove(directory, closing: [database.queue]) }

        let oldURL = "https://old-title.example/feed.xml"
        let newURL = "https://new-title.example/feed.xml"
        try await database.subscriptionRepository().addMany([
            SubscriptionRow(rssFeedUrl: oldURL, title: "Same Title"),
        ])
        try await database.feedSyncStateRepository().upsert(FeedSyncStateRow(
            rssFeedUrl: oldURL, feedId: "old-feed", syncCursor: "old-cursor", syncedAt: 1
        ))

        // SubscriptionRepository.addMany path.
        try await database.subscriptionRepository().addMany([
            SubscriptionRow(rssFeedUrl: newURL, title: "Same Title"),
        ])
        let subscriptions = try await database.subscriptionRepository().listAll()
        #expect(subscriptions.map(\.rssFeedUrl) == [newURL])
        var states = try await database.feedSyncStateRepository().listAll()
        #expect(states.isEmpty, "displaced old URL cursor removed by addMany")

        // FeedRepository.applySyncMerge path.
        let oldMergeURL = "https://old-merge.example/feed.xml"
        let newMergeURL = "https://new-merge.example/feed.xml"
        try await database.subscriptionRepository().addMany([
            SubscriptionRow(rssFeedUrl: oldMergeURL, title: "Merged Title"),
            SubscriptionRow(rssFeedUrl: newMergeURL, title: "Old New Title"),
        ])
        try await database.feedSyncStateRepository().upsert(FeedSyncStateRow(
            rssFeedUrl: oldMergeURL, feedId: "old-merge", syncCursor: "old-merge-cursor", syncedAt: 2
        ))
        try await database.feedSyncStateRepository().upsert(FeedSyncStateRow(
            rssFeedUrl: newMergeURL, feedId: "old-new", syncCursor: "old-new-cursor", syncedAt: 3
        ))

        let newMergeId = try await database.subscriptionRepository()
            .get(byRSSFeedURL: newMergeURL)?.id
        let newMergeSnapshot = try await snapshot(database, newMergeURL)
        let merge = FeedSyncMerge(
            rssFeedUrl: newMergeURL,
            subscription: SubscriptionRow(
                id: newMergeId, rssFeedUrl: newMergeURL, title: "Merged Title"
            ),
            episodes: [],
            syncState: FeedSyncStateRow(
                rssFeedUrl: newMergeURL, feedId: "new-feed", syncCursor: "new-cursor", syncedAt: 4
            ),
            expectedSubscriptionId: newMergeId,
            expectedLifecycleToken: newMergeSnapshot.lifecycleToken
        )
        let applied = try await database.feedRepository().applySyncMerge(merge)
        #expect(applied)
        let afterSubscriptions = try await database.subscriptionRepository().listAll()
        #expect(!afterSubscriptions.contains { $0.rssFeedUrl == oldMergeURL }, "old same-title row evicted")
        #expect(afterSubscriptions.first { $0.rssFeedUrl == newMergeURL }?.title == "Merged Title")
        states = try await database.feedSyncStateRepository().listAll()
        #expect(states.allSatisfy { $0.rssFeedUrl != oldMergeURL }, "evicted URL cursor removed in merge transaction")
        let newState = states.first { $0.rssFeedUrl == newMergeURL }
        #expect(newState?.syncCursor == "new-cursor")
    }

    @Test("SubscriptionRepository.remove handles a title match whose rssFeedUrl is NULL")
    func removeTitleMatchWithNullURL() async throws {
        let (database, directory) = try await makeFresh()
        defer { SandboxCleanup.remove(directory, closing: [database.queue]) }

        try await database.subscriptionRepository().addMany([
            SubscriptionRow(rssFeedUrl: nil, title: "Title Only"),
        ])
        let stored = try await database.subscriptionRepository().listAll()
        #expect(stored.count == 1)
        #expect(stored.first?.rssFeedUrl == nil)

        try await database.subscriptionRepository().remove(
            SubscriptionRow(rssFeedUrl: nil, title: "Title Only")
        )
        #expect(try await database.subscriptionRepository().listAll().isEmpty)
    }

    @Test("SubscriptionRepository.remove deletes the matching feedSyncState row")
    func subscriptionRemoveDeletesSyncState() async throws {
        let (database, directory) = try await makeFresh()
        defer { SandboxCleanup.remove(directory, closing: [database.queue]) }

        let removed = SubscriptionRow(
            rssFeedUrl: "https://remove.example/feed.xml", title: "Remove Show"
        )
        let kept = SubscriptionRow(
            rssFeedUrl: "https://keep.example/feed.xml", title: "Keep Show"
        )
        try await database.subscriptionRepository().addMany([removed, kept])
        try await database.feedSyncStateRepository().upsert(FeedSyncStateRow(
            rssFeedUrl: "https://remove.example/feed.xml",
            feedId: "remove-feed", syncCursor: "remove-cursor", syncedAt: 1
        ))
        try await database.feedSyncStateRepository().upsert(FeedSyncStateRow(
            rssFeedUrl: "https://keep.example/feed.xml",
            feedId: "keep-feed", syncCursor: "keep-cursor", syncedAt: 2
        ))

        try await database.subscriptionRepository().remove(removed)

        let remainingSubscriptions = try await database.subscriptionRepository().listAll()
        #expect(remainingSubscriptions.map(\.rssFeedUrl) == ["https://keep.example/feed.xml"])
        let remainingStates = try await database.feedSyncStateRepository().listAll()
        #expect(remainingStates.map(\.rssFeedUrl) == ["https://keep.example/feed.xml"])
    }

    @Test("Batch sync page rolls back all merges and cursors together when one write fails")
    func syncMergesBatchAtomicRollback() async throws {
        let (database, directory) = try await makeFresh()
        defer { SandboxCleanup.remove(directory, closing: [database.queue]) }

        let urlA = "https://batch-a.example/feed.xml"
        let urlB = "https://batch-b.example/feed.xml"
        try await database.subscriptionRepository().addMany([
            SubscriptionRow(rssFeedUrl: urlA, title: "Show A"),
            SubscriptionRow(rssFeedUrl: urlB, title: "Show B"),
        ])
        let idA = try await database.subscriptionRepository().get(byRSSFeedURL: urlA)?.id
        let idB = try await database.subscriptionRepository().get(byRSSFeedURL: urlB)?.id
        let tokenA = try await snapshot(database, urlA).lifecycleToken
        let tokenB = try await snapshot(database, urlB).lifecycleToken
        try await database.feedSyncStateRepository().upsert(FeedSyncStateRow(
            rssFeedUrl: urlA, feedId: "old-a", syncCursor: "old-cursor-a", syncedAt: 1
        ))
        try await database.feedSyncStateRepository().upsert(FeedSyncStateRow(
            rssFeedUrl: urlB, feedId: "old-b", syncCursor: "old-cursor-b", syncedAt: 1
        ))
        try await database.queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_subscription_insert
                BEFORE INSERT ON subscription
                WHEN NEW.title = 'Fail Title'
                BEGIN
                  SELECT RAISE(ABORT, 'forced subscription failure');
                END
            """)
        }
        let mergeA = FeedSyncMerge(
            rssFeedUrl: urlA,
            subscription: SubscriptionRow(id: idA, rssFeedUrl: urlA, title: "Updated A"),
            episodes: [
                FeedEpisodeRow(
                    title: "A Episode", enclosureUrl: "https://batch-a.example/ep.mp3",
                    pubDate: 1_700_000_000_000, rssFeedUrl: urlA, guid: "a-guid"
                ),
            ],
            syncState: FeedSyncStateRow(
                rssFeedUrl: urlA, feedId: "new-a", syncCursor: "new-cursor-a", syncedAt: 2
            ),
            expectedSubscriptionId: idA,
            expectedLifecycleToken: tokenA
        )
        let mergeB = FeedSyncMerge(
            rssFeedUrl: urlB,
            subscription: SubscriptionRow(id: idB, rssFeedUrl: urlB, title: "Fail Title"),
            episodes: [
                FeedEpisodeRow(
                    title: "B Episode", enclosureUrl: "https://batch-b.example/ep.mp3",
                    pubDate: 1_700_000_001_000, rssFeedUrl: urlB, guid: "b-guid"
                ),
            ],
            syncState: FeedSyncStateRow(
                rssFeedUrl: urlB, feedId: "new-b", syncCursor: "new-cursor-b", syncedAt: 2
            ),
            expectedSubscriptionId: idB,
            expectedLifecycleToken: tokenB
        )

        await #expect(throws: (any Error).self) {
            _ = try await database.feedRepository().applySyncMerges([mergeA, mergeB])
        }
        #expect(try await database.feedRepository().count() == 0, "merge A episodes rolled back")
        let states = try await database.feedSyncStateRepository().listAll()
        #expect(Dictionary(uniqueKeysWithValues: states.map { ($0.rssFeedUrl, $0.syncCursor) }) == [
            urlA: "old-cursor-a", urlB: "old-cursor-b",
        ])
        let subscriptions = try await database.subscriptionRepository().listAll()
        #expect(subscriptions.first { $0.rssFeedUrl == urlA }?.title == "Show A")
        #expect(subscriptions.first { $0.rssFeedUrl == urlB }?.title == "Show B")
    }

    @Test("Sync merges reject stale subscription ids after unsubscribe and same-URL resubscribe")
    func syncMergeRejectsRecreatedSubscription() async throws {
        let (database, directory) = try await makeFresh()
        defer { SandboxCleanup.remove(directory, closing: [database.queue]) }

        let url = "https://generation-sync.example/feed.xml"
        let original = SubscriptionRow(rssFeedUrl: url, title: "Original")
        try await database.subscriptionRepository().addMany([original])
        let oldId = try #require(try await database.subscriptionRepository().get(byRSSFeedURL: url)?.id)
        let oldToken = try await snapshot(database, url).lifecycleToken
        try await database.feedSyncStateRepository().upsert(FeedSyncStateRow(
            rssFeedUrl: url, feedId: "old-feed", syncCursor: "old-cursor", syncedAt: 1
        ))
        try await database.subscriptionRepository().remove(original)
        let replacement = SubscriptionRow(rssFeedUrl: url, title: "Replacement")
        try await database.subscriptionRepository().addMany([replacement])
        let newId = try #require(try await database.subscriptionRepository().get(byRSSFeedURL: url)?.id)
        try await database.feedSyncStateRepository().upsert(FeedSyncStateRow(
            rssFeedUrl: url, feedId: "new-feed", syncCursor: "new-cursor", syncedAt: 2
        ))
        try await database.feedRepository().insertMany([
            FeedEpisodeRow(
                title: "New Episode", enclosureUrl: "https://generation-sync.example/new.mp3",
                pubDate: 2_000, rssFeedUrl: url, guid: "new-guid"
            ),
        ])

        let staleMerge = FeedSyncMerge(
            rssFeedUrl: url,
            subscription: SubscriptionRow(id: oldId, rssFeedUrl: url, title: "Stale Title"),
            episodes: [
                FeedEpisodeRow(
                    title: "Stale Episode", enclosureUrl: "https://generation-sync.example/stale.mp3",
                    pubDate: 1_000, rssFeedUrl: url, guid: "stale-guid"
                ),
            ],
            syncState: FeedSyncStateRow(
                rssFeedUrl: url, feedId: "stale-feed", syncCursor: "stale-cursor", syncedAt: 3
            ),
            expectedSubscriptionId: oldId,
            expectedSyncCursor: .present("old-cursor"),
            expectedLifecycleToken: oldToken
        )
        let applied = try await database.feedRepository().applySyncMerges([staleMerge])
        #expect(applied.appliedURLs.isEmpty)
        let storedSubscriptions = try await database.subscriptionRepository().listAll()
        #expect(storedSubscriptions.first { $0.rssFeedUrl == url }?.id == newId)
        #expect(storedSubscriptions.first { $0.rssFeedUrl == url }?.title == "Replacement")
        let storedEpisodes = try await database.feedRepository().listAll()
        #expect(storedEpisodes.map(\.guid) == ["new-guid"])
        let state = try await database.feedSyncStateRepository().get(rssFeedURL: url)
        #expect(state?.syncCursor == "new-cursor")
    }

    @Test("Direct refresh validates id/url, keeps max lastUpdated and deletes cursors only on commit")
    func directRefreshGenerationAndCursorDiscipline() async throws {
        let (database, directory) = try await makeFresh()
        defer { SandboxCleanup.remove(directory, closing: [database.queue]) }

        let url = "https://generation-direct.example/feed.xml"
        let local = SubscriptionRow(
            rssFeedUrl: url, title: "Old Title", lastUpdated: 5_000
        )
        try await database.subscriptionRepository().addMany([local])
        let storedId = try #require(try await database.subscriptionRepository().get(byRSSFeedURL: url)?.id)
        let initialToken = try await snapshot(database, url).lifecycleToken
        try await database.feedSyncStateRepository().upsert(FeedSyncStateRow(
            rssFeedUrl: url, feedId: "old", syncCursor: "old-cursor", syncedAt: 1
        ))
        let update = SubscriptionRow(
            id: storedId, rssFeedUrl: url, title: "New Title", lastUpdated: 3_000
        )
        let episode = FeedEpisodeRow(
            title: "Direct Episode", enclosureUrl: "https://generation-direct.example/ep.mp3",
            pubDate: 4_000, rssFeedUrl: url, guid: "direct-guid"
        )
        let applied = try await database.feedRepository().applyDirectRefresh(
            subscriptions: [update],
            episodes: [episode],
            expectedSyncCursors: [url: .present("old-cursor")],
            expectedLifecycleTokens: [url: initialToken]
        )
        #expect(applied == DirectRefreshApplyResult(subscriptionsSaved: true, episodesSaved: true))
        let stored = try await database.subscriptionRepository().get(byRSSFeedURL: url)
        #expect(stored?.title == "New Title")
        #expect(stored?.lastUpdated == 5_000, "transaction keeps max(existing, incoming)")
        #expect(try await database.feedSyncStateRepository().get(rssFeedURL: url) == nil,
                "successful direct refresh deletes cursor in the same transaction")
        #expect(try await database.feedRepository().count() == 1)

        // A wrong subscription id (unsubscribe + same-URL resubscribe) skips
        // the update, its episodes and the cursor deletion.
        try await database.feedSyncStateRepository().upsert(FeedSyncStateRow(
            rssFeedUrl: url, feedId: "newer", syncCursor: "newer-cursor", syncedAt: 2
        ))
        let afterDirectToken = try await snapshot(database, url).lifecycleToken
        let staleUpdate = SubscriptionRow(
            id: storedId + 100, rssFeedUrl: url, title: "Stale Title", lastUpdated: 9_000
        )
        let staleEpisode = FeedEpisodeRow(
            title: "Stale Direct Episode",
            enclosureUrl: "https://generation-direct.example/stale.mp3",
            pubDate: 6_000, rssFeedUrl: url, guid: "stale-direct-guid"
        )
        let skipped = try await database.feedRepository().applyDirectRefresh(
            subscriptions: [staleUpdate],
            episodes: [staleEpisode],
            expectedSyncCursors: [url: .present("newer-cursor")],
            expectedLifecycleTokens: [url: afterDirectToken]
        )
        #expect(skipped == DirectRefreshApplyResult())
        #expect(try await database.subscriptionRepository().get(byRSSFeedURL: url)?.title == "New Title")
        #expect(try await database.feedRepository().count() == 1)
        #expect(try await database.feedSyncStateRepository().get(rssFeedURL: url)?.syncCursor == "newer-cursor")

        // Same id/url but wrong expected old cursor is rejected too.
        let cursorMismatchUpdate = SubscriptionRow(
            id: storedId, rssFeedUrl: url, title: "Old Cursor Stale", lastUpdated: 9_000
        )
        let cursorMismatch = try await database.feedRepository().applyDirectRefresh(
            subscriptions: [cursorMismatchUpdate],
            episodes: [],
            expectedSyncCursors: [url: .present("old-cursor")],
            expectedLifecycleTokens: [url: afterDirectToken]
        )
        #expect(cursorMismatch == DirectRefreshApplyResult())
        #expect(try await database.subscriptionRepository().get(byRSSFeedURL: url)?.title == "New Title")
        #expect(try await database.feedSyncStateRepository().get(rssFeedURL: url)?.syncCursor == "newer-cursor")

        // Wrong rssFeedUrl for an existing id is likewise rejected.
        let wrongURLUpdate = SubscriptionRow(
            id: storedId, rssFeedUrl: "https://other.example/feed.xml", title: "Wrong URL"
        )
        let wrongURLResult = try await database.feedRepository().applyDirectRefresh(
            subscriptions: [wrongURLUpdate],
            episodes: [],
            expectedSyncCursors: ["https://other.example/feed.xml": .absent],
            expectedLifecycleTokens: ["https://other.example/feed.xml": 0]
        )
        #expect(wrongURLResult == DirectRefreshApplyResult())
    }

    // MARK: - Helpers

    private func makeDirectory(_ name: String) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeFresh() async throws -> (AppDatabase, URL) {
        let directory = try makeDirectory("anycast-feed-fresh")
        let database = try await AppDatabase.openAt(
            directory.appendingPathComponent("anycast.db"), localeIdentifier: "en_US"
        )
        return (database, directory)
    }

    private func snapshot(
        _ database: AppDatabase,
        _ url: String
    ) async throws -> FeedSyncSubscriptionSnapshot {
        let snapshots = try await database.feedRepository().syncSnapshot()
        return try #require(snapshots.first { $0.subscription.rssFeedUrl == url })
    }

    private func schemaSnapshot(_ database: AppDatabase) async throws -> [String: String] {
        try await database.queue.read { db in
            let tables = try String.fetchAll(
                db,
                sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name"
            )
            var snapshot: [String: String] = [:]
            for table in tables {
                let columns = try String.fetchAll(
                    db,
                    sql: """
                    SELECT name || ' ' || type
                         || ' notnull=' || "notnull"
                         || ' default=' || COALESCE(dflt_value, 'NULL')
                         || ' pk=' || pk
                    FROM pragma_table_info('\(table)')
                    ORDER BY cid
                    """
                )
                let indexes = try Row.fetchAll(
                    db,
                    sql: "SELECT name, \"unique\" FROM pragma_index_list('\(table)') ORDER BY name"
                )
                var indexLines: [String] = []
                for index in indexes {
                    let indexName = index["name"] as String
                    let unique = index["unique"] as Int
                    let columns = try String.fetchAll(
                        db,
                        sql: "SELECT name FROM pragma_index_info('\(indexName)') ORDER BY seqno"
                    )
                    indexLines.append("index unique=\(unique) cols=\(columns.joined(separator: ","))")
                }
                snapshot[table] = (columns + indexLines.sorted()).joined(separator: "\n")
            }
            return snapshot
        }
    }
}

// MARK: - Hard-coded historical schemas (frozen copies of released DDL)

/// These strings are deliberately hard-coded historical snapshots. They must
/// never be derived from `Schema.tableCreators` so parity tests catch drift.
private enum HistoricalSchema {

    static let baseV5Tables: [String] = [
        """
        CREATE TABLE feedEpisode (
          id INTEGER PRIMARY KEY,
          title TEXT,
          description TEXT,
          duration INTEGER,
          enclosureUrl TEXT UNIQUE,
          pubDate INTEGER,
          imageUrl TEXT,
          channelTitle TEXT,
          rssFeedUrl TEXT
        )
        """,
        """
        CREATE TABLE playlistEpisode (
          id INTEGER PRIMARY KEY,
          title TEXT,
          description TEXT,
          duration INTEGER,
          enclosureUrl TEXT UNIQUE,
          pubDate INTEGER,
          imageUrl TEXT,
          channelTitle TEXT,
          rssFeedUrl TEXT,
          playlistId INTEGER,
          position REAL,
          playedDuration INTEGER
        )
        """,
        """
        CREATE TABLE subscription (
          id INTEGER PRIMARY KEY,
          rssFeedUrl TEXT UNIQUE,
          title TEXT UNIQUE,
          description TEXT,
          imageUrl TEXT,
          link TEXT,
          categories TEXT,
          author TEXT,
          email TEXT,
          lastUpdated INTEGER
        )
        """,
        """
        CREATE TABLE playlist (
          id INTEGER PRIMARY KEY,
          title TEXT,
          position INTEGER
        )
        """,
        """
        CREATE TABLE player (
          id INTEGER PRIMARY KEY,
          currentPlaylistId INTEGER
        )
        """,
        """
        CREATE TABLE settings (
          id INTEGER PRIMARY KEY,
          darkMode INTEGER,
          speed REAL,
          skipSilence INTEGER,
          autoSleepTimer TEXT,
          maxCacheCount INTEGER,
          countryCode TEXT,
          targetLanguage TEXT,
          autoRefreshInterval INTEGER,
          maxFeedEpisodes INTEGER,
          maxHistoryEpisodes INTEGER,
          continuousPlaying INTEGER DEFAULT 1
        )
        """,
        """
        CREATE TABLE subtitle (
          id INTEGER PRIMARY KEY,
          enclosureUrl TEXT UNIQUE,
          status TEXT,
          subtitle TEXT,
          language TEXT,
          summary TEXT
        )
        """,
        """
        CREATE TABLE historyEpisode (
          id INTEGER PRIMARY KEY,
          title TEXT,
          description TEXT,
          duration INTEGER,
          enclosureUrl TEXT UNIQUE,
          pubDate INTEGER,
          imageUrl TEXT,
          channelTitle TEXT,
          rssFeedUrl TEXT,
          lastPlayedAt INTEGER
        )
        """,
        """
        CREATE TABLE translation (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          enclosureUrl TEXT UNIQUE,
          status TEXT,
          translation TEXT,
          language TEXT
        )
        """,
    ]

    static let subtitleV6Table = """
        CREATE TABLE subtitle (
          id INTEGER PRIMARY KEY,
          enclosureUrl TEXT UNIQUE,
          status TEXT,
          subtitle TEXT,
          language TEXT,
          summary TEXT,
          engine TEXT,
          granularity TEXT,
          payloadVersion INTEGER DEFAULT 1,
          wordPayloadPath TEXT
        )
        """

    static let momentTablesV7: [String] = [
        """
        CREATE TABLE moment (
          ownerScope TEXT NOT NULL,
          id TEXT NOT NULL,
          enclosureUrl TEXT NOT NULL,
          rssFeedUrl TEXT,
          episodeTitle TEXT NOT NULL,
          showTitle TEXT NOT NULL,
          artworkUrl TEXT,
          startMilliseconds INTEGER NOT NULL,
          endMilliseconds INTEGER NOT NULL,
          quoteText TEXT NOT NULL,
          translationText TEXT,
          note TEXT,
          source TEXT NOT NULL,
          createdAt INTEGER NOT NULL,
          updatedAt INTEGER NOT NULL,
          deletedAt INTEGER,
          localRevision INTEGER NOT NULL DEFAULT 1,
          dirty INTEGER NOT NULL DEFAULT 1,
          syncRejected INTEGER NOT NULL DEFAULT 0,
          syncedAt INTEGER,
          PRIMARY KEY (ownerScope, id)
        )
        """,
        """
        CREATE INDEX moment_owner_enclosure_deleted_idx
        ON moment (ownerScope, enclosureUrl, deletedAt)
        """,
        """
        CREATE INDEX moment_owner_pending_idx
        ON moment (ownerScope, dirty, syncRejected, id)
        """,
        """
        CREATE TABLE syncState (
          key TEXT PRIMARY KEY,
          value TEXT NOT NULL
        )
        """,
    ]

    static let listeningTablesV8: [String] = [
        """
        CREATE TABLE listeningSession (
          ownerScope TEXT NOT NULL,
          id TEXT NOT NULL,
          state TEXT NOT NULL,
          clearGeneration INTEGER NOT NULL DEFAULT 0,
          deviceId TEXT NOT NULL,
          enclosureUrl TEXT NOT NULL,
          episodeKey TEXT NOT NULL,
          rssFeedUrl TEXT,
          showTitle TEXT NOT NULL,
          episodeTitle TEXT NOT NULL,
          artworkUrl TEXT,
          startedAtMs INTEGER NOT NULL,
          endedAtMs INTEGER NOT NULL,
          timezoneOffsetMinutes INTEGER NOT NULL,
          localDay TEXT NOT NULL,
          localHour INTEGER NOT NULL,
          audibleSeconds INTEGER NOT NULL,
          playbackRate REAL NOT NULL,
          startPositionSeconds INTEGER NOT NULL,
          endPositionSeconds INTEGER NOT NULL,
          episodeDurationSeconds INTEGER,
          completed INTEGER NOT NULL DEFAULT 0,
          createdAtMs INTEGER NOT NULL,
          syncRejected INTEGER NOT NULL DEFAULT 0,
          syncedAtMs INTEGER,
          PRIMARY KEY (ownerScope, id)
        )
        """,
        """
        CREATE INDEX listeningSession_owner_state_day_idx
        ON listeningSession (ownerScope, state, localDay)
        """,
        """
        CREATE INDEX listeningSession_owner_pending_idx
        ON listeningSession (ownerScope, state, syncedAtMs, syncRejected, id)
        """,
    ]

    static func tables(forVersion version: Int) -> [String] {
        var tables = baseV5Tables
        if version >= 6 {
            tables.removeAll { $0.contains("CREATE TABLE subtitle (") }
            tables.append(subtitleV6Table)
        }
        if version >= 7 {
            tables.append(contentsOf: momentTablesV7)
        }
        if version >= 8 {
            tables.append(contentsOf: listeningTablesV8)
        }
        return tables
    }

    static func createDatabase(at url: URL, version: Int) throws {
        let queue = try DatabaseQueue(path: url.path)
        defer { try? queue.close() }
        try queue.write { db in
            for sql in tables(forVersion: version) {
                try db.execute(sql: sql)
            }
            try seedRows(db, version: version)
            try db.execute(sql: "PRAGMA user_version = \(version)")
        }
    }

    static func seedRows(_ db: Database, version: Int) throws {
        try db.execute(sql: """
            INSERT INTO feedEpisode
              (id, title, description, duration, enclosureUrl, pubDate, imageUrl, channelTitle, rssFeedUrl)
            VALUES
              (1, 'Old Title', 'Old Desc', 120000, 'https://old.example/ep.mp3',
               1700000000000, 'https://old.example/img.jpg', 'Old Show',
               'https://old.example/feed.xml')
            """)
        try db.execute(sql: """
            INSERT INTO subscription
              (id, rssFeedUrl, title, description, imageUrl, link, categories, author, email, lastUpdated)
            VALUES
              (1, 'https://old.example/feed.xml', 'Old Show', 'Feed desc',
               'https://old.example/img.jpg', 'https://old.example', 'News,Tech',
               'Author', 'author@example.test', 1700000000000)
            """)
        try db.execute(sql: """
            INSERT INTO playlistEpisode
              (id, title, description, duration, enclosureUrl, pubDate, imageUrl,
               channelTitle, rssFeedUrl, playlistId, position, playedDuration)
            VALUES
              (1, 'Queue Ep', 'Queue Desc', 60000, 'https://old.example/q.mp3',
               1699999999000, 'https://old.example/q.jpg', 'Old Show',
               'https://old.example/feed.xml', 1, 10.5, 42000)
            """)
        try db.execute(sql: """
            INSERT INTO historyEpisode
              (id, title, description, duration, enclosureUrl, pubDate, imageUrl,
               channelTitle, rssFeedUrl, lastPlayedAt)
            VALUES
              (1, 'Hist Ep', 'Hist Desc', 70000, 'https://old.example/h.mp3',
               1699999998000, 'https://old.example/h.jpg', 'Old Show',
               'https://old.example/feed.xml', 1700000001000)
            """)
        if version >= 7 {
            try db.execute(sql: """
                INSERT INTO syncState (key, value) VALUES ('keep', 'me')
                """)
            try db.execute(sql: """
                INSERT INTO moment
                  (ownerScope, id, enclosureUrl, rssFeedUrl, episodeTitle, showTitle, artworkUrl,
                   startMilliseconds, endMilliseconds, quoteText, translationText, note, source,
                   createdAt, updatedAt, deletedAt, localRevision, dirty, syncRejected, syncedAt)
                VALUES
                  ('uid-old', '11111111-1111-4111-8111-111111111111',
                   'https://old.example/ep.mp3', 'https://old.example/feed.xml',
                   'Old Title', 'Old Show', 'https://old.example/img.jpg',
                   5000, 12000, 'Old quote', 'Old translation', 'Old note', 'player',
                   1700000002000, 1700000003000, NULL, 2, 1, 0, NULL)
                """)
        }
        if version >= 8 {
            try db.execute(sql: """
                INSERT INTO listeningSession
                  (ownerScope, id, state, clearGeneration, deviceId, enclosureUrl, episodeKey,
                   rssFeedUrl, showTitle, episodeTitle, artworkUrl, startedAtMs, endedAtMs,
                   timezoneOffsetMinutes, localDay, localHour, audibleSeconds, playbackRate,
                   startPositionSeconds, endPositionSeconds, episodeDurationSeconds, completed,
                   createdAtMs, syncRejected, syncedAtMs)
                VALUES
                  ('uid-old', '22222222-2222-4222-8222-222222222222', 'finalized', 1,
                   '33333333-3333-4333-8333-333333333333',
                   'https://old.example/ep.mp3', 'episode-key',
                   'https://old.example/feed.xml', 'Old Show', 'Old Title',
                   'https://old.example/img.jpg', 1700000004000, 1700000094000,
                   480, '2023-11-14', 22, 90, 1.25, 5, 95, 120, 0,
                   1700000004000, 0, NULL)
                """)
        }
    }

    static func snapshot(url: URL, version: Int) throws -> [String: [[String: String]]] {
        let queue = try DatabaseQueue(path: url.path)
        defer { try? queue.close() }
        return try queue.read { db in
            try snapshot(db: db, version: version)
        }
    }

    static func snapshot(database: AppDatabase, version: Int) async throws -> [String: [[String: String]]] {
        try await database.queue.read { db in
            try snapshot(db: db, version: version)
        }
    }

    private static func snapshot(db: Database, version: Int) throws -> [String: [[String: String]]] {
        var tables: [(name: String, columns: [String], orderBy: String)] = [
            (
                "feedEpisode",
                ["id", "title", "description", "duration", "enclosureUrl", "pubDate",
                 "imageUrl", "channelTitle", "rssFeedUrl"],
                "id"
            ),
            (
                "subscription",
                ["id", "rssFeedUrl", "title", "description", "imageUrl", "link",
                 "categories", "author", "email", "lastUpdated"],
                "id"
            ),
            (
                "playlistEpisode",
                ["id", "title", "description", "duration", "enclosureUrl", "pubDate",
                 "imageUrl", "channelTitle", "rssFeedUrl", "playlistId", "position",
                 "playedDuration"],
                "id"
            ),
            (
                "historyEpisode",
                ["id", "title", "description", "duration", "enclosureUrl", "pubDate",
                 "imageUrl", "channelTitle", "rssFeedUrl", "lastPlayedAt"],
                "id"
            ),
        ]
        if version >= 7 {
            tables.append((
                "moment",
                ["ownerScope", "id", "enclosureUrl", "rssFeedUrl", "episodeTitle",
                 "showTitle", "artworkUrl", "startMilliseconds", "endMilliseconds",
                 "quoteText", "translationText", "note", "source", "createdAt",
                 "updatedAt", "deletedAt", "localRevision", "dirty", "syncRejected",
                 "syncedAt"],
                "ownerScope, id"
            ))
        }
        if version >= 8 {
            tables.append((
                "listeningSession",
                ["ownerScope", "id", "state", "clearGeneration", "deviceId", "enclosureUrl",
                 "episodeKey", "rssFeedUrl", "showTitle", "episodeTitle", "artworkUrl",
                 "startedAtMs", "endedAtMs", "timezoneOffsetMinutes", "localDay", "localHour",
                 "audibleSeconds", "playbackRate", "startPositionSeconds",
                 "endPositionSeconds", "episodeDurationSeconds", "completed",
                 "createdAtMs", "syncRejected", "syncedAtMs"],
                "ownerScope, id"
            ))
        }
        var result: [String: [[String: String]]] = [:]
        for table in tables {
            let columns = table.columns.joined(separator: ", ")
            result[table.name] = try G15.canonicalRowsFromSQL(
                db,
                sql: "SELECT \(columns) FROM \(table.name) ORDER BY \(table.orderBy)"
            )
        }
        return result
    }
}
