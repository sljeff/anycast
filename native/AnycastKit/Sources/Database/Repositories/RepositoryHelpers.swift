import Foundation
import GRDB

// Repositories: the only path production code takes to the database. Every
// method is `@concurrent` async — SQLite never executes on a @MainActor
// stack (docs/migration/06 §4, 08 §1.1). Rows cross the boundary as
// `Codable & Sendable` values only.

// MARK: - Shared helpers

/// Dynamic `IN (?,?,...)` deletion, chunked well below any SQLite
/// host-parameter ceiling (the old single-statement version sits right at
/// the legacy 999 boundary, docs/migration/01 §8).
func deleteByEnclosureUrls(_ db: Database, table: String, urls: [String]) throws {
    guard !urls.isEmpty else { return }
    for chunk in urls.chunked(maxLength: 500) {
        let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
        try db.execute(
            sql: "DELETE FROM \(table) WHERE enclosureUrl IN (\(placeholders))",
            arguments: StatementArguments(chunk)
        )
    }
}

extension Array {
    func chunked(maxLength: Int) -> [[Element]] {
        guard maxLength > 0 else { return [self] }
        return stride(from: 0, to: count, by: maxLength).map {
            Array(self[$0..<Swift.min($0 + maxLength, count)])
        }
    }
}

/// Returns the old `rssFeedUrl` values that the same-title replacement rule
/// (K13) evicts when `subscription` is written with INSERT OR REPLACE. The
/// caller deletes their sync cursors inside the same transaction.
func displacedSyncStateURLs(for subscription: SubscriptionRow, in db: Database) throws -> [String] {
    guard let title = subscription.title else { return [] }
    let rows = try Row.fetchAll(
        db,
        sql: "SELECT rssFeedUrl FROM subscription WHERE title = ?",
        arguments: [title]
    )
    var urls = Set<String>()
    for row in rows {
        guard let url: String = row["rssFeedUrl"], !url.isEmpty else { continue }
        urls.insert(url)
    }
    if let ownURL = subscription.rssFeedUrl {
        urls.remove(ownURL)
    }
    return urls.sorted()
}
