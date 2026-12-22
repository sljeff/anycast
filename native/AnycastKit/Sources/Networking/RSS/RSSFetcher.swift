import Foundation

/// Result of one RSS fetch, preserving the difference between a feed that
/// simply failed and a host that refuses external feed readers.
public enum RSSFetchOutcome: Equatable, Sendable {
    case success(PodcastImportData)
    case accessRestricted
    case failed
}

/// RSS batch fetching (utils/rss_fetcher.dart + http_client.dart
/// fetchConcurrentWithRetry): 8 URLs per concurrent batch, per-URL
/// fetchWithRetry semantics (10 s timeout, 2 total attempts, only transport
/// failures retried, failure skips the source), pinned browser UA (K20).
/// Parsing is pure (`PodcastFeedParser`) and runs on the concurrent executor
/// (docs/migration/06 §4: multi-megabyte decode never touches MainActor).
public struct RSSFetcher: Sendable {

    public static let batchConcurrent = 8

    public let client: HTTPClient
    public let userAgent: String

    public init(client: HTTPClient, userAgent: String) {
        self.client = client
        self.userAgent = userAgent
    }

    /// - Parameters:
    ///   - onBatch: mirrors TempResult — (batchStartIndex, total, parsed
    ///     results with nil for failed sources).
    public func fetchPodcasts(
        urls: [String],
        onlyFirstEpisode: Bool = true,
        onBatch: (@Sendable (Int, Int, [PodcastImportData?]) -> Void)? = nil
    ) async -> [PodcastImportData] {
        let outcomes = await fetchBatchOutcomes(
            urls: urls, onlyFirstEpisode: onlyFirstEpisode, onBatch: onBatch
        )
        return outcomes.compactMap { outcome in
            if case .success(let data) = outcome { return data }
            return nil
        }
    }

    /// Fetch one URL and retain whether a non-feed response was an access
    /// restriction (for example a 403 HTML block page) rather than a generic
    /// parse or transport failure.
    public func fetchPodcastOutcome(
        url: String,
        onlyFirstEpisode: Bool = true
    ) async -> RSSFetchOutcome {
        await fetchAndParseOutcome(url: url, onlyFirstEpisode: onlyFirstEpisode)
    }

    /// Ordered per-URL outcomes for callers that need to distinguish
    /// access-restricted responses from ordinary failures.
    public func fetchPodcastOutcomes(
        urls: [String],
        onlyFirstEpisode: Bool = true
    ) async -> [RSSFetchOutcome] {
        await fetchBatchOutcomes(urls: urls, onlyFirstEpisode: onlyFirstEpisode, onBatch: nil)
    }

    private func fetchBatchOutcomes(
        urls: [String],
        onlyFirstEpisode: Bool,
        onBatch: (@Sendable (Int, Int, [PodcastImportData?]) -> Void)?
    ) async -> [RSSFetchOutcome] {
        var outcomes: [RSSFetchOutcome] = []
        var index = 0
        while index < urls.count {
            let end = min(index + Self.batchConcurrent, urls.count)
            let chunk = Array(urls[index..<end])

            // The batch's ≤8 requests fly concurrently; results keep the
            // chunk's order (failed sources are skipped by fetchPodcasts).
            let results: [RSSFetchOutcome] = await withTaskGroup(
                of: (Int, RSSFetchOutcome).self
            ) { group in
                for (offset, url) in chunk.enumerated() {
                    group.addTask {
                        await (
                            offset,
                            self.fetchAndParseOutcome(
                                url: url, onlyFirstEpisode: onlyFirstEpisode
                            )
                        )
                    }
                }
                var byIndex: [Int: RSSFetchOutcome] = [:]
                for await (offset, result) in group {
                    byIndex[offset] = result
                }
                return (0..<chunk.count).map { byIndex[$0] ?? .failed }
            }

            let rows: [PodcastImportData?] = results.map { outcome in
                if case .success(let data) = outcome { return data }
                return nil
            }
            outcomes.append(contentsOf: results)
            onBatch?(index, urls.count, rows)
            index = end
        }
        return outcomes
    }

