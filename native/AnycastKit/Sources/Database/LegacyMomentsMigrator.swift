import CryptoKit
import Foundation
import GRDB

public enum LegacyMomentsImportDisposition: String, Equatable, Sendable {
    case complete
    case partial
}

public enum LegacyMomentsRecovery: Equatable, Sendable {
    case unreadablePreserved(URL?)
    case partialImportPreserved(importedCount: Int, archivedURL: URL?)
    case archiveRetryPending(URL?)
}

/// Result of one receipt-guarded import attempt for the retired v1
/// `moments.json` file.
public struct LegacyMomentsMigrationOutcome: Equatable, Sendable {
    public enum Kind: String, Equatable, Sendable {
        case noFile
        case imported
        case receiptMatched
        case partialImport
        case unreadable
    }

    public let kind: Kind
    public let importedCount: Int
    public let archivedURL: URL?
    public let archiveFailed: Bool
    public let disposition: LegacyMomentsImportDisposition?

    public init(
        kind: Kind,
        importedCount: Int,
        archivedURL: URL?,
        archiveFailed: Bool,
        disposition: LegacyMomentsImportDisposition? = nil
    ) {
        self.kind = kind
        self.importedCount = importedCount
        self.archivedURL = archivedURL
        self.archiveFailed = archiveFailed
        self.disposition = disposition
    }

    public var recovery: LegacyMomentsRecovery? {
        switch kind {
        case .unreadable:
            return .unreadablePreserved(archivedURL)
        case .partialImport:
            return .partialImportPreserved(importedCount: importedCount, archivedURL: archivedURL)
        case .imported, .receiptMatched:
            return archiveFailed ? .archiveRetryPending(archivedURL) : nil
        case .noFile:
            return nil
        }
    }
}

/// Imports the legacy v1 `{"version": 1, "moments": [...]}` file into the
/// SQLite `moment` table under the signed-out scope.
///
/// The raw file fingerprint is stored as a device-level receipt in the same
/// transaction as the rows, together with per-digest disposition, imported
/// row IDs, and the archive destination/pending state. Once committed, the
/// source file is renamed aside; a crash or failed rename leaves the pending
/// state so a retry archives without re-inserting. Existing anonymous rows
/// (including edited rows and tombstones) are never overwritten. Unreadable,
/// newer-version, conflicting, or partially invalid files are preserved as
/// `moments.unreadable-<timestamp>.json` without overwriting earlier files.
public struct LegacyMomentsMigrator: Sendable {
    public static let receiptKey = "legacy_moments_import_receipt"
    public static let dispositionKeyPrefix = "legacy_moments_import_disposition:"
    public static let idsKeyPrefix = "legacy_moments_import_ids:"
    public static let ownerKeyPrefix = "legacy_moments_import_owner:"
    public static let archiveKeyPrefix = "legacy_moments_import_archive:"
    public static let archivePendingKeyPrefix = "legacy_moments_import_archive_pending:"

    private let database: AppDatabase
    private let fileURL: URL
    private let now: @Sendable () -> Date
    private let moveItem: @Sendable (URL, URL) throws -> Void

    public init(
        database: AppDatabase,
        fileURL: URL,
        now: @escaping @Sendable () -> Date = Date.init,
        moveItem: (@Sendable (URL, URL) throws -> Void)? = nil
    ) {
        self.database = database
        self.fileURL = fileURL
        self.now = now
        self.moveItem = moveItem ?? { source, destination in
            try FileManager.default.moveItem(at: source, to: destination)
        }
    }

