import Foundation
import GRDB
import Testing
@testable import AnycastKit

/// Subtitle schema 6 (V2 Modal word-level metadata) and `.json.gz` word store:
/// - fresh installs create the v6 schema on rollback journal;
/// - v5 databases upgrade atomically to v6 with exact schema parity;
/// - existing v5 subtitle rows and unrelated tables stay untouched;
/// - reopening is idempotent and a failed migration rolls back cleanly;
/// - V2 word-level payloads compress to gzipped JSON on disk, reload cleanly,
///   and get deleted alongside their SQLite row.
@Suite(.serialized)
struct SubtitleMigrationTests {

    @Test("v5 database upgrades to v6 with fresh-install schema parity and preserves existing rows")
    func upgradeFromV5MatchesFreshSchema() async throws {
        let upgradedDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("anycast-sub-v5-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: upgradedDir, withIntermediateDirectories: true)
        let upgradedURL = upgradedDir.appendingPathComponent("anycast.db")
        try writeVersion5Database(at: upgradedURL)

        let upgraded = try await AppDatabase.openAt(upgradedURL, localeIdentifier: "en_US")
        defer { SandboxCleanup.remove(upgradedDir, closing: [upgraded.queue]) }

        let freshDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("anycast-sub-fresh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: freshDir, withIntermediateDirectories: true)
        let fresh = try await AppDatabase.openAt(
            freshDir.appendingPathComponent("anycast.db"),
            localeIdentifier: "en_US"
        )
        defer { SandboxCleanup.remove(freshDir, closing: [fresh.queue]) }

        let (version, journalMode) = try await upgraded.queue.read { db in
            (
                try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0,
                try String.fetchOne(db, sql: "PRAGMA journal_mode") ?? ""
            )
        }
        #expect(version == Schema.version)
        #expect(Schema.version == 10)
        #expect(journalMode.lowercased() != "wal", "journal must remain rollback, never WAL")

        let upgradedSubtitleColumns = try await columnDescriptors(upgraded, table: "subtitle")
        let freshSubtitleColumns = try await columnDescriptors(fresh, table: "subtitle")
        #expect(upgradedSubtitleColumns == freshSubtitleColumns)

        // Legacy row preserved verbatim; new V2 columns carry NULL / default 1.
        let legacy = try await upgraded.subtitleRepository().get(byEnclosureURL: "https://legacy.example/ep1.mp3")
        #expect(legacy?.status == "succeeded")
        #expect(legacy?.language == "en")
        #expect(legacy?.segments == [SubtitleSegment(start: 0.0, end: 2.5, text: "Hello legacy")])
        #expect(legacy?.engine == nil)
        #expect(legacy?.granularity == nil)
        #expect(legacy?.payloadVersion == 1)
        #expect(legacy?.wordPayloadPath == nil)

        // Unrelated table rows remain untouched.
        let history = try await upgraded.historyRepository().listAll()
        #expect(history.map(\.enclosureUrl) == ["https://legacy.example/ep1.mp3"])
        #expect(history.first?.lastPlayedAt == 9_000)

        // Idempotent reopen.
        try upgraded.queue.close()
        let reopened = try await AppDatabase.openAt(upgradedURL, localeIdentifier: "en_US")
        defer { try? reopened.queue.close() }
        let reopenedLegacy = try await reopened.subtitleRepository().get(byEnclosureURL: "https://legacy.example/ep1.mp3")
        #expect(reopenedLegacy == legacy)
    }

    @Test("a failing v5 -> v6 migration rolls back atomically without quarantine")
    func failingV5MigrationLeavesDatabaseUntouched() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("anycast-sub-fail-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("anycast.db")
        try writeVersion5Database(at: url)

        // Cause the 5 -> 6 ALTER to fail mid-migration (second column already exists).
        let setup = try DatabaseQueue(path: url.path)
        try await setup.write { db in
            try db.execute(sql: "ALTER TABLE subtitle ADD COLUMN granularity TEXT")
        }
        try setup.close()

        await #expect(throws: (any Error).self) {
            _ = try await AppDatabase.openAt(url, localeIdentifier: "en_US")
        }

        let check = try DatabaseQueue(path: url.path)
        defer { try? check.close() }
        let (version, hasEngine, rows) = try await check.read { db in
            let v = try Int.fetchOne(db, sql: "PRAGMA user_version") ?? 0
            let cols = try Row.fetchAll(db, sql: "PRAGMA table_info(subtitle)").compactMap { $0["name"] as String? }
            let urls = try String.fetchAll(db, sql: "SELECT enclosureUrl FROM subtitle")
            return (v, cols.contains("engine"), urls)
        }
        #expect(version == 5, "version must stay at 5 when migration rolls back")
        #expect(!hasEngine, "earlier statements in step 6 must roll back too")
        #expect(rows == ["https://legacy.example/ep1.mp3"])
        let siblings = try FileManager.default.contentsOfDirectory(atPath: dir.path)
        #expect(!siblings.contains { $0.contains("corrupt") })
    }

    @Test("saveV2Payload writes gzipped .json.gz + SQLite metadata, reloads cleanly, and deletes file with row")
    func v2WordPayloadRoundTripAndDelete() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("anycast-word-store-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let db = try await AppDatabase.openAt(dir.appendingPathComponent("anycast.db"))
        defer { SandboxCleanup.remove(dir, closing: [db.queue]) }

        let wordDir = dir.appendingPathComponent("Transcripts", isDirectory: true)
        let store = TranscriptWordStore(directory: wordDir)
        let repo = db.subtitleRepository(wordStore: store)
        let url = "https://cdn.example.com/show/ep42.m4a"

        let payload = V2TranscriptPayload(
            schemaVersion: 1,
            engine: "cohere-transcribe-2.0",
            modelRevision: "2026-04",
            granularity: .word,
            transcriptMode: "verbatim",
            language: "zh",
            detectedLanguage: "zh",
            duration: 120.5,
            paragraphs: [
                V2TranscriptParagraph(id: 0, start: 0.0, end: 3.2, segmentIds: [0], text: "今天我们来聊播客。"),
            ],
            segments: [
                V2TranscriptSegment(
                    id: 0,
                    start: 0.0,
                    end: 3.2,
                    text: "今天我们来聊播客。",
                    paragraphId: 0,
                    words: [
                        V2TranscriptWord(w: "今天", s: 0.0, e: 0.5),
                        V2TranscriptWord(w: "我们", s: 0.5, e: 1.0),
                        V2TranscriptWord(w: "来聊", s: 1.0, e: 2.0),
                        V2TranscriptWord(w: "播客", s: 2.0, e: 3.1, p: "。"),
                    ]
                ),
            ]
        )

        try await repo.saveV2Payload(payload, forEnclosureURL: url)

        let row = try await repo.get(byEnclosureURL: url)
        #expect(row?.status == "succeeded")
        #expect(row?.language == "zh")
        #expect(row?.engine == "cohere-transcribe-2.0")
        #expect(row?.granularity == "word")
        #expect(row?.payloadVersion == 1)
        #expect(row?.segments == [SubtitleSegment(start: 0.0, end: 3.2, text: "今天我们来聊播客。")])

        let expectedFilename = "\(APIClient.episodeKey(forEnclosureURL: url)).json.gz"
        #expect(row?.wordPayloadPath == expectedFilename)

        let fileURL = wordDir.appendingPathComponent(expectedFilename)
        let rawBytes = try Data(contentsOf: fileURL)
        #expect(rawBytes.prefix(2) == Data([0x1F, 0x8B]), "stored file must be real RFC-1952 gzip")

        let loaded = await repo.loadWordPayload(for: row!)
        #expect(loaded == payload)

        // Missing file degrades cleanly to nil while SQLite segments remain readable.
        try FileManager.default.removeItem(at: fileURL)
        #expect(await repo.loadWordPayload(for: row!) == nil)
        #expect(row?.segments?.count == 1)

        // Recreate file, overwrite with a line-level payload, and verify the
        // superseded `.json.gz` file is cleaned up instead of orphaned on disk.
        try await repo.saveV2Payload(payload, forEnclosureURL: url)
        #expect(FileManager.default.fileExists(atPath: fileURL.path))

        let lineOnlyPayload = V2TranscriptPayload(
            schemaVersion: 1,
            engine: "replicate-whisperx",
            granularity: .line,
            transcriptMode: "verbatim",
            language: "zh",
            detectedLanguage: "zh",
            duration: 120.5,
            segments: [
                V2TranscriptSegment(id: 0, start: 0.0, end: 3.2, text: "今天我们来聊播客。")
            ]
        )
        try await repo.saveV2Payload(lineOnlyPayload, forEnclosureURL: url)
        let downgradedRow = try await repo.get(byEnclosureURL: url)
        #expect(downgradedRow?.granularity == "line")
        #expect(downgradedRow?.wordPayloadPath == nil)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path),
                "overwriting a word-level row with a line-level payload must remove the old .json.gz")

        // Restore word-level payload, then verify delete(byEnclosureURL:) removes both SQLite row and .json.gz.
        try await repo.saveV2Payload(payload, forEnclosureURL: url)
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
        try await repo.delete(byEnclosureURL: url)
        #expect(try await repo.get(byEnclosureURL: url) == nil)
        #expect(!FileManager.default.fileExists(atPath: fileURL.path))
    }

