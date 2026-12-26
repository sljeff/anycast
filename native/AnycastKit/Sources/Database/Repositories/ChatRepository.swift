import Foundation
import GRDB

/// Device-local SQLite persistence for Ask AI threads. Every method is
/// `@concurrent` async so SQLite never executes on a @MainActor stack.
public struct ChatRepository: Sendable {
    let database: AppDatabase

    init(database: AppDatabase) {
        self.database = database
    }

    /// Loads one episode's messages in stable thread order.
    @concurrent
    public func loadMessages(enclosureURL: String) async throws -> [ChatMessageRow] {
        try await database.queue.read { db in
            try ChatMessageRow.fetchAll(
                db,
                sql: """
                SELECT * FROM chatMessage
                WHERE enclosureUrl = ?
                ORDER BY position ASC, id ASC
                """,
                arguments: [enclosureURL]
            )
        }
    }

    /// Inserts or updates one message row. Position conflicts with another row
    /// are left to the caller's ordered writer and surface as database errors.
    @concurrent
    public func upsert(_ row: ChatMessageRow) async throws {
        try await database.queue.write { db in
            try Self.upsert(row, in: db)
        }
    }

    /// Atomically removes `deletingIDs` before upserting `rows` in one
    /// transaction. Used for ordered conversation mutations such as resend or
    /// New chat replacement, where the removed placeholder/failed row and the
    /// newly appended pair must never be observed separately.
    @concurrent
    public func apply(
        upserting rows: [ChatMessageRow],
        deletingIDs: [String] = []
    ) async throws {
        guard !rows.isEmpty || !deletingIDs.isEmpty else { return }
        try await database.queue.write { db in
            for id in deletingIDs {
                try db.execute(
                    sql: "DELETE FROM chatMessage WHERE id = ?",
                    arguments: [id]
                )
            }
            for row in rows {
                try Self.upsert(row, in: db)
            }
        }
    }

    /// Removes every message belonging to one episode thread.
    @concurrent
    public func deleteMessages(enclosureURL: String) async throws {
        try await database.queue.write { db in
            try db.execute(
                sql: "DELETE FROM chatMessage WHERE enclosureUrl = ?",
                arguments: [enclosureURL]
            )
        }
    }

    /// Removes all local chat history (permanent account deletion).
    @concurrent
    public func deleteAll() async throws {
        try await database.queue.write { db in
            try db.execute(sql: "DELETE FROM chatMessage")
        }
    }

    /// Counts rows, optionally restricted to one episode thread.
    @concurrent
    public func count(enclosureURL: String? = nil) async throws -> Int {
        try await database.queue.read { db in
            if let enclosureURL {
                return try Int.fetchOne(
                    db,
                    sql: "SELECT COUNT(*) FROM chatMessage WHERE enclosureUrl = ?",
                    arguments: [enclosureURL]
                ) ?? 0
            }
            return try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM chatMessage") ?? 0
        }
    }

    /// In-transaction upsert for callers that own the surrounding write.
    public static func upsert(_ row: ChatMessageRow, in db: Database) throws {
        try db.execute(
            sql: """
            INSERT INTO chatMessage
              (id, enclosureUrl, position, author, createdAt, text, deliveryState, finish, finishReason)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
              enclosureUrl = excluded.enclosureUrl,
              position = excluded.position,
              author = excluded.author,
              createdAt = excluded.createdAt,
              text = excluded.text,
              deliveryState = excluded.deliveryState,
              finish = excluded.finish,
              finishReason = excluded.finishReason
            """,
            arguments: [
                row.id, row.enclosureUrl, row.position, row.author, row.createdAt,
                row.text, row.deliveryState, row.finish, row.finishReason,
            ]
        )
    }
}
