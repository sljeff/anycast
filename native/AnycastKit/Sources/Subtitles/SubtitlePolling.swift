import Foundation
import Observation

/// Timer abstraction whose ONLY job is making the polling CADENCE
/// assertable: the interval handed to the factory is red-line material
/// (15 s transcription / 10 s translation — never faster, 02 §6 line 5,
/// 05 §4.1). Production uses a main-runloop timer; tests record the
/// interval and fire rounds manually.
public protocol PollTimer: AnyObject, Sendable {
    func cancel()
}

public protocol PollTimerFactory: Sendable {
    func periodic(milliseconds: Int64, fire: @escaping @Sendable () async -> Void) -> any PollTimer
}

/// Main-runloop `Timer` whose tick hops into an async round on the main
/// actor (the Dart `Timer.periodic` ran on the main isolate).
public struct MainPollTimerFactory: PollTimerFactory {

    public init() {}

    public func periodic(milliseconds: Int64, fire: @escaping @Sendable () async -> Void) -> any PollTimer {
        MainPollTimer(milliseconds: milliseconds, fire: fire)
    }

    final class MainPollTimer: PollTimer, @unchecked Sendable {
        private let lock = NSLock()
        private var timer: Timer?

        init(milliseconds: Int64, fire: @escaping @Sendable () async -> Void) {
            let timer = Timer.scheduledTimer(
                withTimeInterval: Double(milliseconds) / 1000,
                repeats: true
            ) { _ in
                Task { await fire() }
            }
            lock.lock()
            self.timer = timer
            lock.unlock()
        }

        func cancel() {
            lock.lock()
            timer?.invalidate()
            timer = nil
            lock.unlock()
        }
    }
}

// MARK: - Transcription polling (V2 Modal async + status/full split)

/// The transcription state machine:
/// - `add(url:)` unlocks and triggers via `POST /api/v2/transcripts` (returning
///   cached `succeeded` immediately when available, or a queued/processing handle
///   with `poll_after_ms`);
/// - background ticks check `GET /api/v2/transcripts/{key}?fields=status` on a
///   base 5 s cadence while honoring server `poll_after_ms` backoff (5 → 8 → 12 → 15 s);
/// - on `succeeded`, fetches `GET /api/v2/transcripts/{key}?fields=full`, writes
///   the gzipped word-level payload (`.json.gz`) and SQLite row, and verifies a
///   usable row exists before advertising `succeeded`;
/// - background errors are silent (transport errors and 5xx/429 keep polling);
///   if 401 persists after APIClient's 1x silent token refresh during background
///   polling, polling pauses silently without popping a login sheet over playback;
///   user-triggered `add()` still surfaces login/quota/error signals;
/// - a server `failed` answer deletes the local row and `.json.gz` file and keeps
///   an in-memory `failed` status for this run (Retry).
@MainActor
@Observable
public final class SubtitlePollController {

    nonisolated public static let pollIntervalMilliseconds: Int64 = 5_000

    /// url → status ("processing" / "succeeded" / "failed" / pass-through).
    public private(set) var statuses: [String: String] = [:]
    /// Every write to `statuses` re-renders each screen observing it (the
    /// whole map is one observed property), so a status that did not
    /// change is not written.
    private func setStatus(_ status: String?, for url: String) {
        if statuses[url] != status { statuses[url] = status }
    }
    /// Fired when a user-triggered `add()` fails auth (401 after 1x refresh).
    public var onLoginRequired: (() -> Void)?

    private let api: APIClient
    private let subtitles: SubtitleRepository
    private let timerFactory: any PollTimerFactory
    private var timer: (any PollTimer)?
    private var isRefreshing = false
    /// Per-URL remaining delay (ms) requested by the server's `poll_after_ms`.
    private var pendingWaitMs: [String: Int64] = [:]
    /// Pauses background polling silently after an unrecoverable 401 so we
    /// never spam requests or interrupt playback; cleared on foreground or add().
    private var pausedForAuth = false

