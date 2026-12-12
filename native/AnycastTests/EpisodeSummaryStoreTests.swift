import Foundation
import Testing
@testable import AnycastKit

/// The file-backed gzip summary cache: per-episode/per-language isolation,
/// safe filenames, and cleanup when the grounding transcript is deleted.
struct EpisodeSummaryStoreTests {

    private func makeDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("summary-store-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func payload(
        language: String = "zh",
        tldr: String = "A short take.",
        episodeKey: String = "episode-key"
    ) -> V2SummaryPayload {
        V2SummaryPayload(
            episodeKey: episodeKey,
            language: language,
            sourceLanguage: "en",
            model: "deepinfra/test",
            promptVersion: 1,
            generatedAt: "2026-12-12T00:00:00.000Z",
            tldr: tldr,
            overview: "An overview.",
            chapters: [
                V2SummaryChapter(title: "Intro", summary: "Starts.", startSeconds: 0, endSeconds: 60)
            ],
            takeaways: [
                V2SummaryTakeaway(title: "Point", detail: "Detail.", timestampSeconds: 30)
            ],
            quotes: [
                V2SummaryQuote(text: "Quote", originalText: nil, timestampSeconds: 45)
            ]
        )
    }

    @Test("Save/load round-trips gzipped JSON and writes a real .json.gz file")
    func roundTrip() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = EpisodeSummaryStore(directory: directory)
        let url = "https://example.test/ep.mp3"
        let value = payload()

        try await store.save(value, forEnclosureURL: url, language: "zh")
        let loaded = await store.load(forEnclosureURL: url, language: "zh")
        #expect(loaded == value)

