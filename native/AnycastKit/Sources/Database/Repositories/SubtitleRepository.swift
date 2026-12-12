import Foundation
import GRDB

// MARK: - Subtitles

public struct SubtitleRepository: Sendable {
    let database: AppDatabase
    let wordStore: TranscriptWordStore?
    /// Cached summaries derived from this transcript; deleted alongside it.
    let summaryStore: EpisodeSummaryStore?

    init(
        database: AppDatabase,
        wordStore: TranscriptWordStore? = nil,
        summaryStore: EpisodeSummaryStore? = nil
    ) {
        self.database = database
        self.wordStore = wordStore
        self.summaryStore = summaryStore
    }

    @concurrent
    public func get(byEnclosureURL url: String) async throws -> SubtitleRow? {
        try await database.queue.read { db in
            try SubtitleRow.fetchOne(
                db, sql: "SELECT * FROM subtitle WHERE enclosureUrl = ?", arguments: [url]
            )
        }
    }

    /// Which of `urls` have a succeeded transcript — one batched read.
    @concurrent
    public func enclosureURLs(in urls: [String]) async throws -> Set<String> {
        guard !urls.isEmpty else { return [] }
        return try await database.queue.read { db in
            var found = Set<String>()
            for chunk in urls.chunked(maxLength: 500) {
                let placeholders = Array(repeating: "?", count: chunk.count).joined(separator: ",")
                found.formUnion(try String.fetchAll(
                    db,
                    sql: "SELECT enclosureUrl FROM subtitle WHERE status = 'succeeded' AND enclosureUrl IN (\(placeholders))",
                    arguments: StatementArguments(chunk)
                ))
            }
            return found
        }
    }

    /// Loads the gzipped V2 word-level payload referenced by `row`, or nil when
    /// absent / legacy line-level.
    @concurrent
    public func loadWordPayload(for row: SubtitleRow) async -> V2TranscriptPayload? {
        guard let wordStore, let path = row.wordPayloadPath, !path.isEmpty else { return nil }
        return await wordStore.load(relativePath: path)
    }

    /// url → status map for the polling set (subtitle.dart `list`).
    @concurrent
    public func listStatuses() async throws -> [String: String] {
        try await database.queue.read { db in
            var result: [String: String] = [:]
            for row in try Row.fetchAll(db, sql: "SELECT enclosureUrl, status FROM subtitle") {
                if let url = row["enclosureUrl"] as String?, let status = row["status"] as String? {
                    result[url] = status
                }
            }
            return result
        }
    }

    /// The 1.2.1+38 insert gate (subtitle.dart:68-75 in the baseline): a row
    /// persists only when it carries a usable payload (non-empty subtitle
    /// that is not the literal "null", plus a language). The baseline keeps
    /// only complete `succeeded` rows; a rejected write is a no-op, not an
    /// error. (A 2026-07 unreleased Flutter-line change started persisting
    /// processing rows; it is not part of the shipped baseline and is not
    /// ported.)
    @concurrent
    public func insert(_ row: SubtitleRow) async throws {
        try await database.queue.write { db in
            guard let subtitle = row.subtitle,
                  !subtitle.isEmpty,
                  subtitle != "null",
                  row.language != nil
            else { return }
            var copy = row
            copy.id = nil
            try copy.insert(db, onConflict: .replace)
        }
    }

    /// Persists a V2 transcript payload: writes the gzipped word-level file
    /// when `granularity == .word` and a `wordStore` is configured, then
    /// upserts the compact line-level `subtitle` row with V2 metadata. Cleans
    /// up any superseded `.json.gz` file on overwrite or newly written file on
    /// database failure so disk storage stays in sync with SQLite.
    @concurrent
    public func saveV2Payload(_ payload: V2TranscriptPayload, forEnclosureURL url: String) async throws {
        guard let language = payload.resolvedLanguage else { return }
        let lineJSON = SubtitleSegment.encode(payload.subtitleSegments)
        guard !lineJSON.isEmpty, lineJSON != "null" else { return }

        let existingWordPath = try? await database.queue.read { db in
            try String.fetchOne(
                db, sql: "SELECT wordPayloadPath FROM subtitle WHERE enclosureUrl = ?", arguments: [url]
            )
        }

        var wordPath: String?
        if payload.granularity == .word, let wordStore {
            wordPath = try? await wordStore.save(payload, forEnclosureURL: url)
        }

        let row = SubtitleRow(
            enclosureUrl: url,
            status: "succeeded",
            subtitle: lineJSON,
            language: language,
            summary: nil,
            engine: payload.engine,
            granularity: payload.granularity.rawValue,
            payloadVersion: payload.schemaVersion,
            wordPayloadPath: wordPath
        )
        do {
            try await insert(row)
        } catch {
            if let wordStore, let wordPath, !wordPath.isEmpty, wordPath != existingWordPath {
                await wordStore.remove(relativePath: wordPath)
            }
            throw error
        }
        if let wordStore, let existingWordPath, !existingWordPath.isEmpty, existingWordPath != wordPath {
            await wordStore.remove(relativePath: existingWordPath)
        }
        // Summaries were generated from the previous transcript; a new
        // payload (re-transcription or V1→V2 upgrade) invalidates every
        // language so the sheet can never serve a permanently stale cache.
        await summaryStore?.removeAll(forEnclosureURL: url)
    }

    @concurrent
    public func delete(byEnclosureURL url: String) async throws {
        let wordPath = try await database.queue.write { db -> String? in
            let existingPath = try String.fetchOne(
                db, sql: "SELECT wordPayloadPath FROM subtitle WHERE enclosureUrl = ?", arguments: [url]
            )
            try db.execute(sql: "DELETE FROM subtitle WHERE enclosureUrl = ?", arguments: [url])
            return existingPath
        }
        if let wordStore, let wordPath, !wordPath.isEmpty {
            await wordStore.remove(relativePath: wordPath)
        }
        // The summaries were generated from this transcript; without it they
        // can never be refreshed consistently, so drop every language.
        await summaryStore?.removeAll(forEnclosureURL: url)
    }
}
