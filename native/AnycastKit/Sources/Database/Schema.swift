import Foundation
import GRDB

/// The inherited schema, mirrored from `lib/models/helper.dart` and the
/// model files. `user_version` and the migration map stay in lockstep with
/// that file. The journal stays rollback (never WAL) — docs/migration/05 §2.4.
public enum Schema {

    /// `PRAGMA user_version` — the database schema version, not the app
    /// version (AGENTS.md).
    public static let version = 10

    /// Historical migration steps, ported from `migrations` in helper.dart.
    /// Keys are target schema versions; released steps are append-only.
    public static let migrations: [Int: [String]] = [
        // 3 -> 4
        4: [
            "ALTER TABLE settings ADD COLUMN continuousPlaying INTEGER DEFAULT 1",
        ],
        // 4 -> 5. `lastPlayedAt` is the history sort key. Rows written before
        // the column existed keep NULL (play time unknown); SQLite sorts NULL
        // last under DESC, so they stay below newly played rows, in the old
        // id-DESC order via the tie-break.
        5: [
            "ALTER TABLE historyEpisode ADD COLUMN lastPlayedAt INTEGER",
        ],
        // 5 -> 6. V2 word-level transcript metadata. Existing rows keep
        // NULL engine/granularity/wordPayloadPath and payloadVersion = 1, so
        // they continue rendering seamlessly at line granularity.
        6: [
            "ALTER TABLE subtitle ADD COLUMN engine TEXT",
            "ALTER TABLE subtitle ADD COLUMN granularity TEXT",
            "ALTER TABLE subtitle ADD COLUMN payloadVersion INTEGER DEFAULT 1",
            "ALTER TABLE subtitle ADD COLUMN wordPayloadPath TEXT",
        ],
        // 6 -> 7. Owner-scoped Moments plus device-level sync state. The
        // same statements are part of the fresh-install creators below.
        7: momentSchemaStatements,
        // 7 -> 8. Owner-scoped listening session history for statistics and
        // cross-device sync. The same statements are part of the
        // fresh-install creators below.
        8: listeningSchemaStatements,
        // 8 -> 9. Inbox episode GUID identity plus per-feed sync cursors.
        // The CREATE TABLE deliberately omits IF NOT EXISTS so a
        // pre-existing table fails the step and rolls back atomically.
        9: feedSyncSchemaStatements,
        // 9 -> 10. Device-local per-episode Ask AI message history. The
        // CREATE statements deliberately omit IF NOT EXISTS so a conflicting
        // table or index fails the whole step and rolls back atomically.
        10: chatSchemaStatements,
    ]

    /// Schema v7 additions shared byte-for-byte by fresh installs and the
    /// 6 -> 7 migration: the owner-scoped `moment` table with both query
    /// indexes, and the key/value `syncState` table.
    private static let momentSchemaStatements: [String] = [
        """
        CREATE TABLE IF NOT EXISTS moment (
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
        CREATE INDEX IF NOT EXISTS moment_owner_enclosure_deleted_idx
        ON moment (ownerScope, enclosureUrl, deletedAt)
        """,
        """
        CREATE INDEX IF NOT EXISTS moment_owner_pending_idx
        ON moment (ownerScope, dirty, syncRejected, id)
        """,
        """
        CREATE TABLE IF NOT EXISTS syncState (
          key TEXT PRIMARY KEY,
          value TEXT NOT NULL
        )
        """,
    ]

    /// Schema v8 additions shared byte-for-byte by fresh installs and the
    /// 7 -> 8 migration: the owner-scoped `listeningSession` table with its
    /// projection read index and pending-upload index.
    private static let listeningSchemaStatements: [String] = [
        """
        CREATE TABLE IF NOT EXISTS listeningSession (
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
        CREATE INDEX IF NOT EXISTS listeningSession_owner_state_day_idx
        ON listeningSession (ownerScope, state, localDay)
        """,
        """
        CREATE INDEX IF NOT EXISTS listeningSession_owner_pending_idx
        ON listeningSession (ownerScope, state, syncedAtMs, syncRejected, id)
        """,
    ]

    /// Schema v9 additions: the feed-episode GUID column and the per-feed
    /// sync cursor table. Shared by fresh installs and the 8 -> 9 migration.
    private static let feedSyncSchemaStatements: [String] = [
        "ALTER TABLE feedEpisode ADD COLUMN guid TEXT",
        """
        CREATE TABLE feedSyncState (
          rssFeedUrl TEXT PRIMARY KEY,
          feedId TEXT NOT NULL,
          syncCursor TEXT NOT NULL,
          syncedAt INTEGER NOT NULL
        )
        """,
    ]