        let key = APIClient.episodeKey(forEnclosureURL: url)
        let fileURL = directory.appendingPathComponent("\(key)_zh.json.gz")
        #expect(FileManager.default.fileExists(atPath: fileURL.path))
        let bytes = try Data(contentsOf: fileURL)
        #expect(bytes.prefix(2) == Data([0x1F, 0x8B]), "the file is standard gzip")
    }

    @Test("Languages are isolated for the same episode")
    func languageIsolation() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = EpisodeSummaryStore(directory: directory)
        let url = "https://example.test/ep.mp3"

        try await store.save(payload(language: "en", tldr: "English"), forEnclosureURL: url, language: "en")
        try await store.save(payload(language: "zh", tldr: "中文"), forEnclosureURL: url, language: "zh")

        #expect(await store.load(forEnclosureURL: url, language: "en")?.tldr == "English")
        #expect(await store.load(forEnclosureURL: url, language: "zh")?.tldr == "中文")

        // Removing one language leaves the other.
        await store.remove(forEnclosureURL: url, language: "en")
        #expect(await store.load(forEnclosureURL: url, language: "en") == nil)
        #expect(await store.load(forEnclosureURL: url, language: "zh")?.tldr == "中文")
    }

    @Test("removeAll clears every language for one episode and leaves other episodes")
    func removeAllScopesToEpisode() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = EpisodeSummaryStore(directory: directory)
        let url = "https://example.test/ep.mp3"
        let other = "https://example.test/other.mp3"

        try await store.save(payload(language: "en"), forEnclosureURL: url, language: "en")
        try await store.save(payload(language: "zh"), forEnclosureURL: url, language: "zh")
        try await store.save(payload(language: "zh", tldr: "Other"), forEnclosureURL: other, language: "zh")

        await store.removeAll(forEnclosureURL: url)
        #expect(await store.load(forEnclosureURL: url, language: "en") == nil)
        #expect(await store.load(forEnclosureURL: url, language: "zh") == nil)
        #expect(await store.load(forEnclosureURL: other, language: "zh")?.tldr == "Other")
    }

    @Test("Missing and corrupt files load as nil")
    func missingAndCorrupt() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = EpisodeSummaryStore(directory: directory)
        let url = "https://example.test/ep.mp3"

        #expect(await store.load(forEnclosureURL: url, language: "en") == nil)

        let key = APIClient.episodeKey(forEnclosureURL: url)
        try Data("not gzip".utf8).write(
            to: directory.appendingPathComponent("\(key)_en.json.gz")
        )
        #expect(await store.load(forEnclosureURL: url, language: "en") == nil)
    }

    @Test("Path-traversal language values are rejected safely")
    func rejectsUnsafeLanguage() async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = EpisodeSummaryStore(directory: directory)
        let url = "https://example.test/ep.mp3"

        for language in ["../escape", "a/b", "a.b", "a b", "", ".."] {
            do {
                try await store.save(payload(), forEnclosureURL: url, language: language)
                Issue.record("expected invalidLanguage for \(language)")
            } catch let error as EpisodeSummaryStore.StoreError {
                #expect(error == .invalidLanguage)
            } catch {
                Issue.record("unexpected error for \(language): \(error)")
            }
            #expect(await store.load(forEnclosureURL: url, language: language) == nil)
            await store.remove(forEnclosureURL: url, language: language)
        }
        #expect(!FileManager.default.fileExists(
            atPath: directory.deletingLastPathComponent().appendingPathComponent("escape").path
        ))
        // A canonical Chinese variant is still a safe filename component.
        try await store.save(payload(), forEnclosureURL: url, language: "zh_hant")
        #expect(await store.load(forEnclosureURL: url, language: "zh_hant") != nil)
    }

    @Test("Deleting a transcript removes its cached summaries")
    func transcriptDeletionClearsSummaries() async throws {
        let databaseDirectory = try makeDirectory()
        let summaryDirectory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: summaryDirectory) }

        let database = try await AppDatabase.openAt(
            databaseDirectory.appendingPathComponent("anycast.db")
        )
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }

        let store = EpisodeSummaryStore(directory: summaryDirectory)
        let repository = database.subtitleRepository(summaryStore: store)
        let url = "https://example.test/ep.mp3"
        let other = "https://example.test/other.mp3"

        try await repository.insert(SubtitleRow(
            enclosureUrl: url,
            status: "succeeded",
            subtitle: SubtitleSegment.encode([SubtitleSegment(start: 0, end: 4, text: "Hi")]),
            language: "en"
        ))
        try await store.save(payload(language: "en"), forEnclosureURL: url, language: "en")
        try await store.save(payload(language: "zh"), forEnclosureURL: url, language: "zh")
        try await store.save(payload(language: "en"), forEnclosureURL: other, language: "en")

        try await repository.delete(byEnclosureURL: url)

        #expect(await store.load(forEnclosureURL: url, language: "en") == nil)
        #expect(await store.load(forEnclosureURL: url, language: "zh") == nil)
        #expect(await store.load(forEnclosureURL: other, language: "en") != nil,
                "another episode's summaries must survive")
    }

    @Test("Re-transcribing an episode invalidates its cached summaries")
    func saveV2PayloadInvalidatesSummaries() async throws {
        let databaseDirectory = try makeDirectory()
        let summaryDirectory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: summaryDirectory) }

        let database = try await AppDatabase.openAt(
            databaseDirectory.appendingPathComponent("anycast.db")
        )
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }

        let store = EpisodeSummaryStore(directory: summaryDirectory)
        let repository = database.subtitleRepository(summaryStore: store)
        let url = "https://example.test/ep.mp3"
        let other = "https://example.test/other.mp3"

        try await store.save(payload(language: "en"), forEnclosureURL: url, language: "en")
        try await store.save(payload(language: "zh"), forEnclosureURL: url, language: "zh")
        try await store.save(payload(language: "en"), forEnclosureURL: other, language: "en")

        let transcript = V2TranscriptPayload(
            engine: "cohere-transcribe-2.0",
            granularity: .line,
            detectedLanguage: "en",
            duration: 4,
            segments: [
                V2TranscriptSegment(id: 0, start: 0, end: 4, text: "Fresh transcript")
            ]
        )
        try await repository.saveV2Payload(transcript, forEnclosureURL: url)

        #expect(await store.load(forEnclosureURL: url, language: "en") == nil,
                "an overwritten transcript invalidates its summaries")
        #expect(await store.load(forEnclosureURL: url, language: "zh") == nil)
        #expect(await store.load(forEnclosureURL: other, language: "en") != nil,
                "another episode's summaries must survive")
        let stored = try await repository.get(byEnclosureURL: url)
        #expect(stored?.segments?.first?.text == "Fresh transcript")
    }
}