    /// Structured one-batch fetch for callers that await each save in the
    /// same task tree (no detached save Tasks). Cancellation stops before
    /// returning parsed data.
    public func fetchPodcastBatch(
        urls: [String],
        onlyFirstEpisode: Bool = true
    ) async -> [PodcastImportData?] {
        guard !urls.isEmpty else { return [] }
        guard !Task.isCancelled else { return Array(repeating: nil, count: urls.count) }
        let outcomes = await fetchPodcastOutcomes(
            urls: urls, onlyFirstEpisode: onlyFirstEpisode
        )
        if Task.isCancelled {
            return Array(repeating: nil, count: urls.count)
        }
        return outcomes.map { outcome in
            if case .success(let data) = outcome { return data }
            return nil
        }
    }

    @concurrent
    private func fetchAndParseOutcome(url: String, onlyFirstEpisode: Bool) async -> RSSFetchOutcome {
        let request = HTTPClient.Request(
            url: URL(string: url) ?? URL(fileURLWithPath: "/"),
            timeout: 10,
            userAgent: userAgent
        )
        // fetchWithRetry: network failure after retries → failed → source skipped.
        guard let response = try? await client.send(request, maxAttempts: 2) else {
            return .failed
        }
        if response.status == 403 || response.status == 451 {
            return .accessRestricted
        }
        guard response.is2xx else { return .failed }
        // Parse first: a valid RSS document mislabeled as text/html must not
        // be classified as an access-denied HTML page.
        if let parsed = PodcastFeedParser.parse(
            rssFeedUrl: url,
            xmlData: response.body,
            onlyFirstEpisode: onlyFirstEpisode
        ) {
            return .success(parsed)
        }
        if Self.isAccessRestrictedHTML(
            status: response.status,
            body: response.body,
            contentType: response.header("Content-Type")
        ) {
            return .accessRestricted
        }
        return .failed
    }

    /// True for a host refusal (403/451 or a successful redirect landing on
    /// an HTML block page) so callers can show access-restricted copy instead
    /// of a generic "not a feed" message.
    public static func isAccessRestrictedResponse(
        status: Int,
        body: Data,
        headers: [String: String]
    ) -> Bool {
        if status == 403 || status == 451 { return true }
        // Callers must attempt RSS parsing before asking this helper, because
        // a 2xx response can be valid RSS XML served with a misleading type.
        guard body.isEmpty || !Self.parsesAsPodcastFeed(body) else { return false }
        let contentType = headers.first { $0.key.caseInsensitiveCompare("Content-Type") == .orderedSame }?.value
        return isAccessRestrictedHTML(status: status, body: body, contentType: contentType)
    }

    private static func parsesAsPodcastFeed(_ body: Data) -> Bool {
        PodcastFeedParser.parse(
            rssFeedUrl: "",
            xmlData: body,
            onlyFirstEpisode: true
        ) != nil
    }

    private static func isAccessRestrictedHTML(status: Int, body: Data, contentType: String?) -> Bool {
        guard (200..<300).contains(status) else { return false }
        let type = contentType?.lowercased() ?? ""
        let text = String(decoding: body.prefix(8192), as: UTF8.self).lowercased()
        let isHTML = type.contains("text/html")
            || text.contains("<html")
            || text.contains("<!doctype html")
        guard isHTML else { return false }
        if text.range(of: #"<title>[^<]*\b403\b[^<]*</title>"#, options: .regularExpression) != nil {
            return true
        }
        let markers = [
            "403 forbidden",
            "http 403",
            "error 403",
            "access denied",
            "request blocked",
            "blocked by",
            "denied by ip",
            "not in whitelist",
            "not allowed to access",
            "firewall",
        ]
        return markers.contains { text.contains($0) }
    }
}
