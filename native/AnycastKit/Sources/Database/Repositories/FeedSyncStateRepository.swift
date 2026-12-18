import Foundation
import GRDB

// MARK: - feedSyncState

public struct FeedSyncStateRepository: Sendable {
    let database: AppDatabase
    init(database: AppDatabase) { self.database = database }

    @concurrent
    public func listAll() async throws -> [FeedSyncStateRow] {
        try await database.queue.read { db in
            try FeedSyncStateRow.fetchAll(db, sql: "SELECT * FROM feedSyncState ORDER BY rssFeedUrl ASC")
        }
    }

    @concurrent
    public func get(rssFeedURL: String) async throws -> FeedSyncStateRow? {
        try await database.queue.read { db in
            try FeedSyncStateRow.fetchOne(
                db,
                sql: "SELECT * FROM feedSyncState WHERE rssFeedUrl = ?",
                arguments: [rssFeedURL]
            )
        }
    }

    @concurrent
    public func upsert(_ row: FeedSyncStateRow) async throws {
        try await database.queue.write { db in
            try Self.upsert(row, in: db)
        }
    }

    @concurrent
    public func delete(
        rssFeedURLs: [String],
        authGuard: (@Sendable () -> Bool)? = nil
    ) async throws {
        try await database.queue.write { db in
            guard authGuard?() ?? true else { return }
            try Self.delete(rssFeedURLs: rssFeedURLs, in: db)
        }
    }

    @concurrent
    public func deleteAll() async throws {
        try await database.queue.write { db in
            try db.execute(sql: "DELETE FROM feedSyncState")
        }
    }

    /// In-transaction upsert used by the Inbox sync merge. The caller owns
    /// the transaction; failures propagate so the whole merge rolls back.
    public static func upsert(_ row: FeedSyncStateRow, in db: Database) throws {
        try row.insert(db, onConflict: .replace)
    }

    /// In-transaction cursor removal for directly-fetched or removed feeds.
    public static func delete(rssFeedURLs: [String], in db: Database) throws {
        guard !rssFeedURLs.isEmpty else { return }
        for chunk in rssFeedURLs.chunked(maxLength: 500) {
            let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
            try db.execute(
                sql: "DELETE FROM feedSyncState WHERE rssFeedUrl IN (\(placeholders))",
                arguments: StatementArguments(chunk)
            )
        }
    }
}
