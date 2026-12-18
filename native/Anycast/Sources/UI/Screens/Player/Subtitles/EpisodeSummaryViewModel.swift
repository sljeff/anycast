import Foundation
import Observation
import AnycastKit

/// The episode a summary sheet covers. Kept independent of the playback and
/// transcript-page types so the summary data layer can be reused verbatim by
/// the future player redesign.
struct EpisodeSummaryEpisode: Equatable, Sendable {
    var enclosureURL: String
    var rssFeedURL: String?
    var title: String
    var showTitle: String
    var artworkURL: String?
    /// The transcript's detected language, used when the user has no target
    /// language preference.
    var detectedLanguage: String?
}

/// Transport seam for the summary endpoints. Production forwards to
/// `APIClient`; tests script responses without a network stack.
@MainActor
protocol EpisodeSummaryTransport: AnyObject {
    func createSummary(enclosureURL: String, language: String) async throws -> V2SummaryResponse
    func getSummary(episodeKey: String, language: String) async throws -> V2SummaryResponse
}

@MainActor
final class APIClientSummaryTransport: EpisodeSummaryTransport {

    private let api: APIClient

    init(api: APIClient) {
        self.api = api
    }

    func createSummary(enclosureURL: String, language: String) async throws -> V2SummaryResponse {
        try await api.createSummaryV2(enclosureURL: enclosureURL, language: language)
    }

    func getSummary(episodeKey: String, language: String) async throws -> V2SummaryResponse {
        try await api.getSummaryV2(episodeKey: episodeKey, language: language)
    }
}

/// The episode-summary state machine:
/// 1. a gzipped local cache hit shows instantly with zero network;
/// 2. otherwise `POST /api/v2/summaries` (the backend answers synchronously
///    for fast generations and with `202 processing` otherwise);
/// 3. `processing` polls `GET /api/v2/summaries/{key}/{language}` at the
///    server's `poll_after_ms` cadence (clamped 2–5 s) for a bounded number of
///    attempts, saving the finished payload to the local cache.
///
/// The sleeper is injectable so tests never wait, and every await is guarded
/// by cancellation plus a run token so a cancelled sheet can never publish a
/// late result.
@MainActor
@Observable
final class EpisodeSummaryViewModel {

    enum State: Equatable {
        case idle
        case loading(isPolling: Bool)
        case loaded(V2SummaryPayload)
        /// Plain user-facing copy plus the one action the sheet should offer.
        case failed(message: String, requiresLogin: Bool, retryable: Bool)
    }

    enum Copy {
        static let loading = "Generating summary…"
        static let genericFailure = "We couldn't create a summary for this episode."
        static let timeout = "This is taking longer than expected. Try again."
        static let missing = "No summary is available for this episode yet."
        static let network = "Couldn't reach the summary service. Check your connection and try again."
        static let signIn = "Sign in to get a summary for this episode."
        static let tooMany = "Too many requests. Try again in a minute."
        static let capacity = "Summaries are at capacity right now. Try again later."
        static let unavailable = "Summaries aren't available for this episode."
        static let unsupportedLanguage = "Summaries aren't available in this language."
        static let transcriptNeeded = "This episode needs a transcript before it can be summarized."
    }

    private(set) var state: State = .idle

    /// Only write observable state when it actually changed: repeated
    /// `.loading(isPolling: true)` poll ticks must not repaint the sheet.
    private func setState(_ newState: State) {
        if state != newState { state = newState }
    }

    /// The resolved language of the current run, for the cache filename.
    private(set) var language = ""

    private let transport: EpisodeSummaryTransport
    private let store: EpisodeSummaryStore
    private let enclosureURL: String
    private let targetLanguage: @MainActor () -> String
    private let detectedLanguage: @MainActor () -> String?
    private let sleeper: @Sendable (Int) async throws -> Void
    private let maxPollAttempts: Int

    private var loadTask: Task<Void, Never>?
    private var runID = 0

    init(
        transport: EpisodeSummaryTransport,
        store: EpisodeSummaryStore,
        enclosureURL: String,
        targetLanguage: @escaping @MainActor () -> String,
        detectedLanguage: @escaping @MainActor () -> String?,
        sleeper: @escaping @Sendable (Int) async throws -> Void = { milliseconds in
            try await Task.sleep(for: .milliseconds(milliseconds))
        },
        maxPollAttempts: Int = 25
    ) {
        self.transport = transport
        self.store = store
        self.enclosureURL = enclosureURL
        self.targetLanguage = targetLanguage
        self.detectedLanguage = detectedLanguage
        self.sleeper = sleeper
        self.maxPollAttempts = maxPollAttempts
    }