    public init(api: APIClient, subtitles: SubtitleRepository,
                timerFactory: any PollTimerFactory = MainPollTimerFactory()) {
        self.api = api
        self.subtitles = subtitles
        self.timerFactory = timerFactory
    }

    /// Startup (after settings load — the DAG rules): seed from stored rows
    /// and schedule the 5 s base poller.
    public func start() async {
        statuses = (try? await subtitles.listStatuses()) ?? [:]
        guard timer == nil else { return }
        timer = timerFactory.periodic(milliseconds: Self.pollIntervalMilliseconds) { [weak self] in
            await self?.timerTick()
        }
    }

    /// 08 §4.1: background suspends the poller; returning to the foreground
    /// clears auth-pause & backoff waits, runs one immediate round, and resumes.
    public func setActive(_ active: Bool) async {
        if active {
            pausedForAuth = false
            pendingWaitMs.removeAll()
            await start()
            await refreshProcessing()
        } else {
            timer?.cancel()
            timer = nil
        }
    }

    private func timerTick() async {
        guard !pausedForAuth else { return }
        for url in Array(pendingWaitMs.keys) {
            let next = (pendingWaitMs[url] ?? 0) - Self.pollIntervalMilliseconds
            if next <= 0 {
                pendingWaitMs.removeValue(forKey: url)
            } else {
                pendingWaitMs[url] = next
            }
        }
        await refreshProcessing(respectWait: true)
    }

    /// One polling round over every `processing` URL, sequentially.
    public func refreshProcessing() async {
        await refreshProcessing(respectWait: false)
    }

    private func refreshProcessing(respectWait: Bool) async {
        guard !isRefreshing, !pausedForAuth else { return }
        isRefreshing = true
        defer { isRefreshing = false }

        for url in statuses.keys.sorted() where statuses[url] == "processing" {
            if respectWait, (pendingWaitMs[url] ?? 0) > 0 { continue }
            await pollSingleEpisode(url: url)
            if pausedForAuth { break }
        }
    }

    private func pollSingleEpisode(url: String) async {
        let key = APIClient.episodeKey(forEnclosureURL: url)
        guard let statusResponse = try? await api.getTranscriptV2(
            episodeKey: key, fields: .status
        ) else {
            // Transport-level failure in background: silent, keep polling.
            return
        }

        if let err = statusResponse.error {
            if err.isUnauthorized {
                // V2 rule: background polling pauses silently on 401 (no popup).
                pausedForAuth = true
                return
            }
            if err.status == 403 && err.code == "FORBIDDEN" {
                // Never auto-POST from background polling (would silently charge
                // quota after a server-side failure refund or un-unlocked state).
                pendingWaitMs.removeValue(forKey: url)
                try? await subtitles.delete(byEnclosureURL: url)
                setStatus("failed", for: url)
                return
            }
            return
        }

        switch statusResponse.status {
        case "succeeded":
            guard let fullResponse = try? await api.getTranscriptV2(
                episodeKey: key, fields: .full
            ) else {
                return
            }
            _ = await applyV2Response(url: url, response: fullResponse, userTriggered: false)
        case "missing":
            // Job disappeared or was never unlocked on the server; require
            // explicit user retry rather than silently charging quota.
            pendingWaitMs.removeValue(forKey: url)
            try? await subtitles.delete(byEnclosureURL: url)
            setStatus("failed", for: url)
        default:
            _ = await applyV2Response(url: url, response: statusResponse, userTriggered: false)
        }
    }

