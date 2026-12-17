import Foundation
import GRDB

// MARK: - Inbox (feedEpisode)

/// Result of one refresh-specific direct RSS fallback save.
public struct DirectRefreshApplyResult: Equatable, Sendable {
    public var subscriptionsSaved: Bool
    public var episodesSaved: Bool

    public init(subscriptionsSaved: Bool = false, episodesSaved: Bool = false) {
        self.subscriptionsSaved = subscriptionsSaved
        self.episodesSaved = episodesSaved
    }
}

private enum FeedSyncTransactionAbort: Error {
    case staleAuthSession
}

public struct FeedRepository: Sendable {
    let database: AppDatabase
    init(database: AppDatabase) { self.database = database }

    /// ORDER BY pubDate DESC (feed_episode.dart:55).
    @concurrent
    public func listAll() async throws -> [FeedEpisodeRow] {
        try await database.queue.read { db in
            try FeedEpisodeRow.fetchAll(db, sql: "SELECT * FROM feedEpisode ORDER BY pubDate DESC")
        }
    }

    /// Number of inbox rows. Read-only.
    @concurrent
    public func count() async throws -> Int {
        try await database.queue.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM feedEpisode") ?? 0
        }
    }

    /// The inbox rows of one show, newest first. Read-only: the Channel page
    /// shows these while its network fetch runs.
    @concurrent
    public func list(byRSSFeedURL rssFeedURL: String) async throws -> [FeedEpisodeRow] {
        try await database.queue.read { db in
            try FeedEpisodeRow.fetchAll(
                db,
                sql: "SELECT * FROM feedEpisode WHERE rssFeedUrl = ? ORDER BY pubDate DESC",
                arguments: [rssFeedURL]
            )
        }
    }

    /// Batch INSERT OR REPLACE keyed on the enclosureUrl unique constraint
    /// (feed_episode.dart:79-87); one transaction, like the sqflite batch.
    @concurrent
    public func insertMany(_ episodes: [FeedEpisodeRow]) async throws {
        try await database.queue.write { db in
            for episode in episodes {
                try episode.insert(db, onConflict: .replace)
            }
        }
    }

    /// Puts rows back after an Undo, unlike `insertMany` in two ways.
    /// The original row ids are dropped: `id` is not AUTOINCREMENT, so a
    /// deleted id may have been recycled by a row inserted inside the undo
    /// window, and a REPLACE keyed on that id would clobber the new row.
    /// And a same-URL conflict KEEPS the existing row (INSERT OR IGNORE):
    /// a refresh that landed inside the window wins over the stale copy.
    @concurrent
    public func reinsertIgnoringConflicts(_ episodes: [FeedEpisodeRow]) async throws {
        try await database.queue.write { db in
            for var episode in episodes {
                episode.id = nil
                try episode.insert(db, onConflict: .ignore)
            }
        }
    }

    @concurrent
    public func removeByEnclosureUrls(_ urls: [String]) async throws {
        try await database.queue.write { db in
            try deleteByEnclosureUrls(db, table: "feedEpisode", urls: urls)
        }
    }

    /// 60s trim: keep the newest `max` rows in list order (pubDate DESC),
    /// delete the rest (states/feed_episode.dart:134-148). Returns the
    /// removed enclosureUrls.
    @discardableResult
    @concurrent
    public func trim(keeping max: Int64) async throws -> [String] {
        try await database.queue.write { db in
            let rows = try FeedEpisodeRow.fetchAll(
                db, sql: "SELECT * FROM feedEpisode ORDER BY pubDate DESC"
            )
            guard rows.count > max else { return [] }
            let removed = rows.dropFirst(Int(max)).compactMap(\.enclosureUrl)
            try deleteByEnclosureUrls(db, table: "feedEpisode", urls: removed)
            return removed
        }
    }

    /// Reads subscriptions, persisted cursors and process-local lifecycle
    /// tokens in one consistent read transaction.
    @concurrent
    public func syncSnapshot() async throws -> [FeedSyncSubscriptionSnapshot] {
        try await database.queue.read { db in
            let subscriptions = try SubscriptionRow.fetchAll(
                db, sql: "SELECT * FROM subscription ORDER BY title ASC"
            )
            let states = try FeedSyncStateRow.fetchAll(
                db, sql: "SELECT * FROM feedSyncState"
            )
            var cursorByURL: [String: String] = [:]
            for state in states {
                cursorByURL[state.rssFeedUrl] = state.syncCursor
            }
            return subscriptions.map { subscription in
                let url = subscription.rssFeedUrl ?? ""
                return FeedSyncSubscriptionSnapshot(
                    subscription: subscription,
                    syncCursor: url.isEmpty ? nil : cursorByURL[url],
                    lifecycleToken: url.isEmpty ? 0 : database.subscriptionLifecycle.token(for: url)
                )
            }
        }
    }

    /// Current process-local lifecycle token for a subscription URL (test and
    /// diagnostic helper; snapshots capture the same token atomically).
    public func lifecycleToken(forRSSFeedURL url: String) -> UInt64 {
        database.subscriptionLifecycle.token(for: url)
    }

    /// Applies one direct RSS fallback batch in a SINGLE write transaction.
    /// Every update validates its expected subscription id, `rssFeedUrl`,
    /// captured cursor and process-local lifecycle token inside the
    /// transaction; removed/re-created or externally changed subscriptions are
    /// skipped without writing episodes or deleting a cursor. `lastUpdated`
    /// takes the maximum of stored, incoming and episode values inside the
    /// transaction. Cursors are deleted only here, on committed direct success.
    @concurrent
    public func applyDirectRefresh(
        subscriptions: [SubscriptionRow],
        episodes: [FeedEpisodeRow],
        expectedSyncCursors: [String: FeedSyncCursorExpectation],
        expectedLifecycleTokens: [String: UInt64],
        isRoundStillValid: (@Sendable () -> Bool)? = nil,
        authGuard: (@Sendable () -> Bool)? = nil
    ) async throws -> DirectRefreshApplyResult {
        var episodeMaxByURL: [String: Int64] = [:]
        for episode in episodes {
            guard let url = episode.rssFeedUrl, !url.isEmpty,
                  let pubDate = episode.pubDate
            else { continue }
            episodeMaxByURL[url] = max(episodeMaxByURL[url] ?? pubDate, pubDate)
        }
        let episodeMax = episodeMaxByURL
        do {
            return try await database.queue.write { db in
                func valid() -> Bool {
                    (authGuard?() ?? true) && (isRoundStillValid?() ?? true)
                }
                guard valid() else { return DirectRefreshApplyResult() }
                let lifecycle = database.subscriptionLifecycle
                var allowedURLs = Set<String>()
                var subscriptionsSaved = false
                for subscription in subscriptions {
                    guard let url = subscription.rssFeedUrl, !url.isEmpty,
                          let expectedId = subscription.id,
                          let expectedCursor = expectedSyncCursors[url],
                          let expectedToken = expectedLifecycleTokens[url]
                    else { continue }
                    guard valid() else { throw FeedSyncTransactionAbort.staleAuthSession }
                    guard lifecycle.token(for: url) == expectedToken else { continue }
                    guard let current = try Row.fetchOne(
                        db,
                        sql: "SELECT id, lastUpdated FROM subscription WHERE rssFeedUrl = ?",
                        arguments: [url]
                    ), let currentId: Int64 = current["id"], currentId == expectedId
                    else { continue }
                    guard try cursorMatches(expectedCursor, rssFeedUrl: url, in: db)
                    else { continue }

                    var merged = subscription
                    merged.id = expectedId
                    merged.rssFeedUrl = url
                    let storedLast: Int64? = current["lastUpdated"]
                    merged.lastUpdated = maxOptional(
                        storedLast, subscription.lastUpdated, episodeMax[url]
                    )
                    let displacedURLs = try displacedSyncStateURLs(for: merged, in: db)
                    try merged.insert(db, onConflict: .replace)
                    lifecycle.invalidate(url)
                    lifecycle.invalidate(displacedURLs)
                    if !displacedURLs.isEmpty {
                        guard valid() else { throw FeedSyncTransactionAbort.staleAuthSession }
                        try FeedSyncStateRepository.delete(rssFeedURLs: displacedURLs, in: db)
                    }
                    guard valid() else { throw FeedSyncTransactionAbort.staleAuthSession }
                    try FeedSyncStateRepository.delete(rssFeedURLs: [url], in: db)
                    allowedURLs.insert(url)
                    subscriptionsSaved = true
                }
                var episodesSaved = false
                for episode in episodes {
                    guard let url = episode.rssFeedUrl, !url.isEmpty,
                          allowedURLs.contains(url)
                    else { continue }
                    guard valid() else { throw FeedSyncTransactionAbort.staleAuthSession }
                    try episode.insert(db, onConflict: .replace)
                    episodesSaved = true
                }
                // Final pre-commit revalidation rolls the whole batch back if
                // this round was superseded or invalidated after the last write.
                guard valid() else { throw FeedSyncTransactionAbort.staleAuthSession }
                return DirectRefreshApplyResult(
                    subscriptionsSaved: subscriptionsSaved,
                    episodesSaved: episodesSaved
                )
            }
        } catch is FeedSyncTransactionAbort {
            return DirectRefreshApplyResult()
        }
    }

    // MARK: - Server sync merge (schema v9)

    /// Existing Inbox identities used by the pure sync planner to skip
    /// episodes already present by enclosure URL or by non-empty GUID.
    @concurrent
    public func identityKeys() async throws -> FeedInboxIdentity {
        try await database.queue.read { db in
            let rows = try Row.fetchAll(db, sql: "SELECT enclosureUrl, rssFeedUrl, guid FROM feedEpisode")
            var enclosureUrls = Set<String>()
            var guidKeys = Set<FeedSyncGuidKey>()
            for row in rows {
                if let url: String = row["enclosureUrl"], !url.isEmpty {
                    enclosureUrls.insert(url)
                }
                if let rssFeedUrl: String = row["rssFeedUrl"],
                   let guid: String = row["guid"],
                   !guid.isEmpty {
                    guidKeys.insert(FeedSyncGuidKey(rssFeedUrl: rssFeedUrl, guid: guid))
                }
            }
            return FeedInboxIdentity(enclosureUrls: enclosureUrls, guidKeys: guidKeys)
        }
    }

    /// Applies one updated feed in a single write transaction.
    @discardableResult
    @concurrent
    public func applySyncMerge(
        _ merge: FeedSyncMerge,
        isRoundStillValid: (@Sendable () -> Bool)? = nil,
        authGuard: (@Sendable () -> Bool)? = nil
    ) async throws -> Bool {
        do {
            return try await database.queue.write { db in
                func valid() -> Bool {
                    (authGuard?() ?? true) && (isRoundStillValid?() ?? true)
                }
                guard valid() else { return false }
                do {
                    return try Self.applySyncMerge(
                        merge,
                        lifecycle: database.subscriptionLifecycle,
                        isRoundStillValid: isRoundStillValid,
                        authGuard: authGuard,
                        in: db
                    ) != nil
                } catch is FeedSyncTransactionAbort {
                    return false
                }
            }
        } catch is FeedSyncTransactionAbort {
            return false
        }
    }

    /// Applies every updated feed of one sync page in a SINGLE write
    /// transaction: all episode/subscription writes and cursor upserts commit
    /// together or roll back together. Returns the URLs and cursors that
    /// actually committed (stale, removed or re-created subscriptions skip).
    @discardableResult
    @concurrent
    public func applySyncMerges(
        _ merges: [FeedSyncMerge],
        isRoundStillValid: (@Sendable () -> Bool)? = nil,
        authGuard: (@Sendable () -> Bool)? = nil
    ) async throws -> FeedSyncMergeApplyResult {
        do {
            return try await database.queue.write { db in
                func valid() -> Bool {
                    (authGuard?() ?? true) && (isRoundStillValid?() ?? true)
                }
                guard valid() else { return FeedSyncMergeApplyResult() }
                var applied: [FeedSyncAppliedMerge] = []
                for merge in merges {
                    guard valid() else { throw FeedSyncTransactionAbort.staleAuthSession }
                    if let result = try Self.applySyncMerge(
                        merge,
                        lifecycle: database.subscriptionLifecycle,
                        isRoundStillValid: isRoundStillValid,
                        authGuard: authGuard,
                        in: db
                    ) {
                        applied.append(result)
                    }
                }
                guard valid() else { throw FeedSyncTransactionAbort.staleAuthSession }
                return FeedSyncMergeApplyResult(applied: applied)
            }
        } catch is FeedSyncTransactionAbort {
            return FeedSyncMergeApplyResult()
        }
    }

    private static func applySyncMerge(
        _ merge: FeedSyncMerge,
        lifecycle: SubscriptionLifecycleRegistry,
        isRoundStillValid: (@Sendable () -> Bool)?,
        authGuard: (@Sendable () -> Bool)?,
        in db: Database
    ) throws -> FeedSyncAppliedMerge? {
        // Validate the exact subscription generation that existed when the
        // request was built: id + URL, lifecycle token, and expected cursor.
        guard let expectedId = merge.expectedSubscriptionId,
              lifecycle.token(for: merge.rssFeedUrl) == merge.expectedLifecycleToken,
              let current = try Row.fetchOne(
                  db,
                  sql: "SELECT id, lastUpdated FROM subscription WHERE id = ? AND rssFeedUrl = ?",
                  arguments: [expectedId, merge.rssFeedUrl]
              ),
              let currentId: Int64 = current["id"],
              currentId == expectedId
        else { return nil }
        if let expectation = merge.expectedSyncCursor,
           try !cursorMatches(expectation, rssFeedUrl: merge.rssFeedUrl, in: db) {
            return nil
        }
        guard (authGuard?() ?? true), (isRoundStillValid?() ?? true) else {
            throw FeedSyncTransactionAbort.staleAuthSession
        }

        for episode in merge.episodes {
            guard episode.rssFeedUrl == merge.rssFeedUrl else { continue }
            if merge.identityMode == .guid,
               let guid = episode.guid,
               !guid.isEmpty {
                let exists = try Bool.fetchOne(
                    db,
                    sql: "SELECT EXISTS(SELECT 1 FROM feedEpisode WHERE rssFeedUrl = ? AND guid = ?)",
                    arguments: [merge.rssFeedUrl, guid]
                ) ?? false
                if exists { continue }
            }
            // Enclosure URL conflicts are ignored by the UNIQUE constraint.
            try episode.insert(db, onConflict: .ignore)
        }

        var subscription = merge.subscription
        subscription.id = expectedId
        subscription.rssFeedUrl = merge.rssFeedUrl
        let storedLast: Int64? = current["lastUpdated"]
        let episodeLast = merge.episodes.compactMap(\.pubDate).max()
        subscription.lastUpdated = maxOptional(
            storedLast, merge.subscription.lastUpdated, episodeLast
        )

        // K13 same-title replacement can evict a different old rssFeedUrl;
        // its cursor and lifecycle token go in the same transaction.
        let displacedURLs = try displacedSyncStateURLs(for: subscription, in: db)
        try subscription.insert(db, onConflict: .replace)
        let newToken = lifecycle.invalidate(merge.rssFeedUrl)
        lifecycle.invalidate(displacedURLs)
        if !displacedURLs.isEmpty {
            try FeedSyncStateRepository.delete(rssFeedURLs: displacedURLs, in: db)
        }
        if let syncState = merge.syncState {
            try FeedSyncStateRepository.upsert(syncState, in: db)
        }
        let storedCursor = try String.fetchOne(
            db,
            sql: "SELECT syncCursor FROM feedSyncState WHERE rssFeedUrl = ?",
            arguments: [merge.rssFeedUrl]
        )
        guard (authGuard?() ?? true), (isRoundStillValid?() ?? true) else {
            throw FeedSyncTransactionAbort.staleAuthSession
        }
        return FeedSyncAppliedMerge(
            rssFeedUrl: merge.rssFeedUrl,
            subscription: subscription,
            syncCursor: storedCursor,
            lifecycleToken: newToken
        )
    }
}

private func maxOptional(_ values: Int64?...) -> Int64? {
    values.compactMap { $0 }.max()
}

private func cursorMatches(
    _ expectation: FeedSyncCursorExpectation,
    rssFeedUrl: String,
    in db: Database
) throws -> Bool {
    let current = try String.fetchOne(
        db,
        sql: "SELECT syncCursor FROM feedSyncState WHERE rssFeedUrl = ?",
        arguments: [rssFeedUrl]
    )
    switch expectation {
    case .absent:
        return current == nil
    case .present(let expected):
        return current == expected
    }
}
