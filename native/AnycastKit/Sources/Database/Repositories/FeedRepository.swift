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

// MARK: - Feed pool follow / OPML import (atomic multi-row writes)

public struct FeedImportApplyResult: Equatable, Sendable {
    /// Only subscriptions actually created by this transaction. An already
    /// followed rssFeedUrl is skipped without touching its data or cursor.
    public var subscriptions: [SubscriptionRow]
    /// Number of newly followed entries that carried a first episode.
    public var addedEpisodeCount: Int
    /// True when the pinned account session changed before or during the
    /// transaction; the transaction rolled back and wrote nothing.
    public var abortedByAuth: Bool

    public init(
        subscriptions: [SubscriptionRow] = [],
        addedEpisodeCount: Int = 0,
        abortedByAuth: Bool = false
    ) {
        self.subscriptions = subscriptions
        self.addedEpisodeCount = addedEpisodeCount
        self.abortedByAuth = abortedByAuth
    }
}

extension FeedRepository {

    /// Follows one show in a single write transaction: optional newest
    /// episode, subscription, and optional server sync state (shared feed
    /// pool entries only). If the rssFeedUrl is already subscribed, the
    /// existing subscription, lastUpdated and sync cursor are left untouched.
    /// New subscriptions drop any seed row id so SQLite cannot reuse an
    /// unrelated id; direct follows also remove an orphan cursor for the URL.
    @discardableResult
    @concurrent
    public func applyFollow(
        subscription: SubscriptionRow,
        newestEpisode: FeedEpisodeRow?,
        syncState: FeedSyncStateRow? = nil,
        authGuard: (@Sendable () -> Bool)? = nil
    ) async throws -> Bool {
        let lifecycle = database.subscriptionLifecycle
        do {
            return try await database.queue.write { db in
                guard authGuard?() ?? true else { return false }
                guard let url = subscription.rssFeedUrl, !url.isEmpty else {
                    return false
                }
                let alreadySubscribed = try Bool.fetchOne(
                    db,
                    sql: "SELECT EXISTS(SELECT 1 FROM subscription WHERE rssFeedUrl = ?)",
                    arguments: [url]
                ) ?? false
                if alreadySubscribed { return false }

                var insertedLatest = false
                if var newestEpisode {
                    if let enclosure = newestEpisode.enclosureUrl, !enclosure.isEmpty {
                        let already = try Bool.fetchOne(
                            db,
                            sql: "SELECT EXISTS(SELECT 1 FROM feedEpisode WHERE rssFeedUrl = ? AND enclosureUrl = ?)",
                            arguments: [url, enclosure]
                        ) ?? false
                        insertedLatest = !already
                    } else {
                        insertedLatest = true
                    }
                    newestEpisode.id = nil
                    try newestEpisode.insert(db, onConflict: .replace)
                }
                var newSubscription = subscription
                newSubscription.id = nil
                let displacedURLs = try displacedSyncStateURLs(for: newSubscription, in: db)
                try newSubscription.insert(db, onConflict: .replace)
                lifecycle.invalidate(url)
                lifecycle.invalidate(displacedURLs)
                if !displacedURLs.isEmpty {
                    try FeedSyncStateRepository.delete(rssFeedURLs: displacedURLs, in: db)
                }
                if let syncState {
                    try FeedSyncStateRepository.upsert(syncState, in: db)
                } else {
                    try FeedSyncStateRepository.delete(rssFeedURLs: [url], in: db)
                }
                guard authGuard?() ?? true else {
                    throw FeedSyncTransactionAbort.staleAuthSession
                }
                return insertedLatest
            }
        } catch is FeedSyncTransactionAbort {
            return false
        }
    }

    /// Applies one OPML import batch in a single write transaction: every
    /// newly followed show's first episode, subscription and (for shared-pool
    /// entries) sync state commits together or rolls back together. Entries
    /// whose rssFeedUrl is already subscribed are skipped entirely, preserving
    /// existing lastUpdated and sync cursors. Direct entries carry no feed
    /// id/cursor and remove any orphan cursor for their own URL.
    @discardableResult
    @concurrent
    public func applyImport(
        _ imported: [PodcastImportData],
        nowEpochMilliseconds: Int64 = Int64((Date().timeIntervalSince1970 * 1_000).rounded()),
        authGuard: (@Sendable () -> Bool)? = nil
    ) async throws -> FeedImportApplyResult {
        let lifecycle = database.subscriptionLifecycle
        do {
            return try await database.queue.write { db in
                guard authGuard?() ?? true else {
                    return FeedImportApplyResult(abortedByAuth: true)
                }
                var result = FeedImportApplyResult()
                for item in imported {
                    guard authGuard?() ?? true else {
                        throw FeedSyncTransactionAbort.staleAuthSession
                    }
                    let subscription = item.subscription
                    if let url = subscription.rssFeedUrl, !url.isEmpty {
                        let alreadySubscribed = try Bool.fetchOne(
                            db,
                            sql: "SELECT EXISTS(SELECT 1 FROM subscription WHERE rssFeedUrl = ?)",
                            arguments: [url]
                        ) ?? false
                        if alreadySubscribed { continue }
                    }
                    for var episode in item.feedEpisodes {
                        episode.id = nil
                        try episode.insert(db, onConflict: .replace)
                    }
                    var newSubscription = subscription
                    newSubscription.id = nil
                    let displacedURLs = try displacedSyncStateURLs(for: newSubscription, in: db)
                    try newSubscription.insert(db, onConflict: .replace)
                    if let url = subscription.rssFeedUrl, !url.isEmpty {
                        lifecycle.invalidate(url)
                    }
                    lifecycle.invalidate(displacedURLs)
                    if !displacedURLs.isEmpty {
                        try FeedSyncStateRepository.delete(rssFeedURLs: displacedURLs, in: db)
                    }
                    if let url = subscription.rssFeedUrl, !url.isEmpty {
                        if let feedId = item.feedId, !feedId.isEmpty,
                           let cursor = item.syncCursor, !cursor.isEmpty {
                            try FeedSyncStateRepository.upsert(
                                FeedSyncStateRow(
                                    rssFeedUrl: url,
                                    feedId: feedId,
                                    syncCursor: cursor,
                                    syncedAt: nowEpochMilliseconds
                                ),
                                in: db
                            )
                        } else {
                            // A direct-source import must not leave an orphan
                            // cursor behind for the newly followed URL.
                            try FeedSyncStateRepository.delete(rssFeedURLs: [url], in: db)
                        }
                    }
                    result.subscriptions.append(newSubscription)
                    if !item.feedEpisodes.isEmpty {
                        result.addedEpisodeCount += 1
                    }
                }
                guard authGuard?() ?? true else {
                    throw FeedSyncTransactionAbort.staleAuthSession
                }
                return result
            }
        } catch is FeedSyncTransactionAbort {
            return FeedImportApplyResult(abortedByAuth: true)
        }
    }
}
