import Foundation
import GRDB
import Testing
@testable import AnycastKit

/// L0 data-compatibility matrix (docs/migration/05 §2.1–§2.3) against the
/// M0 fixture buckets, golden-compared via G15.
@Suite(.serialized)
struct L0DatabaseTests {

    private func sandboxURL(_ bucket: String) throws -> URL {
        let relativePath = (bucket.hasPrefix("moments/") || bucket.hasPrefix("listening/"))
            ? bucket : "db/\(bucket)"
        return try RepoAssets.sandboxedCopy(ofFixtureDirectory: relativePath)
    }

    private func openSandbox(_ bucket: String) async throws -> (AppDatabase, URL) {
        let sandbox = try sandboxURL(bucket)
        let database = try await AppDatabase.openAt(sandbox.appendingPathComponent("anycast.db"))
        return (database, sandbox)
    }

    // MARK: - §2.1 read matrix

    @Test("Buckets open at v4 and match their G15 golden dump row-for-row")
    func goldenDumpParity() async throws {
        let buckets = ["db_light", "db_heavy", "db_dirty", "db_user", "db_device", "db_edge_subs", "db_crashed"]
        for bucket in buckets {
            let (database, sandbox) = try await openSandbox(bucket)
            defer { SandboxCleanup.remove(sandbox, closing: [database.queue]) }

            let version = try await database.queue.read { db in
                try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
            }
            #expect(version == Schema.version, "\(bucket): user_version")

            // Migration-added columns (v5 lastPlayedAt; v6 subtitle V2
            // metadata) are not part of the frozen v4 golden dumps.
            let comparison = try await G15.compare(
                database: database, goldenBucket: bucket, sandbox: sandbox,
                ignoringColumns: ["lastPlayedAt", "engine", "granularity", "payloadVersion", "wordPayloadPath", "guid"]
            )
            if !comparison.mismatches.isEmpty {
                Issue.record("\(bucket): \(comparison.mismatches.joined(separator: "; ").prefix(3000))")
            }
            #expect(comparison.mismatches.isEmpty)
        }
    }

    @Test("Read orderings: playlist position ASC, feed pubDate DESC, history lastPlayedAt DESC, subscription title ASC (BINARY)")
    func readOrderings() async throws {
        let (database, sandbox) = try await openSandbox("db_heavy")
        defer { SandboxCleanup.remove(sandbox, closing: [database.queue]) }

        let playlists = try await database.playlistRepository().listPlaylists()
        let playlistPositions = playlists.compactMap(\.position)
        #expect(playlistPositions == playlistPositions.sorted(), "playlist position ASC")

        let queue = try await database.playlistRepository().listEpisodes(playlistId: 1)
        let positions = queue.compactMap(\.position)
        #expect(positions == positions.sorted(), "queue position ASC")

        let feed = try await database.feedRepository().listAll()
        let feedDates = feed.compactMap(\.pubDate)
        #expect(feedDates == feedDates.sorted(by: >), "feed pubDate DESC")

        let history = try await database.historyRepository().listAll()
        let playedAt = history.map { $0.lastPlayedAt ?? Int64.min }
        #expect(playedAt == playedAt.sorted(by: >), "history lastPlayedAt DESC")
        // Released fixtures predate the column. The v5 migration leaves it
        // NULL (unknown play time); the id tie-break keeps the old order.
        #expect(history.allSatisfy { $0.lastPlayedAt == nil }, "migrated lastPlayedAt stays NULL")
        let historyIds = history.compactMap(\.id)
        #expect(historyIds == historyIds.sorted(by: >), "NULL rows keep id DESC")

        // SQLite BINARY collation is byte order — compare against the
        // database's own ordering, never a localized Swift sort.
        let (swiftTitles, expectedTitles) = try await database.queue.read { db in
            let expected = try String.fetchAll(db, sql: "SELECT title FROM subscription ORDER BY title ASC")
            let actual = try String.fetchAll(db, sql: "SELECT title FROM subscription")
            return (actual, expected)
        }
        #expect(swiftTitles == expectedTitles)
    }

    @Test("Settings decode: CSV/enums/units per G9 caliber (db defaults)")
    func settingsDecode() async throws {
        let (database, sandbox) = try await openSandbox("db_light")
        defer { SandboxCleanup.remove(sandbox, closing: [database.queue]) }
        let settings = try await database.settingsRepository().load()
        #expect(settings.autoRefreshInterval == 300)
        #expect(settings.speed == 1.0)
        #expect(!settings.darkMode && !settings.skipSilence)
        #expect(settings.autoSleepTimer == "0,0,0")
        let decodedTimer = SettingsCodec.decodeAutoSleepTimer(settings.autoSleepTimer)
        #expect(decodedTimer?.startHour == 0 && decodedTimer?.endHour == 0 && decodedTimer?.minsIndex == 0)
        #expect(settings.maxCacheCount == 10)
        #expect(settings.maxFeedEpisodes == 100 && settings.maxHistoryEpisodes == 100)
        #expect(settings.continuousPlaying)
    }

    @Test("cache audio variants: emptied cache dir tolerated, missing meta DB tolerated, orphan rows ignored")
    func tmpAndMetaVariants() async throws {
        let fileManager = FileManager.default

        // (a) full bucket: meta DB opens and maps URLs (real-device layout:
        // Library/Caches/anycast_episode/, 01 §4.1 2026-09-23 correction).
        let full = try sandboxURL("db_light")
        let fullMeta = await CacheMetaDatabase.open(
            at: full.appendingPathComponent("Library/Application Support/anycast_episode.db")
        )
        defer { SandboxCleanup.remove(full, closing: [fullMeta.queue]) }
        #expect(fullMeta.isAvailable, "meta DB opens")
        let rows = await fullMeta.allRows()
        #expect(!rows.isEmpty)
        if let url = rows.first?.url {
            let mapped = await fullMeta.entry(forURL: url)
            #expect(mapped != nil, "url-keyed lookup resolves (key column = the URL itself)")
        }

        // (b) cache dir emptied, meta DB kept → open tolerates; mapping still
        // readable (missing FILES are playback-time misses, never errors).
        let emptied = try sandboxURL("db_light")
        let tmpDir = emptied.appendingPathComponent("Library/Caches/anycast_episode")
        if fileManager.fileExists(atPath: tmpDir.path) {
            for file in try fileManager.contentsOfDirectory(atPath: tmpDir.path) {
                try fileManager.removeItem(at: tmpDir.appendingPathComponent(file))
            }
        }
        let emptiedDB = try await AppDatabase.openAt(emptied.appendingPathComponent("anycast.db"))
        _ = try await emptiedDB.settingsRepository().load()
        let emptiedMeta = await CacheMetaDatabase.open(
            at: emptied.appendingPathComponent("Library/Application Support/anycast_episode.db")
        )
        defer { SandboxCleanup.remove(emptied, closing: [emptiedDB.queue, emptiedMeta.queue]) }
        #expect(emptiedMeta.isAvailable, "meta DB still readable with empty tmp")

        // (c) meta DB removed, tmp files kept → tolerant open, no mapping.
        let metaless = try sandboxURL("db_light")
        let metaURL = metaless.appendingPathComponent("Library/Application Support/anycast_episode.db")
        if fileManager.fileExists(atPath: metaURL.path) {
            try fileManager.removeItem(at: metaURL)
        }
        let metalessDB = try await AppDatabase.openAt(metaless.appendingPathComponent("anycast.db"))
        defer { SandboxCleanup.remove(metaless, closing: [metalessDB.queue]) }
        _ = try await metalessDB.settingsRepository().load()
        let missingMeta = await CacheMetaDatabase.open(at: metaURL)
        #expect(!missingMeta.isAvailable, "missing meta DB → unavailable, not an error")
    }

    @Test("db_v3 upgrades to latest: continuousPlaying default 1, history backfill, everything else untouched")
    func v3Upgrade() async throws {
        let sandbox = try sandboxURL("db_v3")
        let database = try await AppDatabase.openAt(sandbox.appendingPathComponent("anycast.db"))
        defer { SandboxCleanup.remove(sandbox, closing: [database.queue]) }

        let version = try await database.queue.read { db in
            try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
        }
        #expect(version == Schema.version)

        let settings = try await database.settingsRepository().load()
        #expect(settings.continuousPlaying)

        // The v3 golden is the PRE-migration dump: everything except the
        // migration-added columns must be untouched (05 §2.1).
        let comparison = try await G15.compare(
            database: database, goldenBucket: "db_v3", sandbox: sandbox,
            ignoringColumns: ["continuousPlaying", "lastPlayedAt", "engine", "granularity", "payloadVersion", "wordPayloadPath", "guid"]
        )
        #expect(comparison.mismatches.isEmpty)
    }