    /// User-triggered transcription ("Generate transcript"). Returns the
    /// error signal for the UI to present (nil = no dialog).
    @discardableResult
    public func add(url: String) async -> APIClient.ErrorSignal? {
        pausedForAuth = false
        pendingWaitMs.removeValue(forKey: url)
        let previous = statuses[url]
        setStatus("processing", for: url)
        do {
            let response = try await api.createTranscriptV2(enclosureURL: url)
            let signal = await applyV2Response(url: url, response: response, userTriggered: true)
            if signal != nil {
                // A refused user trigger (quota 403 and any other dialog-worthy
                // error) must not leave the optimistic processing flag.
                setStatus(previous, for: url)
            }
            return signal
        } catch {
            setStatus(previous, for: url)
            return .errorBody(status: 0, body: error.localizedDescription)
        }
    }

    private func applyV2Response(
        url: String,
        response: V2TranscriptResponse,
        userTriggered: Bool
    ) async -> APIClient.ErrorSignal? {
        if let error = response.error {
            if error.isUnauthorized {
                if userTriggered {
                    onLoginRequired?()
                } else {
                    pausedForAuth = true
                }
                return nil
            }
            return userTriggered ? error.toErrorSignal() : nil
        }

        switch response.status {
        case "succeeded":
            pendingWaitMs.removeValue(forKey: url)
            if let payload = response.data {
                try? await subtitles.saveV2Payload(payload, forEnclosureURL: url)
            }
            if let stored = try? await subtitles.get(byEnclosureURL: url),
               stored.hasUsableTranscriptPayload {
                setStatus("succeeded", for: url)
            } else {
                // Never advertise succeeded without a usable row on disk.
                try? await subtitles.delete(byEnclosureURL: url)
                setStatus("processing", for: url)
            }
        case "failed":
            pendingWaitMs.removeValue(forKey: url)
            setStatus("failed", for: url)
            try? await subtitles.delete(byEnclosureURL: url)
        case "queued", "processing":
            if let pollAfterMs = response.pollAfterMs, pollAfterMs > 0 {
                pendingWaitMs[url] = max(Int64(pollAfterMs), Self.pollIntervalMilliseconds)
            }
            setStatus("processing", for: url)
        default:
            break
        }
        return nil
    }

    /// Flutter player.dart:783-784: an unusable stored payload is deleted
    /// and the poll map returns to "processing" so the loop retries
    /// instead of leaving a permanent succeeded-with-no-row spinner.
    public func markUnusable(url: String) {
        pendingWaitMs.removeValue(forKey: url)
        setStatus("processing", for: url)
    }

    /// Drops the URL's subtitle state, row, and word-level file. Not called on
    /// queue removal or completion (transcripts are paid for and stay).
    public func remove(url: String) async {
        pendingWaitMs.removeValue(forKey: url)
        setStatus(nil, for: url)
        try? await subtitles.delete(byEnclosureURL: url)
    }

    /// Login-cancel rollback for pending generates. While signed out,
    /// every `processing` entry is unpollable local state — its requests
    /// 401 — so the rollback restores the Generate button.
    public func cancelLoginGatedProcessing() {
        for (url, status) in statuses where status == "processing" {
            pendingWaitMs.removeValue(forKey: url)
            setStatus(nil, for: url)
        }
    }
}

// MARK: - Translation polling (states/translation.dart)

/// The 10 s translation loop over succeeded subtitles:
/// - skip when no target language; skip same-language subtitles (detected
///   == target — re-checked each tick like the Dart loop, no network);
/// - cached translation rows short-circuit to `succeeded`;
/// - **K9**: failures (HTTP error, thrown transport error, or
///   `translation: null`) count per URL; after 5 consecutive failures the
///   URL moves to `failed` and leaves the loop — the old app re-requested
///   forever with a permanent "Translating subtitles..." bar;
/// - in-flight dedup so overlapping ticks never double-request.
@MainActor
@Observable
public final class TranslationPollController {

    nonisolated public static let pollIntervalMilliseconds: Int64 = 10_000
    /// K9: consecutive-failure cap before an URL leaves the loop.
    nonisolated public static let failureCap = 5