    public static func fingerprint(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    @discardableResult
    public func migrate() async throws -> LegacyMomentsMigrationOutcome {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: fileURL.path) else {
            return LegacyMomentsMigrationOutcome(
                kind: .noFile, importedCount: 0, archivedURL: nil, archiveFailed: false
            )
        }

        let data = try Data(contentsOf: fileURL)
        let digest = Self.fingerprint(of: data)
        let parsed = Self.parse(data)

        switch parsed {
        case .unreadable:
            let archive = archiveSource(preferredTarget: nil, prefix: "moments.unreadable-")
            return LegacyMomentsMigrationOutcome(
                kind: .unreadable,
                importedCount: 0,
                archivedURL: archive.url,
                archiveFailed: archive.failed
            )

        case let .rows(rows, invalidCount):
            let momentRows = rows
            let transaction = try await database.queue.write { db -> ImportTransaction in
                let existing = try String.fetchOne(
                    db,
                    sql: "SELECT value FROM syncState WHERE key = ?",
                    arguments: [Self.receiptKey]
                )
                let storedDisposition = try Self.storedDisposition(db: db, digest: digest)
                let storedArchive = try String.fetchOne(
                    db,
                    sql: "SELECT value FROM syncState WHERE key = ?",
                    arguments: [Self.archiveKeyPrefix + digest]
                )
                let storedPending = try Bool.fetchOne(
                    db,
                    sql: "SELECT EXISTS(SELECT 1 FROM syncState WHERE key = ?)",
                    arguments: [Self.archivePendingKeyPrefix + digest]
                ) ?? false

                if existing == digest {
                    let disposition = storedDisposition ?? .partial
                    var targetName = storedArchive
                    if targetName == nil {
                        let prefix = disposition == .complete ? "moments.migrated-" : "moments.unreadable-"
                        targetName = uniqueArchiveFilename(prefix: prefix)
                        try Self.upsertSyncState(
                            db,
                            key: Self.dispositionKeyPrefix + digest,
                            value: disposition.rawValue
                        )
                        try Self.upsertSyncState(
                            db,
                            key: Self.archiveKeyPrefix + digest,
                            value: targetName!
                        )
                        try Self.upsertSyncState(
                            db,
                            key: Self.archivePendingKeyPrefix + digest,
                            value: "1"
                        )
                    }
                    return ImportTransaction(
                        receiptMatched: true,
                        insertedCount: 0,
                        disposition: disposition,
                        archiveTarget: targetName!,
                        archivePending: storedPending || storedArchive == nil
                    )
                }

                var insertedIDs: [String] = []
                var conflicts = 0
                for row in momentRows {
                    let exists = try Bool.fetchOne(
                        db,
                        sql: "SELECT EXISTS(SELECT 1 FROM moment WHERE ownerScope = '' AND id = ?)",
                        arguments: [row.id]
                    ) ?? false
                    if exists {
                        conflicts += 1
                        continue
                    }
                    try row.insert(db)
                    insertedIDs.append(row.id)
                }
                let disposition: LegacyMomentsImportDisposition =
                    invalidCount == 0 && conflicts == 0 ? .complete : .partial
                let prefix = disposition == .complete ? "moments.migrated-" : "moments.unreadable-"
                let targetName = uniqueArchiveFilename(prefix: prefix)
                let idsJSON = String(
                    data: try JSONEncoder().encode(insertedIDs),
                    encoding: .utf8
                ) ?? "[]"

                try Self.upsertSyncState(db, key: Self.receiptKey, value: digest)
                try Self.upsertSyncState(
                    db,
                    key: Self.dispositionKeyPrefix + digest,
                    value: disposition.rawValue
                )
                try Self.upsertSyncState(
                    db,
                    key: Self.idsKeyPrefix + digest,
                    value: idsJSON
                )
                try Self.upsertSyncState(
                    db,
                    key: Self.archiveKeyPrefix + digest,
                    value: targetName
                )
                try Self.upsertSyncState(
                    db,
                    key: Self.archivePendingKeyPrefix + digest,
                    value: "1"
                )
                return ImportTransaction(
                    receiptMatched: false,
                    insertedCount: insertedIDs.count,
                    disposition: disposition,
                    archiveTarget: targetName,
                    archivePending: true
                )
            }

            let targetURL = fileURL.deletingLastPathComponent()
                .appendingPathComponent(transaction.archiveTarget)
            let sourceExists = FileManager.default.fileExists(atPath: fileURL.path)
            if sourceExists || transaction.archivePending {
                let archive = archiveSource(
                    preferredTarget: targetURL,
                    prefix: transaction.disposition == .complete
                        ? "moments.migrated-"
                        : "moments.unreadable-"
                )
                if let archived = archive.url {
                    try await markArchiveMoved(
                        digest: digest,
                        filename: archived.lastPathComponent
                    )
                    return LegacyMomentsMigrationOutcome(
                        kind: transaction.receiptMatched
                            ? .receiptMatched
                            : (transaction.disposition == .partial ? .partialImport : .imported),
                        importedCount: transaction.insertedCount,
                        archivedURL: archived,
                        archiveFailed: false,
                        disposition: transaction.disposition
                    )
                }
                if transaction.receiptMatched, FileManager.default.fileExists(atPath: targetURL.path) {
                    // Another concurrent import moved the source; the target
                    // is already in place, so clear the pending marker.
                    try await markArchiveMoved(
                        digest: digest,
                        filename: targetURL.lastPathComponent
                    )
                    return LegacyMomentsMigrationOutcome(
                        kind: .receiptMatched,
                        importedCount: 0,
                        archivedURL: targetURL,
                        archiveFailed: false,
                        disposition: transaction.disposition
                    )
                }
                return LegacyMomentsMigrationOutcome(
                    kind: transaction.receiptMatched
                        ? .receiptMatched
                        : (transaction.disposition == .partial ? .partialImport : .imported),
                    importedCount: transaction.insertedCount,
                    archivedURL: nil,
                    archiveFailed: archive.failed,
                    disposition: transaction.disposition
                )
            }

            let existingArchive = FileManager.default.fileExists(atPath: targetURL.path) ? targetURL : nil
            return LegacyMomentsMigrationOutcome(
                kind: transaction.receiptMatched ? .receiptMatched : .imported,
                importedCount: transaction.insertedCount,
                archivedURL: existingArchive,
                archiveFailed: false,
                disposition: transaction.disposition
            )
        }
    }