    /// Ported from the retired Dart `test/compatibility/` suite (removed
    /// with the Flutter app): upgraded databases must land on EXACTLY the
    /// schema a fresh install builds — every table, every column (type,
    /// NOT NULL, default, primary key) and every unique/index column set.
    /// The row-level golden parity above proves the data; this proves the
    /// shape, so an upgrade path that skips an index or drifts a column
    /// default cannot hide behind matching rows.
    @Test("Upgraded buckets share the exact schema of a fresh install (columns, defaults, indexes)")
    func upgradedSchemaParity() async throws {
        // Fresh reference built by the current creators + seeds.
        let freshDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("anycast-fresh-parity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: freshDirectory, withIntermediateDirectories: true)
        let fresh = try await AppDatabase.openAt(
            freshDirectory.appendingPathComponent("anycast.db"), localeIdentifier: "en_US"
        )
        defer { SandboxCleanup.remove(freshDirectory, closing: [fresh.queue]) }
        let freshSnapshot = try await schemaSnapshot(fresh)

        // Every released schema users can still carry: v3 (early 1.0.0,
        // before build 26), v4 (1.0.0+26 through 1.2.1+38), v5
        // (rc-2.0.0+45) and v6 (the pre-v7 transcript metadata shape).
        for bucket in ["db_v3", "db_light", "moments/v5_rc45", "moments/v6"] {
            let (database, sandbox) = try await openSandbox(bucket)
            defer { SandboxCleanup.remove(sandbox, closing: [database.queue]) }
            let snapshot = try await schemaSnapshot(database)
            if snapshot != freshSnapshot {
                let differingTables = Set(snapshot.keys).symmetricDifference(freshSnapshot.keys)
                    .sorted()
                var detail = differingTables.map { "table presence: \($0)" }
                for table in Set(snapshot.keys).intersection(freshSnapshot.keys).sorted() {
                    if snapshot[table] != freshSnapshot[table] {
                        detail.append("\(table):\n  upgraded: \(snapshot[table] ?? "")\n  fresh:    \(freshSnapshot[table] ?? "")")
                    }
                }
                Issue.record("\(bucket): schema differs from a fresh install —\n\(detail.joined(separator: "\n"))")
            }
            #expect(snapshot == freshSnapshot, "\(bucket) must match a fresh install's schema")

            // Seed parity: default playlist, player pointer, and settings row
            // must equal the fresh install's defaults too.
            let upgradedPlaylists = try await database.playlistRepository().listPlaylists()
            let freshPlaylists = try await fresh.playlistRepository().listPlaylists()
            #expect(upgradedPlaylists == freshPlaylists, "\(bucket): default playlist seed parity")
            let upgradedPointer = try await database.playerRepository().loadPointer()
            let freshPointer = try await fresh.playerRepository().loadPointer()
            #expect(upgradedPointer == freshPointer, "\(bucket): player seed parity")
            let upgradedSettings = try await database.settingsRepository().load()
            let freshSettings = try await fresh.settingsRepository().load()
            #expect(upgradedSettings == freshSettings, "\(bucket): settings seed parity")
        }
    }

    @Test("Direct v5 (rc-2.0.0+45) and v6 fixtures upgrade to v7 preserving unrelated rows")
    func v5AndV6DirectUpgradePreservesRows() async throws {
        for bucket in ["moments/v5_rc45", "moments/v6"] {
            let (database, sandbox) = try await openSandbox(bucket)
            defer { SandboxCleanup.remove(sandbox, closing: [database.queue]) }

            let version = try await database.queue.read { db in
                try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
            }
            #expect(version == Schema.version, "\(bucket): migrated to latest")

            let subscriptions = try await database.subscriptionRepository().listAll()
            #expect(subscriptions.count == 1, "\(bucket): subscription row preserved")
            #expect(subscriptions.first?.title == (bucket.hasSuffix("v6") ? "V6 Show" : "RC45 Show"))

            let queue = try await database.playlistRepository().listEpisodes(playlistId: 1)
            #expect(queue.count == 1, "\(bucket): queue row preserved")
            #expect(queue.first?.playedDuration == (bucket.hasSuffix("v6") ? 9000 : 12000))

            let history = try await database.historyRepository().listAll()
            #expect(history.count == 1, "\(bucket): history row preserved")
            #expect(history.first?.lastPlayedAt == (bucket.hasSuffix("v6") ? 1_700_000_001_600 : 1_700_000_000_600))

            let enclosure = bucket.hasSuffix("v6")
                ? "https://example.test/v6-ep.mp3"
                : "https://example.test/rc45-ep.mp3"
            let subtitle = try await database.subtitleRepository().get(byEnclosureURL: enclosure)
            #expect(subtitle != nil, "\(bucket): subtitle row preserved")
            if bucket.hasSuffix("v6") {
                #expect(subtitle?.engine == "engine-v2")
                #expect(subtitle?.granularity == "line")
            } else {
                #expect(subtitle?.engine == nil)
                #expect(subtitle?.granularity == nil)
                #expect(subtitle?.payloadVersion == 1)
            }
            #expect(try await database.translationRepository().get(byEnclosureURL: enclosure, language: "zh") != nil)

            // v7 tables and both indexes are present and empty after a direct upgrade.
            let shape = try await database.queue.read { db in
                (
                    try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM moment") ?? -1,
                    try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM syncState") ?? -1,
                    try String.fetchAll(
                        db,
                        sql: "SELECT name FROM sqlite_master WHERE type = 'index' AND name IN ('moment_owner_enclosure_deleted_idx', 'moment_owner_pending_idx') ORDER BY name"
                    )
                )
            }
            #expect(shape.0 == 0 && shape.1 == 0)
            #expect(shape.2 == ["moment_owner_enclosure_deleted_idx", "moment_owner_pending_idx"])

            // Reopen is idempotent: no re-migration, rows unchanged.
            let url = sandbox.appendingPathComponent("anycast.db")
            try database.queue.close()
            let reopened = try await AppDatabase.openAt(url, localeIdentifier: "en_US")
            let reopenedHistory = try await reopened.historyRepository().listAll()
            #expect(reopenedHistory.map(\.enclosureUrl) == history.map(\.enclosureUrl))
            let reopenedVersion = try await reopened.queue.read { db in
                try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
            }
            #expect(reopenedVersion == Schema.version)
            try reopened.queue.close()
        }
    }

    @Test("Every frozen bucket and independent v5/v6/v7 listening fixture upgrades directly to the latest schema with exact parity")
    func listeningV9UpgradeParity() async throws {
        let freshDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("anycast-fresh-latest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: freshDirectory, withIntermediateDirectories: true)
        let fresh = try await AppDatabase.openAt(
            freshDirectory.appendingPathComponent("anycast.db"), localeIdentifier: "en_US"
        )
        defer { SandboxCleanup.remove(freshDirectory, closing: [fresh.queue]) }
        let freshSnapshot = try await schemaSnapshot(fresh)

        let buckets = [
            "db_v3", "db_light", "db_heavy", "db_dirty", "db_user",
            "db_device", "db_edge_subs", "db_crashed",
            "moments/v5_rc45", "moments/v6",
            "listening/v5_rc45", "listening/v6", "listening/v7_populated",
        ]
        for bucket in buckets {
            let (database, sandbox) = try await openSandbox(bucket)
            defer { SandboxCleanup.remove(sandbox, closing: [database.queue]) }
            let version = try await database.queue.read { db in
                try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
            }
            #expect(version == Schema.version, "\(bucket): upgraded to latest")
            let snapshot = try await schemaSnapshot(database)
            if snapshot != freshSnapshot {
                Issue.record("\(bucket): schema differs from fresh install")
            }
            #expect(snapshot == freshSnapshot, "\(bucket): table/index/column parity")

            let listeningShape = try await database.queue.read { db -> (Bool, [String], Int) in
                let indexes = try String.fetchAll(
                    db,
                    sql: """
                    SELECT name FROM sqlite_master
                    WHERE type = 'index' AND tbl_name = 'listeningSession'
                      AND name IN ('listeningSession_owner_state_day_idx', 'listeningSession_owner_pending_idx')
                    ORDER BY name
                    """
                )
                let columns = try String.fetchAll(
                    db, sql: "SELECT name FROM pragma_table_info('listeningSession') ORDER BY cid"
                )
                let count = try Int.fetchOne(
                    db, sql: "SELECT COUNT(*) FROM listeningSession"
                ) ?? -1
                return (columns.contains("timezoneOffsetMinutes") && columns.contains("syncedAtMs"),
                        indexes, count)
            }
            #expect(listeningShape.0, "\(bucket): listeningSession columns created")
            #expect(listeningShape.1 == [
                "listeningSession_owner_pending_idx",
                "listeningSession_owner_state_day_idx",
            ], "\(bucket): both listening indexes created")
            #expect(listeningShape.2 == 0, "\(bucket): direct upgrade starts with no listening rows")
        }
    }