    /// Schema v10 additions: one UUID-keyed chat message table shared by
    /// fresh installs and the 9 -> 10 migration. `position` is the stable
    /// per-episode sequence; the unique index guarantees one message per
    /// `(enclosureUrl, position)` without any episode foreign key or cascade.
    private static let chatSchemaStatements: [String] = [
        """
        CREATE TABLE chatMessage (
          id TEXT PRIMARY KEY NOT NULL,
          enclosureUrl TEXT NOT NULL,
          position INTEGER NOT NULL,
          author TEXT NOT NULL,
          createdAt INTEGER NOT NULL,
          text TEXT NOT NULL,
          deliveryState TEXT NOT NULL,
          finish TEXT,
          finishReason TEXT
        )
        """,
        """
        CREATE UNIQUE INDEX chatMessage_enclosureUrl_position_idx
        ON chatMessage (enclosureUrl, position)
        """,
    ]

    /// Table creators in creation order (helper.dart:17-27).
    public static let tableCreators: [String] = [
        """
        CREATE TABLE IF NOT EXISTS feedEpisode (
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
        CREATE TABLE IF NOT EXISTS playlistEpisode (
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
        CREATE TABLE IF NOT EXISTS subscription (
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
        CREATE TABLE IF NOT EXISTS playlist (
          id INTEGER PRIMARY KEY,
          title TEXT,
          position INTEGER
        )
        """,
        """
        CREATE TABLE IF NOT EXISTS player (
          id INTEGER PRIMARY KEY,
          currentPlaylistId INTEGER
        )
        """,
        """
        CREATE TABLE IF NOT EXISTS settings (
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
        CREATE TABLE IF NOT EXISTS subtitle (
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
        CREATE TABLE IF NOT EXISTS historyEpisode (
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
        CREATE TABLE IF NOT EXISTS translation (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          enclosureUrl TEXT UNIQUE,
          status TEXT,
          translation TEXT,
          language TEXT
        )
        """,
    ] + momentSchemaStatements + listeningSchemaStatements + [
        """
        CREATE TABLE feedSyncState (
          rssFeedUrl TEXT PRIMARY KEY,
          feedId TEXT NOT NULL,
          syncCursor TEXT NOT NULL,
          syncedAt INTEGER NOT NULL
        )
        """,
    ] + chatSchemaStatements

    /// Locale → (country, language) default derivation, ported from
    /// settingsTableCreator (settings.dart:24-32). Dart's
    /// `Platform.localeName` uses underscores (`zh_Hans_CN`); iOS
    /// `Locale.preferredLanguages` uses hyphens (`zh-Hans-CN`). The split
    /// rule itself is pinned by the G9 fixture: first segment = language,
    /// last segment = country, `en`/`US` when there is no separator.
    public static func localeComponents(fromLocaleIdentifier identifier: String) -> (language: String, country: String) {
        let normalized = identifier.replacingOccurrences(of: "-", with: "_")
        let parts = normalized.split(separator: "_", omittingEmptySubsequences: false).map(String.init)
        guard parts.count > 1 else { return ("en", "US") }
        let last = parts[parts.count - 1]
        let isRegionCode = last.utf8.count == 2 && last.utf8.allSatisfy {
            ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122)
        }
        return (parts[0], isRegionCode ? last.uppercased() : "US")
    }

    /// The default settings row exactly as the Dart creator inserts it
    /// (settings.dart:34-37): `continuousPlaying` is omitted from the column
    /// list and relies on the column DEFAULT 1. The `autoRefreshInterval`
    /// default is 300 — the documented caliber (docs/migration/01 §2).
    public static func defaultSettingsInsertSQL(country: String, language: String) -> String {
        """
        INSERT OR IGNORE INTO settings (id, darkMode, speed, skipSilence, autoSleepTimer, maxCacheCount, countryCode, targetLanguage, autoRefreshInterval, maxFeedEpisodes, maxHistoryEpisodes)
        VALUES (1, 0, 1.0, 0, '0,0,0', 10, '\(country)', '\(language)', 300, 100, 100)
        """
    }

    public static let defaultPlaylistInsertSQL = """
        INSERT OR IGNORE INTO playlist (id, title, position)
        VALUES (1, 'Default', 1)
        """

    public static let defaultPlayerInsertSQL = """
        INSERT OR IGNORE INTO player (id, currentPlaylistId)
        VALUES (1, NULL)
        """
}