    // MARK: - Helpers

    private func writeVersion5Database(at url: URL) throws {
        let queue = try DatabaseQueue(path: url.path)
        try queue.write { db in
            // Hard-coded released v5 DDL (independent of the current
            // Schema.tableCreators; v7+/v10 tables are created by upgrades).
            for sql in [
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
            ] {
                try db.execute(sql: sql)
            }
            try db.execute(sql: """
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
                """)
            try db.execute(sql: """
                CREATE TABLE subtitle (
                  id INTEGER PRIMARY KEY,
                  enclosureUrl TEXT UNIQUE,
                  status TEXT,
                  subtitle TEXT,
                  language TEXT,
                  summary TEXT
                )
                """)
            try db.execute(sql: """
                INSERT INTO subtitle (id, enclosureUrl, status, subtitle, language, summary)
                VALUES (1, 'https://legacy.example/ep1.mp3', 'succeeded',
                        '[{"start":0.0,"end":2.5,"text":"Hello legacy"}]', 'en', NULL)
                """)
            try db.execute(sql: """
                INSERT INTO historyEpisode (id, title, enclosureUrl, lastPlayedAt)
                VALUES (1, 'Legacy ep', 'https://legacy.example/ep1.mp3', 9000)
                """)
            try db.execute(sql: "PRAGMA user_version = 5")
        }
    }

    private func columnDescriptors(_ database: AppDatabase, table: String) async throws -> [String] {
        try await database.queue.read { db in
            try String.fetchAll(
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
        }
    }
}