    @Test("Populated v7 fixture preserves Moments, syncState and playback rows across v8/v9/v10 migration and reopens idempotently")
    func populatedV7PreservationAndListeningReadWrite() async throws {
        let sandbox = try sandboxURL("listening/v7_populated")
        let url = sandbox.appendingPathComponent("anycast.db")
        let initialVersion = try await {
            let queue = try DatabaseQueue(path: url.path)
            defer { try? queue.close() }
            return try await queue.read { db in
                try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
            }
        }()
        #expect(initialVersion == 7)

        let database = try await AppDatabase.openAt(url, localeIdentifier: "en_US")
        defer { SandboxCleanup.remove(sandbox, closing: [database.queue]) }

        let version = try await database.queue.read { db in
            try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
        }
        #expect(version == Schema.version)

        // Moments: active dirty owner row, owner tombstone, signed-out row.
        let active = try await database.momentRepository().listActive(ownerScope: "uid-existing")
        #expect(active.count == 1)
        #expect(active.first?.id == "11111111-1111-4111-8111-111111111111")
        #expect(active.first?.quoteText == "dirty owner moment")
        #expect(active.first?.note == "note text")
        #expect(active.first?.localRevision == 3)
        #expect(active.first?.dirty == 1)
        #expect(active.first?.syncedAt == nil)

        let tombstone = try #require(try await database.momentRepository().fetch(
            ownerScope: "uid-existing", id: "22222222-2222-4222-8222-222222222222"
        ))
        #expect(tombstone.deletedAt == 1_710_000_050_000)
        #expect(tombstone.dirty == 1)
        #expect(tombstone.source == "summary_quote")

        let anonymous = try #require(try await database.momentRepository().fetch(
            ownerScope: "", id: "33333333-3333-4333-8333-333333333333"
        ))
        #expect(anonymous.quoteText == "anonymous local moment")
        #expect(anonymous.note == "keep")
        #expect(try await database.momentRepository().countRows(ownerScope: "uid-existing") == 2)
        #expect(try await database.momentRepository().countRows(ownerScope: "") == 1)

        // syncState preserved verbatim.
        let sync = database.listeningSessionRepository()
        #expect(try await sync.syncStateValue(forKey: "moments_cursor:uid-existing") == "42")
        #expect(try await sync.syncStateValue(forKey: "moment_local_mutation_seq:uid-existing") == "7")
        #expect(try await sync.syncStateValue(forKey: "preserved_flag") == "keep-me")

        // Playback tables preserved.
        let subscriptions = try await database.subscriptionRepository().listAll()
        #expect(subscriptions.map(\.title) == ["Listening V7 Show"])
        let queue = try await database.playlistRepository().listEpisodes(playlistId: 1)
        #expect(queue.count == 1)
        #expect(queue.first?.playedDuration == 17_000)
        #expect(queue.first?.enclosureUrl == "https://listening.example.test/v7-episode.mp3")
        let history = try await database.historyRepository().listAll()
        #expect(history.count == 1)
        #expect(history.first?.lastPlayedAt == 1_710_000_007_600)
        let subtitle = try await database.subtitleRepository().get(
            byEnclosureURL: "https://listening.example.test/v7-episode.mp3"
        )
        #expect(subtitle?.engine == "engine-v3")
        #expect(subtitle?.granularity == "line")
        let settings = try await database.settingsRepository().load()
        #expect(settings.darkMode && settings.speed == 1.5 && settings.maxCacheCount == 20)
        #expect(settings.maxFeedEpisodes == 150 && settings.maxHistoryEpisodes == 50)
        #expect(try await database.playerRepository().loadPointer()?.currentPlaylistId == 1)

        // New listening row writes/reads post-upgrade.
        let id = UUID().uuidString.lowercased()
        let startMs: Int64 = 1_771_000_000_000
        let row = ListeningSessionRow(
            ownerScope: "uid-existing",
            id: id,
            state: .finalized,
            clearGeneration: 2,
            deviceId: "44444444-4444-4444-8444-444444444444",
            enclosureUrl: "https://listening.example.test/v8-episode.mp3",
            rssFeedUrl: "https://listening.example.test/v8-feed.xml",
            showTitle: "V8 Show",
            episodeTitle: "V8 Episode",
            artworkUrl: nil,
            startedAtMs: startMs,
            endedAtMs: startMs + 90_000,
            timezoneOffsetMinutes: 480,
            audibleSeconds: 90,
            playbackRate: 1.25,
            startPositionSeconds: 10,
            endPositionSeconds: 100,
            episodeDurationSeconds: 600,
            completed: 1,
            createdAtMs: startMs
        )
        try await sync.insertOrReplace(row)
        let fetched = try #require(try await sync.fetch(ownerScope: "uid-existing", id: id))
        #expect(fetched == row)
        #expect(fetched.localDay == ListeningSessionRow.localProjection(
            startedAtMs: startMs, timezoneOffsetMinutes: 480
        ).localDay)
        #expect(fetched.state == "finalized")

        // Idempotent reopen keeps rows and schema.version.
        try database.queue.close()
        let reopened = try await AppDatabase.openAt(url, localeIdentifier: "en_US")
        defer { SandboxCleanup.remove(sandbox, closing: [reopened.queue]) }
        let reopenedVersion = try await reopened.queue.read { db in
            try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
        }
        #expect(reopenedVersion == Schema.version)
        let reopenedRow = try #require(try await reopened.listeningSessionRepository().fetch(
            ownerScope: "uid-existing", id: id
        ))
        #expect(reopenedRow == row)
        #expect(try await reopened.momentRepository().countRows(ownerScope: "uid-existing") == 2)
    }

    @Test("Forced v8 migration failure rolls back atomically without partial tables or version stamp")
    func forcedV8FailureRollsBack() async throws {
        // From v7: conflicting listeningSession shape makes v8 index creation fail.
        do {
            let sandbox = try sandboxURL("listening/v7_populated")
            let url = sandbox.appendingPathComponent("anycast.db")
            let setup = try DatabaseQueue(path: url.path)
            try await setup.write { db in
                try db.execute(sql: "CREATE TABLE listeningSession (id TEXT PRIMARY KEY)")
                try db.execute(sql: "INSERT INTO listeningSession (id) VALUES ('sentinel')")
            }
            try setup.close()

            await #expect(throws: (any Error).self) {
                _ = try await AppDatabase.openAt(url, localeIdentifier: "en_US")
            }

            let check = try DatabaseQueue(path: url.path)
            let state = try await check.read { db -> (Int, [String], Int, String?, String?) in
                let version = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
                let listeningIndexes = try String.fetchAll(
                    db,
                    sql: """
                    SELECT name FROM sqlite_master
                    WHERE type = 'index' AND tbl_name = 'listeningSession'
                      AND name NOT LIKE 'sqlite_%'
                    """
                )
                let momentCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM moment") ?? -1
                let cursor = try String.fetchOne(
                    db, sql: "SELECT value FROM syncState WHERE key = 'moments_cursor:uid-existing'"
                )
                let title = try String.fetchOne(
                    db, sql: "SELECT title FROM subscription WHERE id = 23"
                )
                return (version, listeningIndexes, momentCount, cursor, title)
            }
            try check.close()
            #expect(state.0 == 7, "version stays at 7 after failed v8")
            #expect(state.1.isEmpty, "no listening indexes partially created")
            #expect(state.2 == 3, "all v7 moments untouched")
            #expect(state.3 == "42", "syncState untouched")
            #expect(state.4 == "Listening V7 Show")
            let files = try FileManager.default.contentsOfDirectory(atPath: sandbox.path)
            #expect(!files.contains { $0.contains("corrupt") }, "not quarantined")
            SandboxCleanup.remove(sandbox, closing: [])
        }

        // From v6: v7 and v8 both roll back (no moment/syncState/listening tables).
        do {
            let sandbox = try sandboxURL("listening/v6")
            let url = sandbox.appendingPathComponent("anycast.db")
            let setup = try DatabaseQueue(path: url.path)
            try await setup.write { db in
                try db.execute(sql: "CREATE TABLE listeningSession (id TEXT PRIMARY KEY)")
            }
            try setup.close()

            await #expect(throws: (any Error).self) {
                _ = try await AppDatabase.openAt(url, localeIdentifier: "en_US")
            }
            let check = try DatabaseQueue(path: url.path)
            let state = try await check.read { db -> (Int, [String], Bool) in
                let version = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
                let tables = try String.fetchAll(
                    db,
                    sql: "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%' ORDER BY name"
                )
                let subtitleColumns = try String.fetchAll(
                    db, sql: "SELECT name FROM pragma_table_info('subtitle') ORDER BY cid"
                )
                return (version, tables, subtitleColumns.contains("engine"))
            }
            try check.close()
            #expect(state.0 == 6, "v6 version preserved when v7+v8 transaction fails")
            #expect(!state.1.contains("moment"), "v7 moment table rolled back with v8 failure")
            #expect(!state.1.contains("syncState"), "v7 syncState rolled back with v8 failure")
            #expect(state.2, "pre-existing v6 subtitle columns remain")
            SandboxCleanup.remove(sandbox, closing: [])
        }
    }

    @Test("A forced migration failure at v7 rolls back the whole upgrade and keeps the old file untouched")
    func migration7ForcedFailureRollsBack() async throws {
        let sandbox = try sandboxURL("moments/v5_rc45")
        let url = sandbox.appendingPathComponent("anycast.db")

        // Conflict with the v7 `moment` table so creating its index fails
        // after the v5 -> v6 ALTERs have already run in the same transaction.
        let setup = try DatabaseQueue(path: url.path)
        try await setup.write { db in
            try db.execute(sql: "CREATE TABLE moment (id TEXT PRIMARY KEY)")
            try db.execute(sql: "INSERT INTO moment (id) VALUES ('sentinel')")
        }
        try setup.close()

        await #expect(throws: (any Error).self) {
            _ = try await AppDatabase.openAt(url, localeIdentifier: "en_US")
        }

        let check = try DatabaseQueue(path: url.path)
        defer { try? check.close() }
        let state = try await check.read { db -> (Int, [String], [String], Bool, String?) in
            let version = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
            let subtitleColumns = try String.fetchAll(
                db, sql: "SELECT name FROM pragma_table_info('subtitle') ORDER BY cid"
            )
            let tables = try String.fetchAll(
                db, sql: "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name"
            )
            let sentinel = try Bool.fetchOne(
                db, sql: "SELECT EXISTS(SELECT 1 FROM moment WHERE id = 'sentinel')"
            ) ?? false
            let subscriptionTitle = try String.fetchOne(
                db, sql: "SELECT title FROM subscription WHERE id = 7"
            )
            return (version, subtitleColumns, tables, sentinel, subscriptionTitle)
        }
        #expect(state.0 == 5, "version stays at 5 after rollback")
        #expect(!state.1.contains("engine"), "v6 subtitle columns rolled back with v7")
        #expect(!state.1.contains("granularity"))
        #expect(!state.2.contains("syncState"), "v7 tables are not partially created")
        #expect(state.3, "pre-existing row is untouched")
        #expect(state.4 == "RC45 Show", "unrelated rows survive")
        let siblings = try FileManager.default.contentsOfDirectory(atPath: sandbox.path)
        #expect(!siblings.contains { $0.contains("corrupt") }, "not quarantined or recreated")
    }

    /// sqlite_master shape as a comparable dictionary: per table, the
    /// ordered `table_info` columns and the index column sets (index NAMES
    /// are sqlite-internal sequence numbers, so compare semantics only —
    /// the same rule the Dart snapshot used).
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

    @Test("db_crashed: hot journal recovers cleanly, data matches golden")
    func crashedRecovery() async throws {
        let (database, sandbox) = try await openSandbox("db_crashed")
        defer { SandboxCleanup.remove(sandbox, closing: [database.queue]) }
        let comparison = try await G15.compare(
            database: database, goldenBucket: "db_crashed", sandbox: sandbox,
            ignoringColumns: ["lastPlayedAt", "engine", "granularity", "payloadVersion", "wordPayloadPath", "guid"]
        )
        #expect(comparison.mismatches.isEmpty)
    }

    @Test("db_corrupt ×3: quarantine + fresh rebuild + report, never a crash loop (K25)")
    func corruptQuarantine() async throws {
        for bucket in ["db_corrupt_notadb", "db_corrupt_truncated", "db_corrupt_partial"] {
            let sandbox = try sandboxURL(bucket)
            let url = sandbox.appendingPathComponent("anycast.db")

            let quarantines = QuarantineRecorder()
            let database = try await AppDatabase.openAt(url, onQuarantine: quarantines.handler)
            defer { SandboxCleanup.remove(sandbox, closing: [database.queue]) }

            #expect(quarantines.events.count == 1, "\(bucket): quarantined exactly once")
            #expect(FileManager.default.fileExists(atPath: url.path + ".corrupt"),
                    "\(bucket): original preserved as .corrupt")

            // Rebuilt store: latest schema + default rows.
            let version = try await database.queue.read { db in
                try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
            }
            #expect(version == Schema.version)
            let playlists = try await database.playlistRepository().listPlaylists()
            #expect(playlists.first?.title == "Default")
            let settings = try await database.settingsRepository().load()
            #expect(settings.autoRefreshInterval == 300)

            // Reopen is stable — no loop, no second quarantine.
            let secondRecorder = QuarantineRecorder()
            _ = try await AppDatabase.openAt(url, onQuarantine: secondRecorder.handler)
            #expect(secondRecorder.events.isEmpty, "\(bucket): healthy rebuilt database must not quarantine again")
        }
    }

    @Test("Fresh install: creators + default rows + locale-derived country/language")
    func freshInstallDefaults() async throws {
        func freshDatabase(locale: String) async throws -> (AppDatabase, URL) {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("anycast-fresh-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let database = try await AppDatabase.openAt(
                directory.appendingPathComponent("anycast.db"),
                localeIdentifier: locale
            )
            return (database, directory)
        }

        let (database, freshDirectory) = try await freshDatabase(locale: "zh-Hans-CN")
        defer { SandboxCleanup.remove(freshDirectory, closing: [database.queue]) }

        let playlists = try await database.playlistRepository().listPlaylists()
        #expect(playlists == [PlaylistRow(id: 1, title: "Default", position: 1)])

        let pointer = try await database.playerRepository().loadPointer()
        #expect(pointer?.currentPlaylistId == nil)

        let settings = try await database.settingsRepository().load()
        #expect(settings.countryCode == "CN")
        #expect(settings.targetLanguage == "zh")
        #expect(settings.darkMode == false)
        #expect(settings.speed == 1.0)
        #expect(settings.autoSleepTimer == "0,0,0")
        #expect(settings.maxCacheCount == 10)
        #expect(settings.autoRefreshInterval == 300)
        #expect(settings.maxFeedEpisodes == 100 && settings.maxHistoryEpisodes == 100)
        #expect(settings.continuousPlaying)

        // Dart-style underscore identifiers go through the same rule (G9).
        let (underscored, underscoredDirectory) = try await freshDatabase(locale: "zh_Hans_CN")
        defer { SandboxCleanup.remove(underscoredDirectory, closing: [underscored.queue]) }
        let settings2 = try await underscored.settingsRepository().load()
        #expect(settings2.countryCode == "CN" && settings2.targetLanguage == "zh")

        // No-separator fallback: en/US.
        let (bare, bareDirectory) = try await freshDatabase(locale: "en")
        defer { SandboxCleanup.remove(bareDirectory, closing: [bare.queue]) }
        let settings3 = try await bare.settingsRepository().load()
        #expect(settings3.countryCode == "US" && settings3.targetLanguage == "en")
    }

    @Test("Locale parsing rejects script subtags and fresh defaults normalize unsupported countries")
    func localeCountryCanonicalization() async throws {
        let parsedCases: [(identifier: String, language: String, country: String)] = [
            ("en_US", "en", "US"),
            ("zh_Hans_CN", "zh", "CN"),
            ("zh_CN", "zh", "CN"),
            ("fr_FR", "fr", "FR"),
            ("zh-Hans-CN", "zh", "CN"),
            ("zh-Hant", "zh", "US"),
            ("zh-Hans", "zh", "US"),
            ("zh-Hant-TW", "zh", "TW"),
            ("zh-Hant-HK", "zh", "HK"),
            ("en", "en", "US"),
            ("en_", "en", "US"),
        ]
        for entry in parsedCases {
            let parsed = Schema.localeComponents(fromLocaleIdentifier: entry.identifier)
            #expect(parsed.language == entry.language, "\(entry.identifier): language")
            #expect(parsed.country == entry.country, "\(entry.identifier): country")
        }

        #expect(AppSettings.defaults(localeIdentifier: "zh-Hant").countryCode == "US")
        #expect(AppSettings.defaults(localeIdentifier: "zh-Hant-TW").countryCode == "US")
        #expect(AppSettings.defaults(localeIdentifier: "zh-Hans-CN").countryCode == "CN")

        let fallbackCN = Schema.localeComponents(
            fromLocaleIdentifier: AppDatabase.defaultLocaleIdentifier(
                preferredLanguage: "zh-Hant", currentRegion: "CN"
            )
        )
        #expect(fallbackCN.language == "zh")
        #expect(fallbackCN.country == "CN")
        let fallbackTW = Schema.localeComponents(
            fromLocaleIdentifier: AppDatabase.defaultLocaleIdentifier(
                preferredLanguage: "zh-Hant", currentRegion: "TW"
            )
        )
        #expect(fallbackTW.language == "zh")
        #expect(fallbackTW.country == "US")
        let explicitRegion = Schema.localeComponents(
            fromLocaleIdentifier: AppDatabase.defaultLocaleIdentifier(
                preferredLanguage: "zh-Hant-CN", currentRegion: "TW"
            )
        )
        #expect(explicitRegion.language == "zh")
        #expect(explicitRegion.country == "CN")

        let freshCases: [(identifier: String, language: String, country: String)] = [
            ("zh-Hant", "zh", "US"),
            ("zh-Hans", "zh", "US"),
            ("zh-Hant-TW", "zh", "US"),
            ("zh-Hant-HK", "zh", "US"),
            ("zh-Hans-CN", "zh", "CN"),
            ("zh_Hans_CN", "zh", "CN"),
            ("en_US", "en", "US"),
            ("fr_FR", "fr", "FR"),
        ]
        var opened: [(URL, AppDatabase)] = []
        defer {
            for (directory, database) in opened {
                SandboxCleanup.remove(directory, closing: [database.queue])
            }
        }
        for entry in freshCases {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("anycast-locale-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let database = try await AppDatabase.openAt(
                directory.appendingPathComponent("anycast.db"),
                localeIdentifier: entry.identifier
            )
            opened.append((directory, database))
            let settings = try await database.settingsRepository().load()
            #expect(settings.targetLanguage == entry.language, "\(entry.identifier): language")
            #expect(settings.countryCode == entry.country, "\(entry.identifier): country")
        }
    }

    // MARK: - §2.2 semantic traps

    @Test("JSON columns decode to double-second segments; summary NULL reads clean; sqlite_sequence readable")
    func semanticTraps() async throws {
        let (database, sandbox) = try await openSandbox("db_heavy")
        defer { SandboxCleanup.remove(sandbox, closing: [database.queue]) }

        let subtitleURL = try await database.queue.read { db in
            try String.fetchOne(db, sql: "SELECT enclosureUrl FROM subtitle LIMIT 1")
        }
        guard let subtitleURL else {
            Issue.record("db_heavy has subtitle rows")
            return
        }

        let subtitle = try await database.subtitleRepository().get(byEnclosureURL: subtitleURL)
        #expect(subtitle != nil)
        let segments = subtitle?.segments ?? []
        #expect(!segments.isEmpty)
        #expect(segments.allSatisfy { ($0.start ?? 0) >= 0 && ($0.end ?? 0) > ($0.start ?? 0) })
        #expect(subtitle?.summary == nil, "summary column is always NULL")
        #expect(segments.contains { ($0.start ?? 0).rounded() != ($0.start ?? 0) },
                "fractional seconds survive as doubles")

        let sequenceNames = try await database.queue.read { db in
            try String.fetchAll(db, sql: "SELECT name FROM sqlite_sequence")
        }
        #expect(sequenceNames.contains("translation"))

        let (dirty, dirtySandbox) = try await openSandbox("db_dirty")
        defer { SandboxCleanup.remove(dirtySandbox, closing: [dirty.queue]) }
        let episodes = try await dirty.feedRepository().listAll()
        #expect(episodes.contains { $0.duration == nil || $0.pubDate == nil || $0.description == nil })
    }

    @Test("UNIQUE semantics: same episode moves across playlists; same-title subscriptions replace; language switch replaces translation")
    func uniqueSemantics() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("anycast-unique-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try await AppDatabase.openAt(directory.appendingPathComponent("anycast.db"))
        defer { SandboxCleanup.remove(directory, closing: [database.queue]) }

        // Same enclosureUrl re-inserted → one row (K14 move semantics).
        let episode = PlaylistEpisodeRow(
            title: "E1", enclosureUrl: "https://x.example/ep1.mp3", playlistId: 1
        )
        try await database.playlistRepository().insertOrUpdateByIndex(episode, playlistId: 1, index: 0)
        try await database.playlistRepository().insertOrUpdateByIndex(episode, playlistId: 1, index: 0)
        let episodeCount = try await database.queue.read { db in
            try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM playlistEpisode WHERE enclosureUrl = ?",
                arguments: ["https://x.example/ep1.mp3"]
            ) ?? 0
        }
        #expect(episodeCount == 1)

        // K14 CROSS-playlist: UNIQUE(enclosureUrl) is table-global, so the
        // same episode added to a different playlist must MOVE there — a
        // plain insert would throw on the constraint (the shipped Dart
        // looked the row up table-wide and updated it).
        try await database.queue.write { db in
            try db.execute(sql: "INSERT INTO playlist (title, position) VALUES ('Second', 2)")
        }
        let secondPlaylistID = try await database.queue.read { db in
            try Int64.fetchOne(db, sql: "SELECT id FROM playlist WHERE title = 'Second'")
        }
        guard let secondPlaylistID else {
            Issue.record("second playlist created")
            return
        }
        try await database.playlistRepository().insertOrUpdateByIndex(
            episode, playlistId: secondPlaylistID, index: 0
        )
        let (movedPlaylistID, rowsAfterMove) = try await database.queue.read { db in
            let playlistID = try Int64.fetchOne(
                db, sql: "SELECT playlistId FROM playlistEpisode WHERE enclosureUrl = ?",
                arguments: ["https://x.example/ep1.mp3"]
            )
            let count = try Int.fetchOne(
                db, sql: "SELECT COUNT(*) FROM playlistEpisode WHERE enclosureUrl = ?",
                arguments: ["https://x.example/ep1.mp3"]
            ) ?? 0
            return (playlistID, count)
        }
        #expect(rowsAfterMove == 1, "cross-playlist add must not duplicate")
        #expect(movedPlaylistID == secondPlaylistID, "cross-playlist add moves the row (K14)")

        // Same-title subscription replaces the row, id changes (K13).
        try await database.subscriptionRepository().addMany([
            SubscriptionRow(rssFeedUrl: "https://a.example/feed", title: "Same", description: "one"),
        ])
        let idAfterFirst = try await database.queue.read { db in
            try Int64.fetchOne(db, sql: "SELECT id FROM subscription WHERE title = 'Same'")
        }
        try await database.subscriptionRepository().addMany([
            SubscriptionRow(rssFeedUrl: "https://b.example/feed", title: "Same", description: "two"),
        ])
        let (idAfterSecond, url, subscriptionCount) = try await database.queue.read { db in
            let id = try Int64.fetchOne(db, sql: "SELECT id FROM subscription WHERE title = 'Same'")
            let url = try String.fetchOne(db, sql: "SELECT rssFeedUrl FROM subscription WHERE title = 'Same'")
            let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM subscription") ?? 0
            return (id, url, count)
        }
        #expect(subscriptionCount == 1, "title collision replaces")
        #expect(url == "https://b.example/feed")
        #expect(idAfterFirst != idAfterSecond, "replaced row gets a new id")

        // Translation: switching language replaces (UNIQUE enclosureUrl, K15).
        let segments = [SubtitleSegment(start: 0.0, end: 1.5, text: "hola")]
        let encoded = SubtitleSegment.encode(segments)
        try await database.translationRepository().insert(
            TranslationRow(enclosureUrl: "https://x.example/ep1.mp3", status: "succeeded",
                           translation: encoded, language: "es")
        )
        try await database.translationRepository().insert(
            TranslationRow(enclosureUrl: "https://x.example/ep1.mp3", status: "succeeded",
                           translation: encoded, language: "zh")
        )
        let translationCount = try await database.queue.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM translation") ?? 0
        }
        #expect(translationCount == 1, "language switch replaces the row")
    }

    /// 2026-09-23 fix: neighbor lookups are index-aligned with the FULL
    /// ordered list — a NULL-position row (dirty data) means "no neighbor on
    /// that side" in Dart (`episodes[i].position` is nil), not a row that
    /// drops out of the array (the old `compactMap` shifted every lookup).
    @Test("NULL-position rows: neighbors come from the full ordered list")
    func nullPositionNeighbors() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("anycast-nullpos-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try await AppDatabase.openAt(directory.appendingPathComponent("anycast.db"))
        defer { SandboxCleanup.remove(directory, closing: [database.queue]) }

        // ORDER BY position ASC puts the NULL row first: [A(NULL), B(2.0)].
        try await database.queue.write { db in
            try db.execute(sql: """
                INSERT INTO playlistEpisode (enclosureUrl, playlistId, position)
                VALUES ('https://a.example/ep.mp3', 1, NULL),
                       ('https://b.example/ep.mp3', 1, 2.0)
                """)
        }

        // Insert at index 1: Dart's left neighbor is episodes[0] = the NULL
        // row (no left neighbor), right neighbor is episodes[1] = 2.0 — so
        // the position lands just BELOW 2.0. The compactMap bug treated B as
        // the left neighbor and landed above it.
        let episode = PlaylistEpisodeRow(
            title: "c", enclosureUrl: "https://c.example/ep.mp3", playlistId: 1
        )
        try await database.playlistRepository().insertOrUpdateByIndex(episode, playlistId: 1, index: 1)

        let inserted = try await database.playlistRepository()
            .episode(byEnclosureURL: "https://c.example/ep.mp3")
        #expect(inserted?.position == 2.0 - PlaylistPositioning.minPositionGap * 3)
    }

    @Test("K26 move semantics: cross-index moves persist across reopen (drag-index convention)")
    func k26MoveSemantics() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("anycast-k26-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("anycast.db")
        let database = try await AppDatabase.openAt(url)

        func episode(_ name: String) -> PlaylistEpisodeRow {
            PlaylistEpisodeRow(
                title: name, enclosureUrl: "https://x.example/\(name).mp3", playlistId: 1
            )
        }
        let repository = database.playlistRepository()
        for (index, name) in ["A", "B", "C"].enumerated() {
            try await repository.insertOrUpdateByIndex(episode(name), playlistId: 1, index: index)
        }

        // Downward move, drag-gesture convention (Flutter onReorder counts
        // the dragged item at its old slot: slot 0 → the end reports 3).
        // Expected [B, C, A]; the K26 bug computed the midpoint against the
        // pre-move list, landing back at the old spot after a restart.
        try await repository.insertOrUpdateByIndex(episode("A"), playlistId: 1, index: 3)

        var reopened = try await AppDatabase.openAt(url)
        defer { SandboxCleanup.remove(directory, closing: [database.queue, reopened.queue]) }
        let afterDownMove = try await reopened.playlistRepository().listEpisodes(playlistId: 1)
        #expect(afterDownMove.compactMap(\.title) == ["B", "C", "A"],
                "downward move survives reopen")

        // Upward move: [B, C, A] → C (slot 1) to the top reports 0.
        try await reopened.playlistRepository().insertOrUpdateByIndex(episode("C"), playlistId: 1, index: 0)
        reopened = try await AppDatabase.openAt(url)
        let afterUpMove = try await reopened.playlistRepository().listEpisodes(playlistId: 1)
        #expect(afterUpMove.compactMap(\.title) == ["C", "B", "A"],
                "upward move survives reopen")
    }

    @Test("removing a queue episode keeps its paid subtitle and translation rows")
    func removeEpisodeKeepsTranscripts() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("anycast-remove-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try await AppDatabase.openAt(directory.appendingPathComponent("anycast.db"))
        defer { SandboxCleanup.remove(directory, closing: [database.queue]) }

        let repository = database.playlistRepository()
        let url = "https://x.example/keep.mp3"
        try await repository.insertOrUpdateByIndex(
            PlaylistEpisodeRow(title: "Keep", enclosureUrl: url, playlistId: 1), playlistId: 1, index: 0
        )
        try await database.subtitleRepository().insert(SubtitleRow(
            enclosureUrl: url, status: "succeeded",
            subtitle: SubtitleSegment.encode([SubtitleSegment(start: 0, end: 1, text: "hi")]),
            language: "en"
        ))
        try await database.translationRepository().insert(TranslationRow(
            enclosureUrl: url, status: "succeeded",
            translation: SubtitleSegment.encode([SubtitleSegment(start: 0, end: 1, text: "你好")]),
            language: "zh"
        ))

        try await repository.removeEpisode(byEnclosureURL: url)

        #expect(try await repository.listEpisodes(playlistId: 1).isEmpty)
        #expect(try await database.subtitleRepository().get(byEnclosureURL: url) != nil)
        #expect(try await database.translationRepository().get(byEnclosureURL: url, language: "zh") != nil)
    }

    @Test("moveExisting: moves only, never inserts — the reorder resurrection guard")
    func moveExistingNeverInserts() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("anycast-move-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("anycast.db")
        let database = try await AppDatabase.openAt(url)
        defer { SandboxCleanup.remove(directory, closing: [database.queue]) }

        func episode(_ name: String) -> PlaylistEpisodeRow {
            PlaylistEpisodeRow(
                title: name, enclosureUrl: "https://x.example/\(name).mp3", playlistId: 1
            )
        }
        let repository = database.playlistRepository()
        for (index, name) in ["A", "B", "C"].enumerated() {
            try await repository.insertOrUpdateByIndex(episode(name), playlistId: 1, index: index)
        }

        // A row a completion cascaded away mid-drag: the reorder must drop,
        // not resurrect it with the stale in-memory copy.
        try await repository.removeEpisode(byEnclosureURL: "https://x.example/B.mp3")
        let movedGone = try await repository.moveExisting(
            byEnclosureURL: "https://x.example/B.mp3", playlistId: 1, index: 0
        )
        #expect(movedGone == false)
        var rows = try await repository.listEpisodes(playlistId: 1)
        #expect(rows.compactMap(\.title) == ["A", "C"], "a cascaded-away row was resurrected")

        // A real move matches insertOrUpdateByIndex's drag convention.
        let movedReal = try await repository.moveExisting(
            byEnclosureURL: "https://x.example/A.mp3", playlistId: 1, index: 2
        )
        #expect(movedReal == true)
        rows = try await repository.listEpisodes(playlistId: 1)
        #expect(rows.compactMap(\.title) == ["C", "A"])

        // The same URL in ANOTHER playlist is not dragged over: the row
        // stays where it is and this playlist is untouched.
        var other = episode("D")
        other.playlistId = 2
        try await repository.insertOrUpdateByIndex(other, playlistId: 2, index: 0)
        let movedForeign = try await repository.moveExisting(
            byEnclosureURL: "https://x.example/D.mp3", playlistId: 1, index: 0
        )
        #expect(movedForeign == false)
        rows = try await repository.listEpisodes(playlistId: 1)
        #expect(rows.compactMap(\.title) == ["C", "A"], "a foreign-playlist row was pulled in")
        let playlist2 = try await repository.listEpisodes(playlistId: 2)
        #expect(playlist2.compactMap(\.title) == ["D"], "the foreign-playlist row moved")
    }

    @Test("moveExisting matches insertOrUpdateByIndex's move semantics across directions")
    func moveExistingMatchesAddOrMove() async throws {
        // Differential: identical seeds, one entry each, every (from, to)
        // — the reorder path must not drift from the K26-pinned move.
        for (from, to) in [(0, 2), (2, 0), (1, 3), (3, 1), (0, 1), (2, 3)] {
            let viaMove = try await Self.movedList(entry: .moveExisting, from: from, to: to)
            let viaAddOrMove = try await Self.movedList(entry: .insertOrUpdateByIndex, from: from, to: to)
            #expect(viaMove == viaAddOrMove, "moveExisting(\(from), \(to)) diverged: \(viaMove) vs \(viaAddOrMove)")
        }
    }

    private enum MoveEntry {
        case moveExisting, insertOrUpdateByIndex
    }

    private static func movedList(entry: MoveEntry, from: Int, to: Int) async throws -> [String] {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("anycast-move-diff-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("anycast.db")
        let database = try await AppDatabase.openAt(url)
        defer { SandboxCleanup.remove(directory, closing: [database.queue]) }

        func episode(_ name: String) -> PlaylistEpisodeRow {
            PlaylistEpisodeRow(
                title: name, enclosureUrl: "https://x.example/\(name).mp3", playlistId: 1
            )
        }
        let repository = database.playlistRepository()
        for (index, name) in ["A", "B", "C", "D"].enumerated() {
            try await repository.insertOrUpdateByIndex(episode(name), playlistId: 1, index: index)
        }

        let movedName = ["A", "B", "C", "D"][from]
        switch entry {
        case .moveExisting:
            try await repository.moveExisting(
                byEnclosureURL: "https://x.example/\(movedName).mp3", playlistId: 1, index: to
            )
        case .insertOrUpdateByIndex:
            try await repository.insertOrUpdateByIndex(
                episode(movedName), playlistId: 1, index: to
            )
        }
        let rows = try await repository.listEpisodes(playlistId: 1)
        return rows.compactMap(\.title)
    }

    // MARK: - §2.3 write-back loop

    @Test("Write-back: progress to queue head, removeTop cascade, trims, history re-insert, K31 reopen")
    func writeBackLoop() async throws {
        let sandbox = try sandboxURL("db_light")
        let url = sandbox.appendingPathComponent("anycast.db")
        let database = try await AppDatabase.openAt(url)
        defer { SandboxCleanup.remove(sandbox, closing: [database.queue]) }

        // Progress lands on the queue HEAD row by enclosureUrl.
        let queue = try await database.playlistRepository().listEpisodes(playlistId: 1)
        guard let head = queue.first, let headURL = head.enclosureUrl else {
            Issue.record("db_light has a queue head")
            return
        }
        try await database.playlistRepository().updatePlayedDuration(42_000, byEnclosureURL: headURL)
        let headAfter = try await database.playlistRepository().episode(byEnclosureURL: headURL)
        #expect(headAfter?.playedDuration == 42_000)

        // removeTop: the playlistEpisode row goes; its subtitle and
        // translation rows SURVIVE — the Dart K3 cascade was deliberately
        // dropped (323bead: transcripts cost quota and stay readable from
        // detail sheets and history replay; pinned separately by
        // removeEpisodeKeepsTranscripts).
        try await database.subtitleRepository().insert(
            SubtitleRow(enclosureUrl: headURL, status: "succeeded",
                        subtitle: "[{\"start\":0.0,\"end\":1.0,\"text\":\"x\"}]", language: "en")
        )
        try await database.translationRepository().insert(
            TranslationRow(enclosureUrl: headURL, status: "succeeded",
                           translation: "[{\"start\":0.0,\"end\":1.0,\"text\":\"x\"}]", language: "zh")
        )
        try await database.playlistRepository().removeEpisode(byEnclosureURL: headURL)
        let (episodeRows, subtitleRows, translationRows) = try await database.queue.read { db in
            let e = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM playlistEpisode WHERE enclosureUrl = ?", arguments: [headURL]) ?? 0
            let s = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM subtitle WHERE enclosureUrl = ?", arguments: [headURL]) ?? 0
            let t = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM translation WHERE enclosureUrl = ?", arguments: [headURL]) ?? 0
            return (e, s, t)
        }
        #expect(episodeRows == 0, "the queue row is removed")
        #expect(subtitleRows == 1 && translationRows == 1, "transcript rows survive queue removal")

        // Trim: feed keeps pubDate-newest N (db_light history is empty —
        // the resume rows below repopulate it).
        try await database.feedRepository().trim(keeping: 5)
        let (feedCount, feedDates) = try await database.queue.read { db in
            let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM feedEpisode") ?? 0
            let dates = try Int64.fetchAll(db, sql: "SELECT pubDate FROM feedEpisode ORDER BY pubDate DESC")
            return (count, dates)
        }
        #expect(feedCount == 5)
        #expect(feedDates == feedDates.sorted(by: >), "retained side = newest")

        // History identity is independent of any caller-supplied id. That id
        // used to be the playlist rowid, and INSERT OR REPLACE could overwrite
        // a different history row that happened to hold it. Re-listening the
        // same enclosure bumps lastPlayedAt, keeps the history primary key,
        // and sorts first.
        try await database.historyRepository().insert(HistoryEpisodeRow(
            id: 42, title: "played", enclosureUrl: "https://resume.example/ep.mp3",
            pubDate: 1_000, lastPlayedAt: 1_000
        ))
        try await database.historyRepository().insert(HistoryEpisodeRow(
            title: "newer-than-resume", enclosureUrl: "https://newer.example/ep.mp3",
            lastPlayedAt: 2_000
        ))
        let storedFirstID = try await database.queue.read { db in
            try Int64.fetchOne(
                db,
                sql: "SELECT id FROM historyEpisode WHERE enclosureUrl = 'https://resume.example/ep.mp3'"
            ) ?? -1
        }
        #expect(storedFirstID != 42, "history primary key is not the caller-supplied playlist id")

        try await database.historyRepository().insert(HistoryEpisodeRow(
            id: storedFirstID, title: "collision", enclosureUrl: "https://collision.example/ep.mp3",
            lastPlayedAt: 2_500
        ))
        let untouchedTitle = try await database.queue.read { db in
            try String.fetchOne(
                db,
                sql: "SELECT title FROM historyEpisode WHERE enclosureUrl = 'https://resume.example/ep.mp3'"
            )
        }
        #expect(untouchedTitle == "played", "a colliding caller id does not replace another episode")

        try await database.historyRepository().insert(HistoryEpisodeRow(
            id: 42, title: "played-again", enclosureUrl: "https://resume.example/ep.mp3",
            pubDate: 1_000, lastPlayedAt: 3_000
        ))
        let listed = try await database.historyRepository().listAll()
        #expect(listed.map(\.enclosureUrl) == [
            "https://resume.example/ep.mp3",
            "https://collision.example/ep.mp3",
            "https://newer.example/ep.mp3",
        ])
        #expect(listed.first?.id == storedFirstID, "re-listen keeps the history row id")
        #expect(listed.first?.title == "played-again")
        #expect(listed.count == 3, "upsert never duplicates an enclosure")

        // Trim history keeping the most recently played row.
        try await database.historyRepository().trim(keeping: 1)
        let historyAfterTrim = try await database.historyRepository().listAll()
        #expect(historyAfterTrim.map(\.enclosureUrl) == ["https://resume.example/ep.mp3"], "history keeps lastPlayedAt-newest")

        // New row ids never collide with existing data.
        try await database.feedRepository().insertMany([
            FeedEpisodeRow(title: "new", enclosureUrl: "https://new.example/ep.mp3"),
        ])
        let collisions = try await database.queue.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM (SELECT id FROM feedEpisode GROUP BY id HAVING COUNT(*) > 1)") ?? 0
        }
        #expect(collisions == 0)

        // clear() then reopen: missing player row is "no state" (K31), the
        // row is restored idempotently, and the store stays on the latest
        // schema + rollback journal (write-back compatibility, 05 §2.4).
        try await database.playerRepository().clear()
        let reopened = try await AppDatabase.openAt(url)
        let pointer = try await reopened.playerRepository().loadPointer()
        #expect(pointer?.currentPlaylistId == nil)

        let (version, journalMode) = try await reopened.queue.read { db in
            let v = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
            let j = try String.fetchAll(db, sql: "PRAGMA journal_mode")
            return (v, j.first ?? "")
        }
        #expect(version == Schema.version)
        #expect(journalMode.lowercased() == "delete", "rollback journal, never WAL")

        // Idempotent reopen after mutations.
        _ = try await AppDatabase.openAt(url)
    }

    @Test("Feed count follows inserts and trim")
    func feedCount() async throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("feed-count-\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: url) }
        let database = try await AppDatabase.openAt(url, localeIdentifier: "en_US")
        #expect(try await database.feedRepository().count() == 0)
        try await database.feedRepository().insertMany((1...4).map {
            FeedEpisodeRow(title: "e\($0)", enclosureUrl: "https://count.example/\($0).mp3", pubDate: Int64($0))
        })
        #expect(try await database.feedRepository().count() == 4)
        try await database.feedRepository().trim(keeping: 2)
        #expect(try await database.feedRepository().count() == 2)
    }

    @Test("Subtitle insert gate (1.2.1+38 baseline): incomplete payloads are dropped, complete rows persist")
    func subtitleInsertGate() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("anycast-gate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try await AppDatabase.openAt(directory.appendingPathComponent("anycast.db"))
        defer { SandboxCleanup.remove(directory, closing: [database.queue]) }

        // No language → dropped.
        try await database.subtitleRepository().insert(
            SubtitleRow(enclosureUrl: "https://a.example/1", status: "succeeded",
                        subtitle: "[{\"start\":0.0,\"end\":1.0,\"text\":\"t\"}]", language: nil)
        )
        // Empty subtitle → dropped.
        try await database.subtitleRepository().insert(
            SubtitleRow(enclosureUrl: "https://a.example/2", status: "succeeded",
                        subtitle: "", language: "en")
        )
        // Literal "null" subtitle → dropped.
        try await database.subtitleRepository().insert(
            SubtitleRow(enclosureUrl: "https://a.example/3", status: "succeeded",
                        subtitle: "null", language: "en")
        )
        // Complete → persisted.
        try await database.subtitleRepository().insert(
            SubtitleRow(enclosureUrl: "https://a.example/4", status: "succeeded",
                        subtitle: "[{\"start\":0.0,\"end\":130.0,\"text\":\"t\"}]", language: "en")
        )

        let statuses = try await database.subtitleRepository().listStatuses()
        #expect(statuses == ["https://a.example/4": "succeeded"])

        // Encode writes Dart-style doubles (write-back parity: a rolled-back
        // Flutter build reading `130` as int would TypeError).
        let encoded = SubtitleSegment.encode([SubtitleSegment(start: 130, end: 131.25, text: "a\"b")])
        #expect(encoded == "[{\"start\":130.0,\"end\":131.25,\"text\":\"a\\\"b\"}]")
    }

    // MARK: - Schema v10: Ask AI chat persistence

    @Test("Independent released v9 fixture upgrades to v10 with exact schema parity, preserved rows and chat read/write")
    func releasedV9FixtureUpgradesToV10() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("anycast-released-v9-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("anycast.db")
        try ReleasedV9Fixture.create(at: url)

        let freshDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("anycast-v10-fresh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: freshDirectory, withIntermediateDirectories: true)
        let fresh = try await AppDatabase.openAt(
            freshDirectory.appendingPathComponent("anycast.db"), localeIdentifier: "en_US"
        )
        let upgraded = try await AppDatabase.openAt(url, localeIdentifier: "en_US")
        defer {
            try? upgraded.queue.close()
            try? fresh.queue.close()
            try? FileManager.default.removeItem(at: directory)
            try? FileManager.default.removeItem(at: freshDirectory)
        }

        let version = try await upgraded.queue.read { db in
            try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
        }
        #expect(version == 10)
        #expect(Schema.version == 10)
        #expect(try await schemaSnapshot(upgraded) == schemaSnapshot(fresh),
                "upgraded v9 schema must match a fresh v10 install")

        // chatMessage columns, NOT NULL/PK shape and the unique thread-order index.
        let chatShape = try await upgraded.queue.read { db -> ([String], [String], String?, Bool) in
            let info = try Row.fetchAll(db, sql: "PRAGMA table_info('chatMessage')")
            let columnLines = info.map { row -> String in
                let name: String = row["name"] ?? ""
                let type: String = row["type"] ?? ""
                let notNull: Int = row["notnull"] ?? 0
                let pk: Int = row["pk"] ?? 0
                return "\(name) \(type) notnull=\(notNull) pk=\(pk)"
            }
            let indexColumns = try String.fetchAll(
                db,
                sql: """
                SELECT name FROM pragma_index_info('chatMessage_enclosureUrl_position_idx')
                ORDER BY seqno
                """
            )
            let indexRow = try Row.fetchOne(
                db,
                sql: "SELECT \"unique\" FROM pragma_index_list('chatMessage') WHERE name = 'chatMessage_enclosureUrl_position_idx'"
            )
            let unique = (indexRow?["unique"] as Int? ?? 0) == 1
            return (columnLines, indexColumns, try String.fetchOne(db, sql: "SELECT sql FROM sqlite_master WHERE type='table' AND name='chatMessage'"), unique)
        }
        #expect(chatShape.0 == [
            "id TEXT notnull=1 pk=1",
            "enclosureUrl TEXT notnull=1 pk=0",
            "position INTEGER notnull=1 pk=0",
            "author TEXT notnull=1 pk=0",
            "createdAt INTEGER notnull=1 pk=0",
            "text TEXT notnull=1 pk=0",
            "deliveryState TEXT notnull=1 pk=0",
            "finish TEXT notnull=0 pk=0",
            "finishReason TEXT notnull=0 pk=0",
        ])
        #expect(chatShape.1 == ["enclosureUrl", "position"])
        #expect(chatShape.3, "chatMessage_enclosureUrl_position_idx must be UNIQUE")
        #expect(chatShape.2?.contains("chatMessage") == true)
        #expect(try await upgraded.chatRepository().count() == 0,
                "v10 migration creates chatMessage empty")

        // Seed parity with fresh installs.
        #expect(try await upgraded.playlistRepository().listPlaylists()
            == fresh.playlistRepository().listPlaylists())
        #expect(try await upgraded.playerRepository().loadPointer()
            == fresh.playerRepository().loadPointer())
        #expect(try await upgraded.settingsRepository().load()
            == fresh.settingsRepository().load())

        // Rollback journal must stay delete (never WAL).
        let journalMode = try await upgraded.queue.read { db in
            try String.fetchOne(db, sql: "PRAGMA journal_mode") ?? ""
        }
        #expect(journalMode.lowercased() == "delete")

        // Every representative v9 row survives the migration untouched.
        let preserved = try await upgraded.queue.read { db -> (String?, String?, String?, String?, String?, String?, String?, String?, String?, Int64?) in
            let guid = try String.fetchOne(db, sql: "SELECT guid FROM feedEpisode WHERE id = 1")
            let feedTitle = try String.fetchOne(db, sql: "SELECT title FROM subscription WHERE id = 1")
            let queuePosition = try String.fetchOne(db, sql: "SELECT CAST(position AS TEXT) FROM playlistEpisode WHERE id = 1")
            let playedAt = try Int64.fetchOne(db, sql: "SELECT lastPlayedAt FROM historyEpisode WHERE id = 1")
            let subtitle = try String.fetchOne(db, sql: "SELECT engine || ':' || granularity || ':' || payloadVersion || ':' || wordPayloadPath FROM subtitle WHERE id = 1")
            let translation = try String.fetchOne(db, sql: "SELECT language FROM translation WHERE id = 1")
            let momentQuote = try String.fetchOne(db, sql: "SELECT quoteText FROM moment WHERE ownerScope = 'uid-v9'")
            let listeningSeconds = try String.fetchOne(db, sql: "SELECT CAST(audibleSeconds AS TEXT) FROM listeningSession WHERE ownerScope = 'uid-v9'")
            let syncCursor = try String.fetchOne(db, sql: "SELECT syncCursor FROM feedSyncState WHERE rssFeedUrl = 'https://v9.example/feed.xml'")
            return (guid, feedTitle, queuePosition, subtitle, translation, momentQuote, listeningSeconds, syncCursor, nil, playedAt)
        }
        #expect(preserved.0 == "guid-v9")
        #expect(preserved.1 == "V9 Show")
        #expect(preserved.2 == "1.5")
        #expect(preserved.3 == "cohere-transcribe-2.0:word:2:words/v9.json.gz")
        #expect(preserved.4 == "zh")
        #expect(preserved.5 == "V9 quote")
        #expect(preserved.6 == "90")
        #expect(preserved.7 == "cursor-v9")
        #expect(preserved.9 == 1_700_000_001_000)

        // Real chat repository read/write after the v9 -> v10 upgrade.
        let repository = upgraded.chatRepository()
        let idA = UUID().uuidString.lowercased()
        let idB = UUID().uuidString.lowercased()
        let idC = UUID().uuidString.lowercased()
        let idD = UUID().uuidString.lowercased()
        try await repository.apply(upserting: [
            ChatMessageRow(
                id: idA, enclosureUrl: "https://v9.example/ep.mp3", position: 0,
                author: "human", createdAt: 1_700_000_010_000, text: "What is this episode about?",
                deliveryState: "sent", finish: nil, finishReason: nil
            ),
            ChatMessageRow(
                id: idB, enclosureUrl: "https://v9.example/ep.mp3", position: 1,
                author: "ai", createdAt: 1_700_000_010_000, text: "An upgraded answer",
                deliveryState: "sent", finish: "stop", finishReason: "stop"
            ),
        ])
        let loaded = try await repository.loadMessages(enclosureURL: "https://v9.example/ep.mp3")
        #expect(loaded.map(\.id) == [idA, idB])
        #expect(loaded.map(\.position) == [0, 1])
        #expect(loaded[1].finish == "stop" && loaded[1].finishReason == "stop")
        #expect(try await repository.count(enclosureURL: "https://v9.example/ep.mp3") == 2)
        #expect(try await repository.count() == 2)

        // Same PK upserts update the existing message in place.
        var updated = loaded[1]
        updated.text = "Edited answer"
        updated.finish = "error"
        updated.finishReason = "interrupted"
        try await repository.upsert(updated)
        let edited = try await repository.loadMessages(enclosureURL: "https://v9.example/ep.mp3")
        #expect(edited[1].text == "Edited answer")
        #expect(edited[1].finish == "error" && edited[1].finishReason == "interrupted")
        #expect(try await repository.count(enclosureURL: "https://v9.example/ep.mp3") == 2)

        // Unique (enclosureUrl, position) rejects a different id at the same slot.
        await #expect(throws: (any Error).self) {
            try await repository.upsert(ChatMessageRow(
                id: idC, enclosureUrl: "https://v9.example/ep.mp3", position: 0,
                author: "human", createdAt: 1_700_000_020_000, text: "duplicate slot",
                deliveryState: "sent"
            ))
        }

        // Per-episode deletes never touch another episode thread.
        try await repository.upsert(ChatMessageRow(
            id: idD, enclosureUrl: "https://v9.example/other.mp3", position: 0,
            author: "human", createdAt: 1_700_000_030_000, text: "Other episode",
            deliveryState: "sent"
        ))
        try await repository.deleteMessages(enclosureURL: "https://v9.example/ep.mp3")
        #expect(try await repository.count(enclosureURL: "https://v9.example/ep.mp3") == 0)
        #expect(try await repository.count(enclosureURL: "https://v9.example/other.mp3") == 1)

        // Reopen is idempotent: no re-migration, rows and journal mode intact.
        try upgraded.queue.close()
        let reopened = try await AppDatabase.openAt(url, localeIdentifier: "en_US")
        defer { try? reopened.queue.close() }
        let reopenedVersion = try await reopened.queue.read { db in
            try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
        }
        let reopenedMode = try await reopened.queue.read { db in
            try String.fetchOne(db, sql: "PRAGMA journal_mode") ?? ""
        }
        #expect(reopenedVersion == 10)
        #expect(reopenedMode.lowercased() == "delete")
        #expect(try await schemaSnapshot(reopened) == schemaSnapshot(fresh))
        #expect(try await reopened.chatRepository().count(enclosureURL: "https://v9.example/ep.mp3") == 0)
        #expect(try await reopened.chatRepository().count(enclosureURL: "https://v9.example/other.mp3") == 1)
    }

    @Test("Forced v10 migration failure from released v9 rolls back atomically without chat table or quarantining")
    func v10MigrationFailureRollsBack() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("anycast-v10-fail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("anycast.db")
        try ReleasedV9Fixture.create(at: url)
        defer { try? FileManager.default.removeItem(at: directory) }

        // Pre-create the future v10 index name on another table: v10 CREATE
        // TABLE succeeds, then CREATE UNIQUE INDEX fails and the transaction
        // rolls the table creation back.
        let setup = try DatabaseQueue(path: url.path)
        try await setup.write { db in
            try db.execute(sql: """
                CREATE UNIQUE INDEX chatMessage_enclosureUrl_position_idx
                ON subscription (id)
                """)
        }
        try setup.close()

        var thrown: Error?
        do {
            _ = try await AppDatabase.openAt(url, localeIdentifier: "en_US")
        } catch {
            thrown = error
        }
        let error = try #require(thrown, "v10 migration must fail on the index conflict")
        let databaseError = try #require(error as? DatabaseError)
        #expect(databaseError.resultCode.rawValue == 1, "expected SQLITE_ERROR")
        let message = databaseError.message ?? ""
        #expect(message.contains("chatMessage_enclosureUrl_position_idx"))
        #expect(message.lowercased().contains("already exists"))

        let siblings = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        #expect(!siblings.contains { $0.contains("corrupt") }, "migration failure must not quarantine")
        #expect(FileManager.default.fileExists(atPath: url.path))

        let check = try DatabaseQueue(path: url.path)
        defer { try? check.close() }
        let state = try await check.read { db -> (Int, Bool, String?, String?, Int, Int) in
            let version = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
            let chatTable = try Bool.fetchOne(
                db,
                sql: "SELECT EXISTS(SELECT 1 FROM sqlite_master WHERE type='table' AND name='chatMessage')"
            ) ?? true
            let indexOwner = try String.fetchOne(
                db,
                sql: "SELECT tbl_name FROM sqlite_master WHERE type='index' AND name='chatMessage_enclosureUrl_position_idx'"
            )
            let subscriptionTitle = try String.fetchOne(db, sql: "SELECT title FROM subscription WHERE id = 1")
            let chatIndexes = try Int.fetchOne(
                db,
                sql: "SELECT COUNT(*) FROM pragma_index_list('subscription') WHERE name = 'chatMessage_enclosureUrl_position_idx'"
            ) ?? 0
            let feedCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM feedEpisode WHERE guid = 'guid-v9'") ?? 0
            return (version, chatTable, indexOwner, subscriptionTitle, chatIndexes, feedCount)
        }
        #expect(state.0 == 9, "user_version stays at 9 after failed v10 migration")
        #expect(!state.1, "chatMessage table rolled back with the failed v10 step")
        #expect(state.2 == "subscription", "pre-existing index on another table is untouched")
        #expect(state.3 == "V9 Show", "existing user rows survive rollback")
        #expect(state.4 == 1)
        #expect(state.5 == 1)
    }

    @Test("Every frozen v3/v4 bucket and independent v5-v8 fixture upgrades to v10 with real chat read/write/reopen, journal delete and preserved seeds")
    func allReleasedFixturesUpgradeToV10WithChatRoundTrip() async throws {
        @Sendable func seedSnapshot(_ db: Database) throws -> [String] {
            let playlists = try String.fetchAll(
                db,
                sql: """
                SELECT COALESCE(CAST(id AS TEXT), '') || '|' || COALESCE(title, '') || '|' ||
                       COALESCE(CAST(position AS TEXT), '')
                FROM playlist ORDER BY id
                """
            )
            let players = try String.fetchAll(
                db,
                sql: """
                SELECT COALESCE(CAST(id AS TEXT), '') || '|' ||
                       COALESCE(CAST(currentPlaylistId AS TEXT), 'NULL')
                FROM player ORDER BY id
                """
            )
            let settings = try String.fetchAll(
                db,
                sql: """
                SELECT COALESCE(CAST(id AS TEXT), '') || '|' || COALESCE(CAST(darkMode AS TEXT), '') || '|' ||
                       COALESCE(CAST(speed AS TEXT), '') || '|' || COALESCE(CAST(skipSilence AS TEXT), '') || '|' ||
                       COALESCE(autoSleepTimer, '') || '|' || COALESCE(CAST(maxCacheCount AS TEXT), '') || '|' ||
                       COALESCE(countryCode, '') || '|' || COALESCE(targetLanguage, '') || '|' ||
                       COALESCE(CAST(autoRefreshInterval AS TEXT), '') || '|' ||
                       COALESCE(CAST(maxFeedEpisodes AS TEXT), '') || '|' ||
                       COALESCE(CAST(maxHistoryEpisodes AS TEXT), '')
                FROM settings ORDER BY id
                """
            )
            return playlists + players + settings
        }

        @Sendable func snapshotSeedsFromDisk(_ url: URL) throws -> [String] {
            let queue = try DatabaseQueue(path: url.path)
            defer { try? queue.close() }
            return try queue.read { db in try seedSnapshot(db) }
        }

        let frozenBuckets = [
            "db_v3", "db_light", "db_heavy", "db_dirty", "db_user",
            "db_device", "db_edge_subs", "db_crashed", "db_smoke",
        ]
        let independentBuckets = [
            "moments/v5_rc45", "moments/v6",
            "listening/v5_rc45", "listening/v6", "listening/v7_populated",
        ]

        var cases: [(label: String, url: URL)] = []
        for bucket in frozenBuckets + independentBuckets {
            let sandbox = try sandboxURL(bucket)
            cases.append((bucket, sandbox.appendingPathComponent("anycast.db")))
        }
        let v8Directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("anycast-released-v8-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: v8Directory, withIntermediateDirectories: true)
        let v8URL = v8Directory.appendingPathComponent("anycast.db")
        try ReleasedV8Fixture.create(at: v8URL)
        cases.append(("released-v8-hardcoded", v8URL))

        for (label, url) in cases {
            let sandbox = url.deletingLastPathComponent()
            let seedsBefore = try snapshotSeedsFromDisk(url)
            #expect(!seedsBefore.isEmpty, "\(label): fixture has seed rows")

            let database = try await AppDatabase.openAt(url, localeIdentifier: "en_US")
            do {
                let version = try await database.queue.read { db in
                    try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
                }
                #expect(version == 10, "\(label): upgraded to v10")
                let journalMode = try await database.queue.read { db in
                    try String.fetchOne(db, sql: "PRAGMA journal_mode") ?? ""
                }
                #expect(journalMode.lowercased() == "delete", "\(label): rollback journal")
                let seedsAfter = try await database.queue.read { db in try seedSnapshot(db) }
                #expect(seedsAfter == seedsBefore, "\(label): seed rows preserved")

                let repository = database.chatRepository()
                #expect(try await repository.count() == 0, "\(label): chatMessage starts empty")

                let enclosure = "https://fixture.example/\(label.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "fixture").mp3"
                let humanID = UUID().uuidString.lowercased()
                let assistantID = UUID().uuidString.lowercased()
                try await repository.apply(upserting: [
                    ChatMessageRow(
                        id: humanID, enclosureUrl: enclosure, position: 0,
                        author: "human", createdAt: 1_700_000_100_000,
                        text: "Question for \(label)", deliveryState: "sent"
                    ),
                    ChatMessageRow(
                        id: assistantID, enclosureUrl: enclosure, position: 1,
                        author: "ai", createdAt: 1_700_000_100_000,
                        text: "Partial", deliveryState: "sent",
                        finish: nil, finishReason: nil
                    ),
                ])
                let written = try await repository.loadMessages(enclosureURL: enclosure)
                #expect(written.map(\.id) == [humanID, assistantID], "\(label): ordered read")
                #expect(written.map(\.position) == [0, 1])
                var terminal = written[1]
                terminal.text = "Answer for \(label)"
                terminal.finish = "stop"
                terminal.finishReason = "stop"
                try await repository.upsert(terminal)

                try database.queue.close()
                let reopened = try await AppDatabase.openAt(url, localeIdentifier: "en_US")
                defer { try? reopened.queue.close() }
                let reopenedVersion = try await reopened.queue.read { db in
                    try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
                }
                let reopenedJournal = try await reopened.queue.read { db in
                    try String.fetchOne(db, sql: "PRAGMA journal_mode") ?? ""
                }
                #expect(reopenedVersion == 10, "\(label): reopen stays v10")
                #expect(reopenedJournal.lowercased() == "delete", "\(label): reopen keeps delete journal")
                let reopenedSeeds = try await reopened.queue.read { db in try seedSnapshot(db) }
                #expect(reopenedSeeds == seedsBefore, "\(label): seeds intact after reopen")
                let reloaded = try await reopened.chatRepository().loadMessages(enclosureURL: enclosure)
                #expect(reloaded.count == 2)
                #expect(reloaded.map(\.id) == [humanID, assistantID])
                #expect(reloaded[1].text == "Answer for \(label)")
                #expect(reloaded[1].finish == "stop")
                #expect(reloaded[1].finishReason == "stop")
            } catch {
                try? database.queue.close()
                try? FileManager.default.removeItem(at: sandbox)
                try? FileManager.default.removeItem(at: v8Directory)
                throw error
            }
            try? await database.queue.close()
            try? FileManager.default.removeItem(at: sandbox)
        }
        try? FileManager.default.removeItem(at: v8Directory)
    }
}