    // MARK: - Language resolution

    /// The summary language follows the user's translation target when set,
    /// otherwise the transcript's detected language; otherwise English.
    static func resolveSummaryLanguage(
        targetLanguage: String,
        detectedLanguage: String?
    ) -> String {
        if let target = canonicalLanguageCode(targetLanguage) { return target }
        if let detected = canonicalLanguageCode(detectedLanguage) { return detected }
        return "en"
    }

    /// Backend-canonical codes (plus the Chinese aliases it normalizes).
    private static let supportedLanguageCodes: Set<String> = [
        "zh", "zh_hant", "en", "ja", "ko", "vi", "de", "fr", "es", "it", "ru",
        "pt", "pl", "nl", "tr", "id", "hi", "ar", "fa", "sv", "th", "ur", "he",
        "bn", "ro", "uk", "ms",
    ]

    private static let languageAliases: [String: String] = [
        "zh-hans": "zh", "zh_hans": "zh", "zh-cn": "zh", "zh_cn": "zh",
        "zh-tw": "zh_hant", "zh_tw": "zh_hant", "zh-hk": "zh_hant", "zh_hk": "zh_hant",
    ]

    /// Lowercases, normalizes separators, resolves aliases, and drops a
    /// region/script suffix (`en_US` → `en`) only when the base code is one
    /// the backend accepts. Unknown values return nil so the caller can fall
    /// back instead of sending an unsupported language.
    static func canonicalLanguageCode(_ raw: String?) -> String? {
        guard let raw else { return nil }
        var code = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !code.isEmpty else { return nil }
        code = code.replacingOccurrences(of: "-", with: "_")
        if let alias = languageAliases[code] { return alias }
        if supportedLanguageCodes.contains(code) { return code }
        if let base = code.split(separator: "_").first.map(String.init),
           supportedLanguageCodes.contains(base) {
            return base
        }
        return nil
    }

    // MARK: - Loading

    /// Loads from the local cache first; `retry()` skips that cache.
    func load() async {
        await start(skipCache: false)
    }

    /// User-requested retry: ignores the cached payload and re-runs `POST`.
    func retry() async {
        await start(skipCache: true)
    }

    /// Stops the in-flight request/poll and cleans the loading state. Safe to
    /// call from sheet dismissal and from tests.
    func cancel() {
        loadTask?.cancel()
        loadTask = nil
        runID += 1
        if case .loading = state { setState(.idle) }
    }

    private func start(skipCache: Bool) async {
        loadTask?.cancel()
        runID += 1
        let id = runID
        let task = Task { [weak self] in
            guard let self else { return }
            await self.run(skipCache: skipCache, id: id)
        }
        loadTask = task
        await task.value
    }

    private func isCurrent(_ id: Int) -> Bool {
        !Task.isCancelled && id == runID
    }

    private func run(skipCache: Bool, id: Int) async {
        let language = Self.resolveSummaryLanguage(
            targetLanguage: targetLanguage(),
            detectedLanguage: detectedLanguage()
        )
        self.language = language

        if !skipCache,
           let cached = await store.load(forEnclosureURL: enclosureURL, language: language),
           isCurrent(id) {
            setState(.loaded(cached))
            return
        }

        guard isCurrent(id) else { return }
        setState(.loading(isPolling: false))
        let episodeKey = APIClient.episodeKey(forEnclosureURL: enclosureURL)

        do {
            var response = try await transport.createSummary(
                enclosureURL: enclosureURL, language: language
            )
            var polls = 0
            while true {
                guard isCurrent(id) else { return }
                if let error = response.error {
                    setState(Self.failureState(for: error))
                    return
                }

                switch response.status {
                case "succeeded":
                    guard let payload = response.data else {
                        setState(.failed(
                            message: Copy.genericFailure, requiresLogin: false, retryable: true
                        ))
                        return
                    }
                    // A cache write failure must not hide a summary that is
                    // already on screen; the next visit simply refetches.
                    try? await store.save(
                        payload, forEnclosureURL: enclosureURL, language: language
                    )
                    guard isCurrent(id) else { return }
                    setState(.loaded(payload))
                    return

                case "processing":
                    polls += 1
                    if polls > maxPollAttempts {
                        setState(.failed(
                            message: Copy.timeout, requiresLogin: false, retryable: true
                        ))
                        return
                    }
                    setState(.loading(isPolling: true))
                    let wait = min(max(response.pollAfterMs ?? 2_500, 2_000), 5_000)
                    try? await sleeper(wait)
                    guard isCurrent(id) else { return }
                    response = try await transport.getSummary(
                        episodeKey: episodeKey, language: language
                    )

                case "missing":
                    setState(.failed(
                        message: Copy.missing, requiresLogin: false, retryable: true
                    ))
                    return

                case "failed":
                    setState(Self.failureState(forJobError: response.jobError))
                    return

                default:
                    setState(.failed(
                        message: Copy.genericFailure, requiresLogin: false, retryable: true
                    ))
                    return
                }
            }
        } catch is CancellationError {
            return
        } catch {
            guard isCurrent(id) else { return }
            setState(.failed(message: Copy.network, requiresLogin: false, retryable: true))
        }
    }