    // MARK: - Transaction helpers

    private struct ImportTransaction {
        let receiptMatched: Bool
        let insertedCount: Int
        let disposition: LegacyMomentsImportDisposition
        let archiveTarget: String
        let archivePending: Bool
    }

    private static func storedDisposition(
        db: Database,
        digest: String
    ) throws -> LegacyMomentsImportDisposition? {
        let raw = try String.fetchOne(
            db,
            sql: "SELECT value FROM syncState WHERE key = ?",
            arguments: [dispositionKeyPrefix + digest]
        )
        guard let raw else { return nil }
        return LegacyMomentsImportDisposition(rawValue: raw)
    }

    private static func upsertSyncState(_ db: Database, key: String, value: String) throws {
        try db.execute(
            sql: """
            INSERT INTO syncState (key, value) VALUES (?, ?)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value
            """,
            arguments: [key, value]
        )
    }

    private func markArchiveMoved(digest: String, filename: String) async throws {
        try await database.queue.write { db in
            try Self.upsertSyncState(
                db,
                key: Self.archiveKeyPrefix + digest,
                value: filename
            )
            try db.execute(
                sql: "DELETE FROM syncState WHERE key = ?",
                arguments: [Self.archivePendingKeyPrefix + digest]
            )
        }
    }

    // MARK: - Parsing

    private enum Parsed {
        case unreadable
        case rows([MomentRow], invalidCount: Int)
    }

    /// Exact v1 file shape, including `millisecondsSince1970` dates.
    private struct LegacyMoment: Decodable {
        let id: UUID
        let enclosureURL: String
        let rssFeedURL: String?
        let episodeTitle: String
        let showTitle: String
        let artworkURL: String?
        let startMilliseconds: Int
        let text: String
        let translation: String?
        /// Decoded as the raw JSON milliseconds number so the original
        /// epoch-millisecond value is preserved without Date round-trip loss.
        let createdAt: Double

        enum CodingKeys: String, CodingKey {
            case id
            case enclosureURL
            case rssFeedURL
            case episodeTitle
            case showTitle
            case artworkURL
            case startMilliseconds
            case text
            case translation
            case createdAt
        }
    }