/// Hard-coded released schema v9 DDL, seeds and representative rows. This is
/// deliberately independent of the current `Schema.tableCreators`/migrations
/// so a v10 parity regression cannot be hidden by deriving the fixture from
/// the code under test.
private enum ReleasedV9Fixture {

    static let ddl: [String] = [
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
          rssFeedUrl TEXT,
          guid TEXT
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
          summary TEXT,
          engine TEXT,
          granularity TEXT,
          payloadVersion INTEGER DEFAULT 1,
          wordPayloadPath TEXT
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
        """
        CREATE TABLE feedSyncState (
          rssFeedUrl TEXT PRIMARY KEY,
          feedId TEXT NOT NULL,
          syncCursor TEXT NOT NULL,
          syncedAt INTEGER NOT NULL
        )
        """,
    ]

    static let seedsAndRows: [String] = [
        """
        INSERT INTO playlist (id, title, position) VALUES (1, 'Default', 1)
        """,
        """
        INSERT INTO player (id, currentPlaylistId) VALUES (1, NULL)
        """,
        """
        INSERT INTO settings
          (id, darkMode, speed, skipSilence, autoSleepTimer, maxCacheCount,
           countryCode, targetLanguage, autoRefreshInterval, maxFeedEpisodes, maxHistoryEpisodes)
        VALUES (1, 0, 1.0, 0, '0,0,0', 10, 'US', 'en', 300, 100, 100)
        """,
        """
        INSERT INTO feedEpisode
          (id, title, description, duration, enclosureUrl, pubDate, imageUrl,
           channelTitle, rssFeedUrl, guid)
        VALUES (1, 'V9 Episode', 'V9 desc', 120000, 'https://v9.example/ep.mp3',
                1700000000000, 'https://v9.example/img.jpg', 'V9 Show',
                'https://v9.example/feed.xml', 'guid-v9')
        """,
        """
        INSERT INTO subscription
          (id, rssFeedUrl, title, description, imageUrl, link, categories, author, email, lastUpdated)
        VALUES (1, 'https://v9.example/feed.xml', 'V9 Show', 'Feed desc',
                'https://v9.example/img.jpg', 'https://v9.example', 'Tech',
                'V9 Author', 'v9@example.test', 1700000000000)
        """,
        """
        INSERT INTO playlistEpisode
          (id, title, description, duration, enclosureUrl, pubDate, imageUrl,
           channelTitle, rssFeedUrl, playlistId, position, playedDuration)
        VALUES (1, 'Queue V9', 'Queue desc', 60000, 'https://v9.example/q.mp3',
                1699999999000, 'https://v9.example/q.jpg', 'V9 Show',
                'https://v9.example/feed.xml', 1, 1.5, 12000)
        """,
        """
        INSERT INTO historyEpisode
          (id, title, description, duration, enclosureUrl, pubDate, imageUrl,
           channelTitle, rssFeedUrl, lastPlayedAt)
        VALUES (1, 'V9 Episode', 'Hist desc', 120000, 'https://v9.example/ep.mp3',
                1700000000000, 'https://v9.example/img.jpg', 'V9 Show',
                'https://v9.example/feed.xml', 1700000001000)
        """,
        """
        INSERT INTO subtitle
          (id, enclosureUrl, status, subtitle, language, summary, engine,
           granularity, payloadVersion, wordPayloadPath)
        VALUES (1, 'https://v9.example/ep.mp3', 'succeeded',
                '[{"start":0.0,"end":1.5,"text":"Hello V9"}]', 'en', NULL,
                'cohere-transcribe-2.0', 'word', 2, 'words/v9.json.gz')
        """,
        """
        INSERT INTO translation
          (id, enclosureUrl, status, translation, language)
        VALUES (1, 'https://v9.example/ep.mp3', 'succeeded',
                '[{"start":0.0,"end":1.5,"text":"你好 V9"}]', 'zh')
        """,
        """
        INSERT INTO moment
          (ownerScope, id, enclosureUrl, rssFeedUrl, episodeTitle, showTitle, artworkUrl,
           startMilliseconds, endMilliseconds, quoteText, translationText, note, source,
           createdAt, updatedAt, deletedAt, localRevision, dirty, syncRejected, syncedAt)
        VALUES
          ('uid-v9', '11111111-1111-4111-8111-111111111111', 'https://v9.example/ep.mp3',
           'https://v9.example/feed.xml', 'V9 Episode', 'V9 Show', 'https://v9.example/img.jpg',
           1000, 2000, 'V9 quote', 'V9 translation', 'V9 note', 'player',
           1700000002000, 1700000003000, NULL, 2, 1, 0, NULL)
        """,
        """
        INSERT INTO syncState (key, value) VALUES ('v9_keep', 'me')
        """,
        """
        INSERT INTO listeningSession
          (ownerScope, id, state, clearGeneration, deviceId, enclosureUrl, episodeKey,
           rssFeedUrl, showTitle, episodeTitle, artworkUrl, startedAtMs, endedAtMs,
           timezoneOffsetMinutes, localDay, localHour, audibleSeconds, playbackRate,
           startPositionSeconds, endPositionSeconds, episodeDurationSeconds, completed,
           createdAtMs, syncRejected, syncedAtMs)
        VALUES
          ('uid-v9', '22222222-2222-4222-8222-222222222222', 'finalized', 1,
           '33333333-3333-4333-8333-333333333333', 'https://v9.example/ep.mp3',
           'episode-key-v9', 'https://v9.example/feed.xml', 'V9 Show', 'V9 Episode',
           'https://v9.example/img.jpg', 1700000004000, 1700000094000,
           480, '2023-11-14', 22, 90, 1.25, 5, 95, 120, 0, 1700000004000, 0, NULL)
        """,
        """
        INSERT INTO feedSyncState (rssFeedUrl, feedId, syncCursor, syncedAt)
        VALUES ('https://v9.example/feed.xml', 'feed-v9', 'cursor-v9', 1700000009000)
        """,
    ]

