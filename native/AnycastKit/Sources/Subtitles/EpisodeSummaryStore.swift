import Foundation

/// File-backed gzipped JSON store for V2 episode summaries
/// (`Application Support/Summaries/<sha256>_<language>.json.gz`).
///
/// Summaries are derived data that can always be regenerated, so they live
/// outside SQLite in the same on-disk shape as the word-level transcripts:
/// a standard RFC-1952 `.json.gz` per (episode, language). The language is
/// part of the filename because one episode can carry a summary per target
/// language; the episode key is the shared SHA-256 identity used by the V2
/// API.
public struct EpisodeSummaryStore: Sendable {

    /// The language segment must stay inside this single filename component:
    /// ASCII letters/digits plus `_` and `-` (the backend's canonical codes
    /// such as `zh_hant` qualify; path separators and dots do not).
    private static func isSafeLanguage(_ language: String) -> Bool {
        guard !language.isEmpty else { return false }
        return language.utf8.allSatisfy { byte in
            (48...57).contains(byte)
                || (65...90).contains(byte)
                || (97...122).contains(byte)
                || byte == 95   // _
                || byte == 45   // -
        }
    }

    public enum StoreError: Error, Equatable {
        /// The language is empty or could escape the summaries directory.
        case invalidLanguage
    }

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// Writes `payload` atomically, creating the summaries directory on first
    /// use. An invalid language is rejected instead of being sanitized so a
    /// caller bug cannot silently collide two languages.
    @concurrent
    public func save(
        _ payload: V2SummaryPayload,
        forEnclosureURL url: String,
        language: String
    ) async throws {
        guard let filename = Self.filename(enclosureURL: url, language: language) else {
            throw StoreError.invalidLanguage
        }
        let rawJSON = try JSONEncoder().encode(payload)
        let compressed = try GzipCodec.compress(rawJSON)
        try FileManager.default.createDirectory(
            at: directory, withIntermediateDirectories: true
        )
        try compressed.write(
            to: directory.appendingPathComponent(filename), options: .atomic
        )
    }

    /// Loads the cached summary for this episode/language. Missing, corrupt,
    /// or path-traversing inputs return nil so callers fall back to the
    /// network instead of failing.
    @concurrent
    public func load(
        forEnclosureURL url: String,
        language: String
    ) async -> V2SummaryPayload? {
        guard let filename = Self.filename(enclosureURL: url, language: language),
              let compressed = try? Data(
                  contentsOf: directory.appendingPathComponent(filename)
              ),
              let rawJSON = try? GzipCodec.decompress(compressed)
        else { return nil }
        return try? JSONDecoder().decode(V2SummaryPayload.self, from: rawJSON)
    }

    /// Deletes the cached summary for one language; no-op when absent.
    @concurrent
    public func remove(forEnclosureURL url: String, language: String) async {
        guard let filename = Self.filename(enclosureURL: url, language: language) else { return }
        try? FileManager.default.removeItem(
            at: directory.appendingPathComponent(filename)
        )
    }

    /// Deletes every cached summary for the episode, whatever the language.
    /// Used when the transcript that grounded them is deleted or replaced.
    @concurrent
    public func removeAll(forEnclosureURL url: String) async {
        let key = APIClient.episodeKey(forEnclosureURL: url)
        let prefix = "\(key)_"
        guard let names = try? FileManager.default.contentsOfDirectory(
            atPath: directory.path
        ) else { return }
        for name in names where name.hasPrefix(prefix) && name.hasSuffix(".json.gz") {
            try? FileManager.default.removeItem(
                at: directory.appendingPathComponent(name)
            )
        }
    }

    // MARK: - Filename

    /// `<episodeKey>_<language>.json.gz`, or nil when the language cannot be a
    /// safe single filename component.
    static func filename(enclosureURL: String, language: String) -> String? {
        guard isSafeLanguage(language) else { return nil }
        let key = APIClient.episodeKey(forEnclosureURL: enclosureURL)
        return "\(key)_\(language).json.gz"
    }
}
