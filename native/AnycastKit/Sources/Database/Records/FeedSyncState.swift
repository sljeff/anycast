import Foundation
import GRDB

/// Per-feed sync cursor persisted after a successful server sync round.
/// The primary key is the subscription's `rssFeedUrl`; removing the
/// subscription removes this row in the same transaction.
public struct FeedSyncStateRow: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "feedSyncState"

    public var rssFeedUrl: String
    public var feedId: String
    public var syncCursor: String
    /// Unix milliseconds of the last applied server answer.
    public var syncedAt: Int64

    public init(rssFeedUrl: String, feedId: String, syncCursor: String, syncedAt: Int64) {
        self.rssFeedUrl = rssFeedUrl
        self.feedId = feedId
        self.syncCursor = syncCursor
        self.syncedAt = syncedAt
    }
}
