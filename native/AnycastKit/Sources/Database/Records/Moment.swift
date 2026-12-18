import Foundation
import GRDB

/// Why a moment exists: kept from a transcript line, from an episode
/// summary quote, or imported from the retired v1 moments file.
public enum MomentSource: String, Codable, Equatable, Sendable, CaseIterable {
    case transcript
    case summaryQuote = "summary_quote"
    case migrated
}

/// One owner-scoped moment row. `ownerScope` is the Firebase UID for
/// account-owned rows and the empty string for signed-out local rows; `id` is
/// the canonical lowercase UUID string.
public struct MomentRow: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public static let databaseTableName = "moment"
    public static var primaryKey: [String] { ["ownerScope", "id"] }

    public var ownerScope: String
    public var id: String
    public var enclosureUrl: String
    public var rssFeedUrl: String?
    public var episodeTitle: String
    public var showTitle: String
    public var artworkUrl: String?
    public var startMilliseconds: Int64
    public var endMilliseconds: Int64
    public var quoteText: String
    public var translationText: String?
    public var note: String?
    public var source: String
    public var createdAt: Int64
    public var updatedAt: Int64
    public var deletedAt: Int64?
    public var localRevision: Int64
    public var dirty: Int
    public var syncRejected: Int
    public var syncedAt: Int64?

    public init(
        ownerScope: String,
        id: String,
        enclosureUrl: String,
        rssFeedUrl: String? = nil,
        episodeTitle: String,
        showTitle: String,
        artworkUrl: String? = nil,
        startMilliseconds: Int64,
        endMilliseconds: Int64,
        quoteText: String,
        translationText: String? = nil,
        note: String? = nil,
        source: String,
        createdAt: Int64,
        updatedAt: Int64,
        deletedAt: Int64? = nil,
        localRevision: Int64 = 1,
        dirty: Int = 1,
        syncRejected: Int = 0,
        syncedAt: Int64? = nil
    ) {
        self.ownerScope = ownerScope
        self.id = id
        self.enclosureUrl = enclosureUrl
        self.rssFeedUrl = rssFeedUrl
        self.episodeTitle = episodeTitle
        self.showTitle = showTitle
        self.artworkUrl = artworkUrl
        self.startMilliseconds = startMilliseconds
        self.endMilliseconds = endMilliseconds
        self.quoteText = quoteText
        self.translationText = translationText
        self.note = note
        self.source = source
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.deletedAt = deletedAt
        self.localRevision = localRevision
        self.dirty = dirty
        self.syncRejected = syncRejected
        self.syncedAt = syncedAt
    }

    /// Canonical lowercase UUID string, or nil when `raw` is not a UUID.
    public static func canonicalID(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let uuid = UUID(uuidString: trimmed) else { return nil }
        return uuid.uuidString.lowercased()
    }

    public static func epochMilliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded())
    }

    public static func date(fromEpochMilliseconds milliseconds: Int64) -> Date {
        Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
    }

    public var isActive: Bool { deletedAt == nil }

    public var sourceKind: MomentSource {
        MomentSource(rawValue: source) ?? .transcript
    }

    public var moment: Moment {
        Moment(row: self)
    }
}

/// The UI-facing moment value: the same content in the shape screens and
/// playback actions already use.
public struct Moment: Identifiable, Equatable, Sendable {
    public var id: UUID
    public var enclosureURL: String
    public var rssFeedURL: String?
    public var episodeTitle: String
    public var showTitle: String
    public var artworkURL: String?
    public var startMilliseconds: Int
    public var endMilliseconds: Int
    public var text: String
    public var translation: String?
    public var note: String?
    public var source: MomentSource
    public var createdAt: Date
    public var updatedAt: Date

    public init(
        id: UUID = UUID(),
        enclosureURL: String,
        rssFeedURL: String? = nil,
        episodeTitle: String,
        showTitle: String,
        artworkURL: String? = nil,
        startMilliseconds: Int,
        endMilliseconds: Int? = nil,
        text: String,
        translation: String? = nil,
        note: String? = nil,
        source: MomentSource = .transcript,
        createdAt: Date = Date(),
        updatedAt: Date? = nil
    ) {
        self.id = id
        self.enclosureURL = enclosureURL
        self.rssFeedURL = rssFeedURL
        self.episodeTitle = episodeTitle
        self.showTitle = showTitle
        self.artworkURL = artworkURL
        self.startMilliseconds = startMilliseconds
        let resolvedEnd = endMilliseconds ?? startMilliseconds
        self.endMilliseconds = max(startMilliseconds, resolvedEnd)
        self.text = text
        self.translation = translation
        self.note = note
        self.source = source
        self.createdAt = createdAt
        self.updatedAt = updatedAt ?? createdAt
    }

    public init(row: MomentRow) {
        let uuid = UUID(uuidString: row.id) ?? UUID()
        self.id = uuid
        self.enclosureURL = row.enclosureUrl
        self.rssFeedURL = row.rssFeedUrl
        self.episodeTitle = row.episodeTitle
        self.showTitle = row.showTitle
        self.artworkURL = row.artworkUrl
        self.startMilliseconds = Int(row.startMilliseconds)
        self.endMilliseconds = Int(row.endMilliseconds)
        self.text = row.quoteText
        self.translation = row.translationText
        self.note = row.note
        self.source = row.sourceKind
        self.createdAt = MomentRow.date(fromEpochMilliseconds: row.createdAt)
        self.updatedAt = MomentRow.date(fromEpochMilliseconds: row.updatedAt)
    }

    /// Canonical lowercase UUID string used by the database and sync API.
    public var canonicalID: String { id.uuidString.lowercased() }

    public func asRow(
        ownerScope: String,
        updatedAt: Int64? = nil,
        localRevision: Int64 = 1,
        dirty: Int = 1,
        syncRejected: Int = 0,
        syncedAt: Int64? = nil
    ) -> MomentRow {
        let created = MomentRow.epochMilliseconds(createdAt)
        return MomentRow(
            ownerScope: ownerScope,
            id: canonicalID,
            enclosureUrl: enclosureURL,
            rssFeedUrl: rssFeedURL,
            episodeTitle: episodeTitle,
            showTitle: showTitle,
            artworkUrl: artworkURL,
            startMilliseconds: Int64(startMilliseconds),
            endMilliseconds: Int64(max(startMilliseconds, endMilliseconds)),
            quoteText: text,
            translationText: translation,
            note: note,
            source: source.rawValue,
            createdAt: created,
            updatedAt: updatedAt ?? max(MomentRow.epochMilliseconds(self.updatedAt), created),
            deletedAt: nil,
            localRevision: localRevision,
            dirty: dirty,
            syncRejected: syncRejected,
            syncedAt: syncedAt
        )
    }

    public var asRow: MomentRow { asRow(ownerScope: "", updatedAt: MomentRow.epochMilliseconds(updatedAt)) }
}
