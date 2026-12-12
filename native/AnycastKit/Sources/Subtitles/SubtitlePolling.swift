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

// MARK: - Translation polling (V2 async chunked jobs)

/// The translation state machine per succeeded subtitle URL:
/// - skip when there is no target language, when the local transcript's
///   `detected` language already is the target (`zh` vs `zh_hant` stay
///   distinct), or when a local `TranslationRow` for the language exists;
/// - **phase 1**: `POST /api/v2/translations` once per URL. A `200`
///   `succeeded` answer either short-circuits a same-language episode (no
///   redundant row write) or persists the returned segments; a `202`
///   `queued`/`processing` answer starts **phase 2**;
/// - **phase 2**: `GET /api/v2/translations/{key}/{language}?fields=full` on
///   the cadence the server asks for (`poll_after_ms`, 2–4 s for chunked
///   jobs). The same GET drives the backend's continuation lease, so long
///   episodes keep translating while this loop polls;
/// - background failures are silent. 401 pauses the loop without a login
///   sheet; 403/404/`UNSUPPORTED_LANGUAGE`/`DAILY_BUDGET_EXHAUSTED` end this
///   URL's language session silently; retryable 429 waits on `Retry-After`;
///   transport/5xx failures count toward the K9 five-strike cap;
/// - a target-language switch mid-request discards the old-language response
///   (no stale row, no state written into the new session);
/// - `progress` exposes `completed_chunks / total_chunks` for the status pill.
@MainActor
@Observable
public final class TranslationPollController {

    /// Base tick. The V2 server hands out `poll_after_ms` of 2–4 s for active
    /// chunked jobs, so the ticker runs at 2 s; each URL defers itself through
    /// `pendingWaitMs` (clamped to 2–15 s) and idle rounds do no network work.
    nonisolated public static let pollIntervalMilliseconds: Int64 = 2_000
    /// K9: consecutive-failure cap before a URL leaves the loop.
    nonisolated public static let failureCap = 5
    /// Server cadence bounds for `poll_after_ms` / `Retry-After`.
    nonisolated public static let minimumWaitMilliseconds: Int64 = 2_000
    nonisolated public static let maximumWaitMilliseconds: Int64 = 15_000
    /// Fallback cadence when a `queued`/`processing` answer omits
    /// `poll_after_ms`.
    nonisolated public static let defaultWaitMilliseconds: Int64 = 2_500

    public private(set) var statuses: [String: String] = [:]
    /// Chunk progress of actively translating URLs (empty for the rest).
    public private(set) var progress: [String: V2TranslationProgress] = [:]

    /// Every write to `statuses` re-renders each screen observing it (the
    /// whole map is one observed property), so a status that did not
    /// change is not written — a retrying translation stays `processing`
    /// across rounds.
    private func setStatus(_ status: String?, for url: String) {
        if statuses[url] != status { statuses[url] = status }
    }