    private static func isExactVersionOne(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber else { return false }
        guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return false }
        let double = number.doubleValue
        guard double.isFinite, double == 1.0 else { return false }
        return double.truncatingRemainder(dividingBy: 1) == 0 && number.intValue == 1
    }

    /// Converts a finite epoch-millisecond value to an integer with generous
    /// headroom below the exact integer range of Double, avoiding overflow
    /// traps from out-of-range JSON numbers.
    private static func checkedEpochMilliseconds(_ raw: Double) -> Int64? {
        guard raw.isFinite else { return nil }
        let rounded = raw.rounded()
        let safeLimit = 9_007_199_254_740_991.0 // 2^53 - 1
        guard abs(rounded) <= safeLimit else { return nil }
        return Int64(rounded)
    }

    private static func parse(_ data: Data) -> Parsed {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              isExactVersionOne(root["version"]),
              let rawMoments = root["moments"] as? [Any]
        else {
            return .unreadable
        }

        let decoder = JSONDecoder()
        var valid: [MomentRow] = []
        var invalid = 0
        for element in rawMoments {
            guard JSONSerialization.isValidJSONObject(element),
                  let elementData = try? JSONSerialization.data(withJSONObject: element),
                  let moment = try? decoder.decode(LegacyMoment.self, from: elementData),
                  let created = checkedEpochMilliseconds(moment.createdAt)
            else {
                invalid += 1
                continue
            }
            let start = Int64(moment.startMilliseconds)
            valid.append(MomentRow(
                ownerScope: "",
                id: moment.id.uuidString.lowercased(),
                enclosureUrl: moment.enclosureURL,
                rssFeedUrl: moment.rssFeedURL,
                episodeTitle: moment.episodeTitle,
                showTitle: moment.showTitle,
                artworkUrl: moment.artworkURL,
                startMilliseconds: start,
                endMilliseconds: start,
                quoteText: moment.text,
                translationText: moment.translation,
                note: nil,
                source: MomentSource.migrated.rawValue,
                createdAt: created,
                updatedAt: created,
                deletedAt: nil,
                localRevision: 1,
                dirty: 1,
                syncRejected: 0,
                syncedAt: nil
            ))
        }
        if invalid > 0 && valid.isEmpty {
            return .unreadable
        }
        return .rows(valid, invalidCount: invalid)
    }

    // MARK: - Archiving

    private func uniqueArchiveFilename(prefix: String) -> String {
        let directory = fileURL.deletingLastPathComponent()
        let stamp = Int64((now().timeIntervalSince1970 * 1_000).rounded())
        let fileManager = FileManager.default
        var suffix = 0
        while true {
            let name = suffix == 0
                ? "\(prefix)\(stamp).json"
                : "\(prefix)\(stamp)-\(suffix).json"
            if !fileManager.fileExists(atPath: directory.appendingPathComponent(name).path) {
                return name
            }
            suffix += 1
        }
    }

    private func archiveSource(
        preferredTarget: URL?,
        prefix: String
    ) -> (url: URL?, failed: Bool) {
        let fileManager = FileManager.default
        let source = fileURL
        guard fileManager.fileExists(atPath: source.path) else {
            return (nil, false)
        }
        let directory = source.deletingLastPathComponent()
        let stamp = Int64((now().timeIntervalSince1970 * 1_000).rounded())
        var candidates: [URL] = []
        if let preferredTarget {
            candidates.append(preferredTarget)
        }
        for suffix in 0..<8 {
            let name = suffix == 0
                ? "\(prefix)\(stamp).json"
                : "\(prefix)\(stamp)-\(suffix).json"
            let candidate = directory.appendingPathComponent(name)
            if !candidates.contains(candidate) {
                candidates.append(candidate)
            }
        }
        for destination in candidates {
            if fileManager.fileExists(atPath: destination.path) { continue }
            do {
                try moveItem(source, destination)
                return (destination, false)
            } catch {
                if !fileManager.fileExists(atPath: source.path) {
                    // Another concurrent import already moved the source.
                    return (nil, false)
                }
                if fileManager.fileExists(atPath: destination.path) {
                    continue
                }
                return (nil, true)
            }
        }
        return (nil, true)
    }
}