    static func create(at url: URL) throws {
        let queue = try DatabaseQueue(path: url.path)
        defer { try? queue.close() }
        try queue.write { db in
            for sql in ddl { try db.execute(sql: sql) }
            for sql in seedsAndRows { try db.execute(sql: sql) }
            try db.execute(sql: "PRAGMA user_version = 9")
        }
    }
}

/// Thread-safe quarantine spy (the handler can fire from any executor).
final class QuarantineRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private(set) var events: [(url: URL, reason: String)] = []

    var handler: AppDatabase.QuarantineHandler {
        let recorder = self
        return { url, reason in
            recorder.lock.lock()
            recorder.events.append((url, reason))
            recorder.lock.unlock()
        }
    }
}


/// Hard-coded released schema v8 DDL, seeds and representative rows. Every
/// literal is self-contained and deliberately independent of every other
/// fixture, the current `Schema.tableCreators` and the current migrations.
private enum ReleasedV8Fixture {

    static let ddl: [String] = [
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
          summary TEXT,
          engine TEXT,
          granularity TEXT,
          payloadVersion INTEGER DEFAULT 1,
          wordPayloadPath TEXT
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

    static let seedsAndRows: [String] = [
        """
        INSERT INTO playlist (id, title, position) VALUES (1, 'Default', 1)
        """,
        """
        INSERT INTO player (id, currentPlaylistId) VALUES (1, NULL)
        """,
        """
        INSERT INTO settings
          (id, darkMode, speed, skipSilence, autoSleepTimer, maxCacheCount,
           countryCode, targetLanguage, autoRefreshInterval, maxFeedEpisodes, maxHistoryEpisodes)
        VALUES (1, 0, 1.0, 0, '0,0,0', 10, 'US', 'en', 300, 100, 100)
        """,
        """
        INSERT INTO feedEpisode
          (id, title, description, duration, enclosureUrl, pubDate, imageUrl,
           channelTitle, rssFeedUrl)
        VALUES (1, 'V8 Episode', 'V8 desc', 120000, 'https://v8.example/ep.mp3',
                1700000000000, 'https://v8.example/img.jpg', 'V8 Show',
                'https://v8.example/feed.xml')
        """,
        """
        INSERT INTO subscription
          (id, rssFeedUrl, title, description, imageUrl, link, categories, author, email, lastUpdated)
        VALUES (1, 'https://v8.example/feed.xml', 'V8 Show', 'Feed desc',
                'https://v8.example/img.jpg', 'https://v8.example', 'Tech',
                'V8 Author', 'v8@example.test', 1700000000000)
        """,
        """
        INSERT INTO playlistEpisode
          (id, title, description, duration, enclosureUrl, pubDate, imageUrl,
           channelTitle, rssFeedUrl, playlistId, position, playedDuration)
        VALUES (1, 'Queue V8', 'Queue desc', 60000, 'https://v8.example/q.mp3',
                1699999999000, 'https://v8.example/q.jpg', 'V8 Show',
                'https://v8.example/feed.xml', 1, 1.5, 12000)
        """,
        """
        INSERT INTO historyEpisode
          (id, title, description, duration, enclosureUrl, pubDate, imageUrl,
           channelTitle, rssFeedUrl, lastPlayedAt)
        VALUES (1, 'V8 Episode', 'Hist desc', 120000, 'https://v8.example/ep.mp3',
                1700000000000, 'https://v8.example/img.jpg', 'V8 Show',
                'https://v8.example/feed.xml', 1700000001000)
        """,
        """
        INSERT INTO subtitle
          (id, enclosureUrl, status, subtitle, language, summary, engine,
           granularity, payloadVersion, wordPayloadPath)
        VALUES (1, 'https://v8.example/ep.mp3', 'succeeded',
                '[{"start":0.0,"end":1.5,"text":"Hello V8"}]', 'en', NULL,
                'cohere-transcribe-2.0', 'word', 2, 'words/v8.json.gz')
        """,
        """
        INSERT INTO translation
          (id, enclosureUrl, status, translation, language)
        VALUES (1, 'https://v8.example/ep.mp3', 'succeeded',
                '[{"start":0.0,"end":1.5,"text":"你好 V8"}]', 'zh')
        """,
        """
        INSERT INTO moment
          (ownerScope, id, enclosureUrl, rssFeedUrl, episodeTitle, showTitle, artworkUrl,
           startMilliseconds, endMilliseconds, quoteText, translationText, note, source,
           createdAt, updatedAt, deletedAt, localRevision, dirty, syncRejected, syncedAt)
        VALUES
          ('uid-v8', '11111111-1111-4111-8111-111111111111', 'https://v8.example/ep.mp3',
           'https://v8.example/feed.xml', 'V8 Episode', 'V8 Show', 'https://v8.example/img.jpg',
           1000, 2000, 'V8 quote', 'V8 translation', 'V8 note', 'player',
           1700000002000, 1700000003000, NULL, 2, 1, 0, NULL)
        """,
        """
        INSERT INTO syncState (key, value) VALUES ('v8_keep', 'me')
        """,
        """
        INSERT INTO listeningSession
          (ownerScope, id, state, clearGeneration, deviceId, enclosureUrl, episodeKey,
           rssFeedUrl, showTitle, episodeTitle, artworkUrl, startedAtMs, endedAtMs,
           timezoneOffsetMinutes, localDay, localHour, audibleSeconds, playbackRate,
           startPositionSeconds, endPositionSeconds, episodeDurationSeconds, completed,
           createdAtMs, syncRejected, syncedAtMs)
        VALUES
          ('uid-v8', '22222222-2222-4222-8222-222222222222', 'finalized', 1,
           '33333333-3333-4333-8333-333333333333', 'https://v8.example/ep.mp3',
           'episode-key-v8', 'https://v8.example/feed.xml', 'V8 Show', 'V8 Episode',
           'https://v8.example/img.jpg', 1700000004000, 1700000094000,
           480, '2023-11-14', 22, 90, 1.25, 5, 95, 120, 0, 1700000004000, 0, NULL)
        """,
    ]

    static func create(at url: URL) throws {
        let queue = try DatabaseQueue(path: url.path)
        defer { try? queue.close() }
        try queue.write { db in
            for sql in ddl { try db.execute(sql: sql) }
            for sql in seedsAndRows { try db.execute(sql: sql) }
            try db.execute(sql: "PRAGMA user_version = 8")
        }
    }
}