    public private(set) var statuses: [String: String] = [:]
    /// Every write to `statuses` re-renders each screen observing it (the
    /// whole map is one observed property), so a status that did not
    /// change is not written — a retrying translation stays `processing`
    /// across rounds.
    private func setStatus(_ status: String?, for url: String) {
        if statuses[url] != status { statuses[url] = status }
    }

    private let api: APIClient
    private let translations: TranslationRepository
    private let subtitles: SubtitleRepository
    private let targetLanguage: @MainActor () -> String
    private let subtitleStatuses: @MainActor () -> [String: String]
    private let timerFactory: any PollTimerFactory
    private var timer: (any PollTimer)?
    private var inFlight: Set<String> = []
    private var failureCounts: [String: Int] = [:]

    public init(api: APIClient,
                translations: TranslationRepository,
                subtitles: SubtitleRepository,
                targetLanguage: @escaping @MainActor () -> String,
                subtitleStatuses: @escaping @MainActor () -> [String: String],
                timerFactory: any PollTimerFactory = MainPollTimerFactory()) {
        self.api = api
        self.translations = translations
        self.subtitles = subtitles
        self.targetLanguage = targetLanguage
        self.subtitleStatuses = subtitleStatuses
        self.timerFactory = timerFactory
    }

    public func start() {
        guard timer == nil else { return }
        timer = timerFactory.periodic(milliseconds: Self.pollIntervalMilliseconds) { [weak self] in
            await self?.refresh()
        }
    }

    public func setActive(_ active: Bool) async {
        if active {
            start()
            await refresh()
        } else {
            timer?.cancel()
            timer = nil
        }
    }

    /// One round: the Dart `refreshSucceededSubtitles` (snapshot iteration).
    public func refresh() async {
        guard !targetLanguage().isEmpty else { return }
        let subtitleStatus = subtitleStatuses()
        for url in subtitleStatus.keys.sorted()
        where subtitleStatus[url] == "succeeded"
            && statuses[url] != "succeeded"
            && statuses[url] != "failed" {
            await loadTranslation(url)
        }
    }

    public func loadTranslation(_ url: String) async {
        guard inFlight.insert(url).inserted else { return }
        defer { inFlight.remove(url) }

        let language = targetLanguage()
        guard !language.isEmpty else { return }

        // Same-language (or unknown-language) subtitles are skipped, but
        // stay eligible — the Dart loop re-checked them every tick.
        guard let detected = (try? await subtitles.get(byEnclosureURL: url))??.language,
              detected != language
        else { return }

        if (try? await translations.get(byEnclosureURL: url, language: language)) != nil {
            setStatus("succeeded", for: url)
            failureCounts[url] = 0
            return
        }

        setStatus("processing", for: url)
        do {
            let result = try await api.getTranslation(enclosureURL: url, language: language)
            guard case .segments(let segments) = result else {
                registerFailure(url)
                return
            }
            try? await translations.insert(TranslationRow(
                enclosureUrl: url,
                status: "succeeded",
                translation: SubtitleSegment.encode(segments),
                language: language
            ))
            setStatus("succeeded", for: url)
            failureCounts[url] = 0
        } catch {
            registerFailure(url)
        }
    }

    private func registerFailure(_ url: String) {
        let count = (failureCounts[url] ?? 0) + 1
        failureCounts[url] = count
        if count >= Self.failureCap {
            setStatus("failed", for: url)
        }
    }

    /// Language switch clears the in-memory map (the Dart
    /// `setTargetLanguage` reset).
    public func resetForLanguageChange() {
        statuses.removeAll()
        failureCounts.removeAll()
    }

    /// Drops the URL's translation state and row. Not called on queue
    /// removal or completion (no K3 cascade: translations are paid for).
    public func remove(url: String) async {
        setStatus(nil, for: url)
        failureCounts[url] = nil
        try? await translations.delete(byEnclosureURL: url)
    }
}