    // MARK: - Error mapping

    static func failureState(for error: V2Error) -> State {
        if error.isUnauthorized {
            return .failed(message: Copy.signIn, requiresLogin: true, retryable: false)
        }
        switch error.status {
        case 403:
            return .failed(message: Copy.unavailable, requiresLogin: false, retryable: false)
        case 404:
            return .failed(message: Copy.transcriptNeeded, requiresLogin: false, retryable: false)
        case 400:
            return .failed(
                message: Copy.unsupportedLanguage, requiresLogin: false, retryable: false
            )
        case 429:
            if error.code == "DAILY_BUDGET_EXHAUSTED" || !error.retryable {
                return .failed(message: Copy.capacity, requiresLogin: false, retryable: false)
            }
            return .failed(message: Copy.tooMany, requiresLogin: false, retryable: true)
        default:
            return .failed(
                message: Copy.genericFailure,
                requiresLogin: false,
                retryable: error.retryable
            )
        }
    }

    static func failureState(forJobError error: V2TranscriptJobError?) -> State {
        guard let error else {
            return .failed(message: Copy.genericFailure, requiresLogin: false, retryable: false)
        }
        let message = error.code == "UPSTREAM_TIMEOUT" ? Copy.timeout : Copy.genericFailure
        return .failed(message: message, requiresLogin: false, retryable: error.retryable)
    }
}

// MARK: - Moments

/// Builds a kept moment from a summary quote. A quote without a timestamp
/// cannot be replayed, so it offers no Keep action. Cross-language quotes keep
/// the standard moment shape: `text` is the source-language line and
/// `translation` the target-language quote.
enum EpisodeSummaryMomentFactory {

    static func moment(
        for quote: V2SummaryQuote,
        episode: EpisodeSummaryEpisode
    ) -> Moment? {
        guard let seconds = quote.timestampSeconds else { return nil }
        let original = quote.originalText?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let translated = quote.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasOriginal = !(original ?? "").isEmpty
        let text = hasOriginal ? (original ?? "") : translated
        guard !text.isEmpty else { return nil }
        return Moment(
            enclosureURL: episode.enclosureURL,
            rssFeedURL: episode.rssFeedURL,
            episodeTitle: episode.title,
            showTitle: episode.showTitle,
            artworkURL: episode.artworkURL,
            startMilliseconds: max(0, seconds) * 1_000,
            text: text,
            translation: hasOriginal ? quote.text : nil,
            source: .summaryQuote
        )
    }

    /// Finds the stored summary-quote Moment for `quote` by its exact source,
    /// quote text, and timestamp — never a transcript Moment that merely
    /// starts at the same second.
    static func existingMoment(
        for quote: V2SummaryQuote,
        episode: EpisodeSummaryEpisode,
        in moments: [Moment]
    ) -> Moment? {
        guard let candidate = moment(for: quote, episode: episode) else { return nil }
        let normalized = MomentRepository.normalizedQuoteText(candidate.text)
        return moments.first {
            $0.enclosureURL == candidate.enclosureURL
                && $0.source == .summaryQuote
                && $0.startMilliseconds == candidate.startMilliseconds
                && $0.endMilliseconds == candidate.endMilliseconds
                && MomentRepository.normalizedQuoteText($0.text) == normalized
        }
    }
}