    /// Same no-op guard for progress: a poll that made no headway must not
    /// tick every observer.
    private func setProgress(_ value: V2TranslationProgress?, for url: String) {
        if progress[url] != value {
            progress[url] = value
        }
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
    /// Per-URL remaining delay (ms) before the next request (server cadence).
    private var pendingWaitMs: [String: Int64] = [:]
    /// URLs in phase 2 (a job exists; poll with GET).
    private var activeJobs: Set<String> = []
    /// URLs that ended silently for the current language session.
    private var terminal: Set<String> = []
    /// Same-language short-circuits; no row write and no re-request this session.
    private var skippedSameLanguage: Set<String> = []
    /// Pauses polling silently after an unrecoverable 401.
    private var pausedForAuth = false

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
            await self?.timerTick()
        }
    }

    public func setActive(_ active: Bool) async {
        if active {
            pausedForAuth = false
            pendingWaitMs.removeAll()
            start()
            await refresh()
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
        await refresh(respectWait: true)
    }

    /// One round over every succeeded subtitle that still needs a translation.
    /// Tests call this directly; the timer path uses `respectWait: true`.
    public func refresh() async {
        await refresh(respectWait: false)
    }

    private func refresh(respectWait: Bool) async {
        guard !targetLanguage().isEmpty, !pausedForAuth else { return }
        let subtitleStatus = subtitleStatuses()
        for url in subtitleStatus.keys.sorted()
        where subtitleStatus[url] == "succeeded"
            && statuses[url] != "succeeded"
            && statuses[url] != "failed"
            && !terminal.contains(url)
            && !skippedSameLanguage.contains(url) {
            if respectWait, (pendingWaitMs[url] ?? 0) > 0 { continue }
            await loadTranslation(url)
            if pausedForAuth { break }
        }
    }

    public func loadTranslation(_ url: String) async {
        guard inFlight.insert(url).inserted else { return }
        defer { inFlight.remove(url) }

        let language = targetLanguage()
        guard !language.isEmpty else { return }

        // Same-language (or unknown-language) subtitles are skipped, but stay
        // eligible — the Dart loop re-checked them every tick. The comparison
        // is exact, keeping `zh` and `zh_hant` distinct.
        guard let detected = (try? await subtitles.get(byEnclosureURL: url))??.language,
              detected != language
        else { return }

        if (try? await translations.get(byEnclosureURL: url, language: language)) != nil {
            guard targetLanguage() == language else { return }
            finish(url)
            return
        }

        guard targetLanguage() == language else { return }
        if activeJobs.contains(url) {
            await pollActiveJob(url: url, language: language)
        } else {
            await startJob(url: url, language: language)
        }
    }

    // MARK: - Phase 1: POST

    private func startJob(url: String, language: String) async {
        setStatus("processing", for: url)
        do {
            let response = try await api.createTranslationV2(
                enclosureURL: url, language: language
            )
            // The user may have switched target language while the request
            // was in flight; a response for the old language must not touch
            // the new session's state or write a stale row.
            guard targetLanguage() == language else { return }
            await apply(response, url: url, language: language)
        } catch {
            guard targetLanguage() == language else { return }
            registerFailure(url)
        }
    }

    // MARK: - Phase 2: GET (also drives the backend continuation lease)

    private func pollActiveJob(url: String, language: String) async {
        let key = APIClient.episodeKey(forEnclosureURL: url)
        do {
            let response = try await api.getTranslationV2(
                episodeKey: key, language: language, fields: .full
            )
            guard targetLanguage() == language else { return }
            await apply(response, url: url, language: language)
        } catch {
            guard targetLanguage() == language else { return }
            registerFailure(url)
        }
    }

    // MARK: - Response handling

    private func apply(
        _ response: V2TranslationResponse,
        url: String,
        language: String
    ) async {
        guard targetLanguage() == language else { return }
        if let error = response.error {
            handle(error, url: url)
            return
        }

        switch response.status {
        case "succeeded":
            if response.sameLanguage {
                // Same-language means "no translation to show": the visual
                // state is `.mono`, not a succeeded translation row. Marking
                // it succeeded would strand the pill on "Loading
                // translation…" (or claim bilingual lines that do not exist)
                // and trigger a row refetch that can never succeed.
                skippedSameLanguage.insert(url)
                clearActive(url)
                setProgress(nil, for: url)
                setStatus(nil, for: url)
                failureCounts[url] = 0
                return
            }
            guard let payload = response.data else {
                // A succeeded answer without a payload cannot be shown;
                // treat it like a transient failure so a retry can fix it.
                registerFailure(url)
                return
            }
            do {
                try await translations.insert(TranslationRow(
                    enclosureUrl: url,
                    status: "succeeded",
                    translation: V2TranslationSegment.encode(payload.segments),
                    language: language
                ))
                // The insert is an await too; the language may have changed
                // while it ran. The written row stays (K15 replaces it), but
                // it must not leak into the new language session's status map.
                guard targetLanguage() == language else { return }
                finish(url)
            } catch {
                guard targetLanguage() == language else { return }
                registerFailure(url)
            }

        case "queued", "processing":
            activeJobs.insert(url)
            setProgress(response.progress, for: url)
            pendingWaitMs[url] = Self.clampedWait(
                Int64(response.pollAfterMs ?? Int(Self.defaultWaitMilliseconds))
            )
            setStatus("processing", for: url)

        case "missing":
            // The job disappeared (or was never created). Drop the active
            // marker so a bounded retry can POST again.
            clearActive(url)
            setProgress(nil, for: url)
            registerFailure(url)

        case "failed":
            // A failed job row is not re-run by the backend's GET; the next
            // attempt must be a fresh POST. Keep the active marker cleared,
            // count the K9 strike, and back off 10 s (unless the strike
            // already ended the loop) so transient failures do not re-POST
            // every 2 s tick.
            clearActive(url)
            setProgress(nil, for: url)
            if let jobError = response.jobError, jobError.retryable {
                registerFailure(url)
                if statuses[url] != "failed" {
                    pendingWaitMs[url] = 10_000
                }
            } else {
                failureCounts[url] = nil
                setStatus("failed", for: url)
            }

        default:
            registerFailure(url)
        }
    }

    /// Silent error branch. 401 pauses the whole loop; terminal codes end the
    /// URL's session without a popup; retryable 429 backs off; everything else
    /// counts toward the K9 cap.
    private func handle(_ error: V2Error, url: String) {
        if error.isUnauthorized {
            pausedForAuth = true
            clearActive(url)
            setProgress(nil, for: url)
            setStatus(nil, for: url)
            return
        }

        if Self.isTerminal(error) {
            terminal.insert(url)
            clearActive(url)
            setProgress(nil, for: url)
            failureCounts[url] = nil
            setStatus(nil, for: url)
            return
        }

        if error.status == 429, error.retryable {
            // Respect Retry-After (capped at a minute so a malformed value
            // cannot stall the loop indefinitely).
            let seconds = Int64(error.retryAfterSeconds ?? 60)
            pendingWaitMs[url] = min(max(seconds * 1_000, Self.minimumWaitMilliseconds), 60_000)
            setStatus("processing", for: url)
            return
        }

        registerFailure(url)
    }

    private static func isTerminal(_ error: V2Error) -> Bool {
        if error.status == 403 || error.status == 404 || error.status == 400 { return true }
        if error.status == 429, !error.retryable { return true }
        switch error.code {
        case "FORBIDDEN", "TRANSCRIPT_NOT_FOUND", "UNSUPPORTED_LANGUAGE",
             "DAILY_BUDGET_EXHAUSTED":
            return true
        default:
            return false
        }
    }

    private static func clampedWait(_ milliseconds: Int64) -> Int64 {
        min(max(milliseconds, minimumWaitMilliseconds), maximumWaitMilliseconds)
    }

    // MARK: - State bookkeeping

    private func finish(_ url: String) {
        clearActive(url)
        setProgress(nil, for: url)
        setStatus("succeeded", for: url)
        failureCounts[url] = 0
    }

    private func clearActive(_ url: String) {
        activeJobs.remove(url)
        pendingWaitMs.removeValue(forKey: url)
    }

    private func registerFailure(_ url: String) {
        let count = (failureCounts[url] ?? 0) + 1
        failureCounts[url] = count
        if count >= Self.failureCap {
            clearActive(url)
            setProgress(nil, for: url)
            setStatus("failed", for: url)
        }
    }

    /// A successful sign-in un-pauses the loop: clear the silent 401 pause,
    /// the terminal marks from signed-out 403s, and any server backoff so the
    /// next round can retry immediately.
    public func resumeAfterAuthChange() {
        pausedForAuth = false
        terminal.removeAll()
        pendingWaitMs.removeAll()
    }

    /// Language switch clears every per-URL map (the Dart
    /// `setTargetLanguage` reset) and lifts the auth pause.
    public func resetForLanguageChange() {
        statuses.removeAll()
        progress.removeAll()
        pendingWaitMs.removeAll()
        failureCounts.removeAll()
        activeJobs.removeAll()
        terminal.removeAll()
        skippedSameLanguage.removeAll()
        pausedForAuth = false
    }

    /// Drops the URL's translation state and row. Not called on queue
    /// removal or completion (no K3 cascade: translations are paid for).
    public func remove(url: String) async {
        clearActive(url)
        setProgress(nil, for: url)
        setStatus(nil, for: url)
        failureCounts[url] = nil
        terminal.remove(url)
        skippedSameLanguage.remove(url)
        try? await translations.delete(byEnclosureURL: url)
    }
}
