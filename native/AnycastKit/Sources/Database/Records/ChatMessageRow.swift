import Foundation
import GRDB

/// One persisted Ask AI message. `enclosureUrl` is the episode thread key;
/// `position` is the stable zero-based sequence within that thread. Assistant
/// rows keep the raw machine `finish` (nil while generating) and the optional
/// upstream `finishReason`; human rows leave both NULL.
public struct ChatMessageRow: Codable, Sendable, Equatable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "chatMessage"

    public var id: String
    public var enclosureUrl: String
    public var position: Int
    public var author: String
    public var createdAt: Int64
    public var text: String
    public var deliveryState: String
    public var finish: String?
    public var finishReason: String?

    public init(
        id: String,
        enclosureUrl: String,
        position: Int,
        author: String,
        createdAt: Int64,
        text: String,
        deliveryState: String,
        finish: String? = nil,
        finishReason: String? = nil
    ) {
        self.id = id
        self.enclosureUrl = enclosureUrl
        self.position = position
        self.author = author
        self.createdAt = createdAt
        self.text = text
        self.deliveryState = deliveryState
        self.finish = finish
        self.finishReason = finishReason
    }
}
