import Foundation
import GRDB

// MARK: - Translations

public struct TranslationRepository: Sendable {
    let database: AppDatabase
    init(database: AppDatabase) { self.database = database }

    /// Looked up by (enclosureUrl, language), but only enclosureUrl is
    /// unique: writing another language replaces the row (K15).
    @concurrent
    public func get(byEnclosureURL url: String, language: String) async throws -> TranslationRow? {
        try await database.queue.read { db in
            try TranslationRow.fetchOne(
                db,
                sql: "SELECT * FROM translation WHERE enclosureUrl = ? AND language = ?",
                arguments: [url, language]
            )
        }
    }

    /// Which of `urls` have a succeeded translation — one batched read.
    @concurrent
    public func enclosureURLs(in urls: [String]) async throws -> Set<String> {
        guard !urls.isEmpty else { return [] }
        return try await database.queue.read { db in
            var found = Set<String>()
            for chunk in urls.chunked(maxLength: 500) {
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                found.formUnion(try String.fetchAll(
                    db,
                    sql: "SELECT enclosureUrl FROM translation WHERE status = 'succeeded' AND enclosureUrl IN (\(placeholders))",
                    arguments: StatementArguments(chunk)
                ))
            }
            return found
        }
    }

    @concurrent
    public func insert(_ row: TranslationRow) async throws {
        try await database.queue.write { db in
            var copy = row
            copy.id = nil
            try copy.insert(db, onConflict: .replace)
        }
    }

    @concurrent
    public func delete(byEnclosureURL url: String) async throws {
        try await database.queue.write { db in
            try db.execute(sql: "DELETE FROM translation WHERE enclosureUrl = ?", arguments: [url])
        }
    }
}
