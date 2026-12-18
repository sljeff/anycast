import Foundation
import GRDB

// MARK: - Subscriptions

public struct SubscriptionRepository: Sendable {
    let database: AppDatabase
    init(database: AppDatabase) { self.database = database }

    /// ORDER BY title ASC under SQLite BINARY collation (uppercase <
    /// lowercase < non-ASCII) — deliberately not localized (05 §2.1 ④).
    @concurrent
    public func listAll() async throws -> [SubscriptionRow] {
        try await database.queue.read { db in
            try SubscriptionRow.fetchAll(db, sql: "SELECT * FROM subscription ORDER BY title ASC")
        }
    }

    @concurrent
    public func get(byRSSFeedURL url: String) async throws -> SubscriptionRow? {
        try await database.queue.read { db in
            try SubscriptionRow.fetchOne(
                db, sql: "SELECT * FROM subscription WHERE rssFeedUrl = ?", arguments: [url]
            )
        }
    }

    /// Batch INSERT OR REPLACE: colliding on rssFeedUrl **or title** replaces
    /// the whole row with a new id (subscription.dart:86-95). Same-title
    /// channels legitimately evict each other (K13); a displaced old
    /// rssFeedUrl's sync cursor is deleted in the same transaction.
    @concurrent
    public func addMany(_ subscriptions: [SubscriptionRow]) async throws {
        let lifecycle = database.subscriptionLifecycle
        try await database.queue.write { db in
            for subscription in subscriptions {
                let displacedURLs = try displacedSyncStateURLs(for: subscription, in: db)
                try subscription.insert(db, onConflict: .replace)
                if let url = subscription.rssFeedUrl, !url.isEmpty {
                    lifecycle.invalidate(url)
                }
                lifecycle.invalidate(displacedURLs)
                if !displacedURLs.isEmpty {
                    try FeedSyncStateRepository.delete(rssFeedURLs: displacedURLs, in: db)
                }
            }
        }
    }

    /// Delete matches EITHER url or title (subscription.dart:97-102).
    /// The matching per-feed sync cursor row is deleted in the same
    /// transaction so no stale cursor outlives its subscription.
    @concurrent
    public func remove(_ subscription: SubscriptionRow) async throws {
        let lifecycle = database.subscriptionLifecycle
        try await database.queue.write { db in
            // rssFeedUrl is nullable in shipped databases; a title-only match
            // must not fail decoding NULL as String.
            let removedRows = try Row.fetchAll(
                db,
                sql: "SELECT rssFeedUrl FROM subscription WHERE rssFeedUrl = ? or title = ?",
                arguments: [subscription.rssFeedUrl, subscription.title]
            )
            let removedURLs: [String] = removedRows.compactMap { row in
                guard let url: String = row["rssFeedUrl"], !url.isEmpty else { return nil }
                return url
            }
            try db.execute(
                sql: "DELETE FROM subscription WHERE rssFeedUrl = ? or title = ?",
                arguments: [subscription.rssFeedUrl, subscription.title]
            )
            var cursorURLs = Set(removedURLs)
            if let ownURL = subscription.rssFeedUrl, !ownURL.isEmpty {
                cursorURLs.insert(ownURL)
            }
            lifecycle.invalidate(Array(cursorURLs))
            try FeedSyncStateRepository.delete(rssFeedURLs: Array(cursorURLs), in: db)
        }
    }
}
