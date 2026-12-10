import Foundation
import Observation
import Testing
@testable import AnycastKit

/// The polling cadence red line (02 §6 line 5, 05 §4.1): transcription 15 s
/// ±1 s, translation 10 s ±1 s — NEVER faster — plus the K27 background
/// silence / K9 translation retry cap ported by `SubtitlePollController` /
/// `TranslationPollController`.
@MainActor
@Suite(.serialized)
struct PollingRhythmTests {

    // MARK: - Manual timer

    final class ManualPollTimer: PollTimer, @unchecked Sendable {
        let milliseconds: Int64
        private let fire: @Sendable () async -> Void
        private let lock = NSLock()
        private var cancelled = false

        init(milliseconds: Int64, fire: @escaping @Sendable () async -> Void) {
            self.milliseconds = milliseconds
            self.fire = fire
        }

        private func isCancelled_() -> Bool {
            lock.lock(); defer { lock.unlock() }
            return cancelled
        }

        func tick() async {
            guard !isCancelled_() else { return }
            await fire()
        }

        func cancel() {
            lock.lock()
            cancelled = true
            lock.unlock()
        }
    }

    final class ManualPollTimerFactory: PollTimerFactory, @unchecked Sendable {
        private let lock = NSLock()
        private var _timers: [ManualPollTimer] = []

        var intervals: [Int64] {
            lock.lock(); defer { lock.unlock() }
            return _timers.map(\.milliseconds)
        }

        var timers: [ManualPollTimer] {
            lock.lock(); defer { lock.unlock() }
            return _timers
        }

        func periodic(milliseconds: Int64, fire: @escaping @Sendable () async -> Void) -> any PollTimer {
            let timer = ManualPollTimer(milliseconds: milliseconds, fire: fire)
            lock.lock()
            _timers.append(timer)
            lock.unlock()
            return timer
        }
    }

    // MARK: - Helpers

    private func makeDatabase() async throws -> (AppDatabase, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("poll-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try await AppDatabase.openAt(directory.appendingPathComponent("anycast.db"))
        return (database, directory)
    }

    private func makeAPI() -> APIClient {
        APIClient(
            client: HTTPClient(protocolClasses: [L2ContractTests.ReplayProtocol.self]),
            tokenProvider: { "test-token" }
        )
    }

    // MARK: - Subtitle poller (V2 Modal)

    private func v2SucceededJSON(
        language: String = "en",
        granularity: String = "word",
        segments: String = #"[{"id":0,"start":0.0,"end":4.0,"text":"Hello","words":[{"w":"Hello","s":0.0,"e":1.0}]},{"id":1,"start":4.2,"end":8.2,"text":"World","words":[{"w":"World","s":4.2,"e":5.2}]}]"#
    ) -> String {
        """
        {
          "status": "succeeded",
          "episode_key": "0000000000000000000000000000000000000000000000000000000000000000",
          "poll_after_ms": null,
          "data": {
            "schema_version": 1,
            "engine": "cohere-transcribe-2.0",
            "granularity": "\(granularity)",
            "transcript_mode": "verbatim",
            "detected_language": "\(language)",
            "duration": 8.2,
            "paragraphs": null,
            "segments": \(segments)
          }
        }
        """
    }

    @Test("subtitle poller V2: 5s base cadence, honors server poll_after_ms backoff, idle rounds emit nothing")
    func subtitleCadence() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let factory = ManualPollTimerFactory()
        let controller = SubtitlePollController(
            api: makeAPI(),
            subtitles: database.subtitleRepository(),
            timerFactory: factory
        )

        L2ContractTests.ReplayProtocol.reset { req in
            if req.httpMethod == "POST" {
                return .response(status: 200, body: #"{"status":"queued","episode_key":"k","job_id":"j1","poll_after_ms":5000}"#)
            }
            return .response(status: 200, body: #"{"status":"processing","episode_key":"k","job_id":"j1","poll_after_ms":10000}"#)
        }
        await controller.start()

        #expect(factory.intervals == [SubtitlePollController.pollIntervalMilliseconds])
        #expect(SubtitlePollController.pollIntervalMilliseconds == 5_000)

        // No processing entries → a full round emits zero requests.
        await factory.timers.first!.tick()
        #expect(L2ContractTests.ReplayProtocol.requests().isEmpty,
                "idle rounds must not hit the server")

        // add() hits POST /api/v2/transcripts (poll_after_ms = 5000).
        await controller.add(url: "https://x.example/ep1.mp3")
        #expect(L2ContractTests.ReplayProtocol.requests().count == 1)
        #expect(L2ContractTests.ReplayProtocol.requests().first?.url?.path == "/api/v2/transcripts")

        // 1st 5s tick polls GET /api/v2/transcripts/{key}?fields=status, which returns poll_after_ms=10000.
        await factory.timers.first!.tick()
        #expect(L2ContractTests.ReplayProtocol.requests().count == 2)
        #expect(L2ContractTests.ReplayProtocol.requests().last?.url?.query == "fields=status")

        // 2nd 5s tick skips because 10000ms backoff requires two 5s ticks.
        await factory.timers.first!.tick()
        #expect(L2ContractTests.ReplayProtocol.requests().count == 2,
                "must honor server poll_after_ms backoff")

        // 3rd 5s tick (10s elapsed) polls again.
        await factory.timers.first!.tick()
        #expect(L2ContractTests.ReplayProtocol.requests().count == 3)
    }

    @Test("subtitle poller V2: background 5xx keeps processing silently; background 401 pauses silently without popup")
    func subtitleBackgroundSilence() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let factory = ManualPollTimerFactory()
        let controller = SubtitlePollController(
            api: makeAPI(),
            subtitles: database.subtitleRepository(),
            timerFactory: factory
        )
        let loginFired = L2ContractTests.Locked(false)
        controller.onLoginRequired = { loginFired.with { $0 = true } }

        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 200, body: #"{"status":"queued","episode_key":"k","job_id":"j1","poll_after_ms":5000}"#)
        }
        await controller.add(url: "https://x.example/ep1.mp3") // → processing (in-memory)

        // Background round hits 500: silent, processing survives.
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 500, body: #"{"error":{"code":"INTERNAL_ERROR","message":"boom","retryable":true}}"#)
        }
        await controller.refreshProcessing()
        #expect(controller.statuses["https://x.example/ep1.mp3"] == "processing",
                "transient 5xx must not roll the UI back to Generate")

        // Background 401: pauses silently without popping a login sheet over playback.
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 401, body: #"{"error":{"code":"UNAUTHORIZED","message":"Unauthorized","retryable":false}}"#)
        }
        await controller.refreshProcessing()
        #expect(!loginFired.with { $0 }, "background 401 must pause silently without interrupting playback")
        #expect(controller.statuses["https://x.example/ep1.mp3"] == "processing")

        // Subsequent background round while paused emits zero requests.
        L2ContractTests.ReplayProtocol.reset { _ in .response(status: 200, body: "{}") }
        await controller.refreshProcessing()
        #expect(L2ContractTests.ReplayProtocol.requests().isEmpty)
    }

    @Test("subtitle poller V2: background 403 FORBIDDEN and status=missing mark failed without re-POSTing")
    func subtitleBackgroundNeverAutoResubmits() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let controller = SubtitlePollController(
            api: makeAPI(),
            subtitles: database.subtitleRepository(),
            timerFactory: ManualPollTimerFactory()
        )
        let forbiddenURL = "https://x.example/ep-forbidden.mp3"
        let missingURL = "https://x.example/ep-missing.mp3"

        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 200, body: #"{"status":"queued","episode_key":"k","job_id":"j1","poll_after_ms":5000}"#)
        }
        await controller.add(url: forbiddenURL)
        await controller.add(url: missingURL)
        #expect(controller.statuses[forbiddenURL] == "processing")
        #expect(controller.statuses[missingURL] == "processing")

        let forbiddenKey = APIClient.episodeKey(forEnclosureURL: forbiddenURL)
        L2ContractTests.ReplayProtocol.reset { req in
            if req.url?.path.contains(forbiddenKey) == true {
                return .response(status: 403, body: #"{"error":{"code":"FORBIDDEN","message":"Not unlocked","retryable":false}}"#)
            }
            return .response(status: 200, body: #"{"status":"missing","episode_key":"k","poll_after_ms":null}"#)
        }
        await controller.refreshProcessing()

        let requests = L2ContractTests.ReplayProtocol.requests()
        #expect(requests.allSatisfy { $0.httpMethod == "GET" },
                "background polling must never issue POST /api/v2/transcripts and consume quota")
        #expect(controller.statuses[forbiddenURL] == "failed")
        #expect(controller.statuses[missingURL] == "failed")
    }

    @Test("subtitle add() V2: succeeded persists row + .json.gz; failed deletes both; quota 403 surfaces")
    func subtitleAddBranches() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let wordStore = TranscriptWordStore(directory: databaseDirectory.appendingPathComponent("Transcripts"))
        let repo = database.subtitleRepository(wordStore: wordStore)
        let controller = SubtitlePollController(
            api: makeAPI(),
            subtitles: repo,
            timerFactory: ManualPollTimerFactory()
        )
        let url = "https://x.example/ep1.mp3"

        // Immediate succeeded (server cache hit) → persists SQLite row + .json.gz.
        let succeededBody = v2SucceededJSON()
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 200, body: succeededBody)
        }
        let ok = await controller.add(url: url)
        #expect(ok == nil)
        #expect(controller.statuses[url] == "succeeded")
        let stored = try await repo.get(byEnclosureURL: url)
        #expect(stored?.status == "succeeded")
        #expect(stored?.language == "en")
        #expect(stored?.granularity == "word")
        #expect(stored?.engine == "cohere-transcribe-2.0")
        #expect((stored?.segments ?? []).count == 2)
        #expect(await repo.loadWordPayload(for: stored!)?.segments.first?.words?.count == 1)

        // failed → local row + .json.gz removed.
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 200, body: #"{"status":"failed","episode_key":"k","error":{"code":"TRANSCRIPTION_FAILED","message":"decode failed","retryable":true}}"#)
        }
        await controller.add(url: url)
        #expect(controller.statuses[url] == "failed")
        #expect(try await repo.get(byEnclosureURL: url) == nil)

        // User-triggered 403 quota → V2 error message surfaces and optimistic flag rolls back.
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 403, body: #"{"error":{"code":"QUOTA_EXCEEDED_FREE","message":"Insufficient transcription quota","retryable":false}}"#)
        }
        let quota = await controller.add(url: url)
        #expect(quota == .errorMessage("Insufficient transcription quota"))
        #expect(controller.statuses[url] == "failed",
                "a refused add restores the status from before the optimistic processing flag")

        let fresh = "https://x.example/ep-quota.mp3"
        let freshQuota = await controller.add(url: fresh)
        #expect(freshQuota == .errorMessage("Insufficient transcription quota"))
        #expect(controller.statuses[fresh] == nil,
                "a refused add on a never-started episode does not stick on Generating")
    }

    @Test("subtitle background status -> full fetch persists word transcript")
    func subtitleBackgroundStatusThenFull() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let wordStore = TranscriptWordStore(directory: databaseDirectory.appendingPathComponent("Transcripts"))
        let repo = database.subtitleRepository(wordStore: wordStore)
        let controller = SubtitlePollController(
            api: makeAPI(),
            subtitles: repo,
            timerFactory: ManualPollTimerFactory()
        )
        let url = "https://x.example/ep-async.mp3"

        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 200, body: #"{"status":"queued","episode_key":"k","job_id":"j1","poll_after_ms":5000}"#)
        }
        await controller.add(url: url)
        #expect(controller.statuses[url] == "processing")

        let fullBody = v2SucceededJSON(language: "zh")
        L2ContractTests.ReplayProtocol.reset { req in
            if req.url?.query == "fields=status" {
                return .response(status: 200, body: #"{"status":"succeeded","episode_key":"k","poll_after_ms":null,"meta":{"engine":"cohere-transcribe-2.0","granularity":"word","detected_language":"zh","duration":8,"segment_count":2,"word_count":2}}"#)
            }
            return .response(status: 200, body: fullBody)
        }
        await controller.refreshProcessing()
        #expect(controller.statuses[url] == "succeeded")
        #expect(L2ContractTests.ReplayProtocol.requests().map { $0.url?.query } == ["fields=status", "fields=full"])
        let stored = try await repo.get(byEnclosureURL: url)
        #expect(stored?.language == "zh")
        #expect(stored?.wordPayloadPath != nil)
    }

    @Test("succeeded without a persistable row stays processing (no permanent spinner)")
    func subtitleSucceededRequiresPersistedRow() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let controller = SubtitlePollController(
            api: makeAPI(),
            subtitles: database.subtitleRepository(),
            timerFactory: ManualPollTimerFactory()
        )
        let url = "https://x.example/ep-nolang.mp3"

        // Server says succeeded with blank detected_language — insert gate rejects.
        let badBody = v2SucceededJSON(language: "")
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 200, body: badBody)
        }
        let signal = await controller.add(url: url)
        #expect(signal == nil)
        #expect(controller.statuses[url] == "processing",
                "unpersisted succeeded must keep polling")
        #expect(try await database.subtitleRepository().get(byEnclosureURL: url) == nil)
        let seeded = try await database.subtitleRepository().listStatuses()
        #expect(seeded[url] == nil,
                "foreground start() must not reseed a succeeded status with no row")

        controller.markUnusable(url: url)
        #expect(controller.statuses[url] == "processing")

        // Next round with complete payload persists and advertises succeeded.
        let goodBody = v2SucceededJSON(language: "en")
        L2ContractTests.ReplayProtocol.reset { req in
            if req.url?.query == "fields=status" {
                return .response(status: 200, body: #"{"status":"succeeded","episode_key":"k","poll_after_ms":null}"#)
            }
            return .response(status: 200, body: goodBody)
        }
        await controller.refreshProcessing()
        #expect(controller.statuses[url] == "succeeded")
        let stored = try await database.subtitleRepository().get(byEnclosureURL: url)
        #expect(stored?.language == "en")
        #expect(stored?.segments?.first?.text == "Hello")
    }

    @Test("a blank stored payload is not advertised as succeeded")
    func subtitleBlankStoredRowStaysProcessing() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let controller = SubtitlePollController(
            api: makeAPI(),
            subtitles: database.subtitleRepository(),
            timerFactory: ManualPollTimerFactory()
        )
        let url = "https://x.example/ep-blank.mp3"
        try await database.subtitleRepository().insert(SubtitleRow(
            enclosureUrl: url,
            status: "succeeded",
            subtitle: "   ",
            language: "en"
        ))

        let badBody = v2SucceededJSON(language: "")
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 200, body: badBody)
        }
        await controller.add(url: url)
        #expect(controller.statuses[url] == "processing")
        #expect(try await database.subtitleRepository().get(byEnclosureURL: url) == nil,
                "an unusable row must not survive to reseed succeeded on next start()")
    }

    @Test("an unpersistable succeeded response keeps an already usable row")
    func subtitleUnpersistableSucceededKeepsUsableRow() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let controller = SubtitlePollController(
            api: makeAPI(),
            subtitles: database.subtitleRepository(),
            timerFactory: ManualPollTimerFactory()
        )
        let url = "https://x.example/ep-kept.mp3"
        try await database.subtitleRepository().insert(SubtitleRow(
            enclosureUrl: url,
            status: "succeeded",
            subtitle: SubtitleSegment.encode([SubtitleSegment(start: 0, end: 1, text: "Kept")]),
            language: "en"
        ))

        let badBody = v2SucceededJSON(language: "")
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 200, body: badBody)
        }
        await controller.add(url: url)
        #expect(controller.statuses[url] == "succeeded")
        let stored = try await database.subtitleRepository().get(byEnclosureURL: url)
        #expect(stored?.language == "en")
        #expect(stored?.segments?.first?.text == "Kept")
    }

    @Test("login-cancel rollback: processing entries clear, succeeded and other statuses survive")
    func subtitleLoginCancelRollbackRevertsProcessing() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let controller = SubtitlePollController(
            api: makeAPI(),
            subtitles: database.subtitleRepository(),
            timerFactory: ManualPollTimerFactory()
        )
        let pending = "https://x.example/ep1.mp3"
        let done = "https://x.example/ep2.mp3"
        let passthrough = "https://x.example/ep3.mp3"

        try await seedSubtitle(database: database, url: done, language: "en")
        try await database.subtitleRepository().insert(SubtitleRow(
            enclosureUrl: passthrough,
            status: "queued",
            subtitle: SubtitleSegment.encode([SubtitleSegment(start: 0, end: 4, text: "Hi")]),
            language: "en"
        ))
        await controller.start()
        #expect(controller.statuses[done] == "succeeded")
        #expect(controller.statuses[passthrough] == "queued")

        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 200, body: #"{"status":"queued","episode_key":"k","poll_after_ms":5000}"#)
        }
        await controller.add(url: pending)
        #expect(controller.statuses[pending] == "processing")

        controller.cancelLoginGatedProcessing()

        #expect(controller.statuses[pending] == nil,
                "processing entries roll back to an absent key (Generate button)")
        #expect(controller.statuses[done] == "succeeded",
                "succeeded entries are real server state and must survive")
        #expect(controller.statuses[passthrough] == "queued",
                "non-processing pass-through statuses must survive")
    }

    @Test("login-cancel rollback: a round after rollback emits no request for the reverted URL")
    func subtitleLoginCancelRollbackStopsPolling() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let factory = ManualPollTimerFactory()
        let controller = SubtitlePollController(
            api: makeAPI(),
            subtitles: database.subtitleRepository(),
            timerFactory: factory
        )
        let url = "https://x.example/ep1.mp3"

        await controller.start()
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 200, body: #"{"status":"processing","episode_key":"k","poll_after_ms":5000}"#)
        }
        await controller.add(url: url)

        await controller.refreshProcessing()
        #expect(!L2ContractTests.ReplayProtocol.requests().isEmpty)

        controller.cancelLoginGatedProcessing()
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 401, body: "Unauthorized")
        }

        await factory.timers.first!.tick()
        #expect(L2ContractTests.ReplayProtocol.requests().isEmpty,
                "a reverted URL must not be polled anymore")
    }

    @Test("login-cancel rollback: add() → loginRequired keeps processing until the rollback clears it")
    func subtitleLoginCancelAfterLoginRequired() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let controller = SubtitlePollController(
            api: makeAPI(),
            subtitles: database.subtitleRepository(),
            timerFactory: ManualPollTimerFactory()
        )
        let url = "https://x.example/ep1.mp3"
        let loginFired = L2ContractTests.Locked(false)
        controller.onLoginRequired = { loginFired.with { $0 = true } }

        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 401, body: #"{"error":{"code":"UNAUTHORIZED","message":"Authentication required","retryable":false}}"#)
        }
        let signal = await controller.add(url: url)
        #expect(signal == nil)
        #expect(loginFired.with { $0 })
        #expect(controller.statuses[url] == "processing")

        controller.cancelLoginGatedProcessing()
        #expect(controller.statuses[url] == nil)
        #expect(try await database.subtitleRepository().get(byEnclosureURL: url) == nil,
                "no row was persisted for the never-accepted request")
    }

    // MARK: - Translation poller

    /// Seed a succeeded subtitle row (language) as the translation input.
    private func seedSubtitle(database: AppDatabase, url: String, language: String) async throws {
        try await database.subtitleRepository().insert(SubtitleRow(
            enclosureUrl: url,
            status: "succeeded",
            subtitle: SubtitleSegment.encode([SubtitleSegment(start: 0, end: 4, text: "Hi")]),
            language: language
        ))
    }

    @Test("translation poller: exactly 10s cadence; requires a target language and a succeeded subtitle")
    func translationCadence() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let factory = ManualPollTimerFactory()
        let url = "https://x.example/ep1.mp3"
        try await seedSubtitle(database: database, url: url, language: "en")

        let subtitleStatuses: @MainActor () -> [String: String] = { [url: "succeeded"] }
        var language = "zh"
        let controller = TranslationPollController(
            api: makeAPI(),
            translations: database.translationRepository(),
            subtitles: database.subtitleRepository(),
            targetLanguage: { language },
            subtitleStatuses: subtitleStatuses,
            timerFactory: factory
        )

        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 200, body: #"{"translation":[{"start":0.0,"end":4.0,"text":"你好"}]}"#)
        }

        // No target language → a round emits nothing (language "" = off).
        language = ""
        controller.start()
        #expect(factory.intervals == [TranslationPollController.pollIntervalMilliseconds])
        #expect(TranslationPollController.pollIntervalMilliseconds == 10_000)
        await factory.timers.first!.tick()
        #expect(L2ContractTests.ReplayProtocol.requests().isEmpty)

        // Language set → one request per round.
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 200, body: #"{"translation":null}"#)
        }
        language = "zh"
        await factory.timers.first!.tick()
        let afterFirst = L2ContractTests.ReplayProtocol.requests().count
        #expect(afterFirst == 1)
        await factory.timers.first!.tick()
        #expect(L2ContractTests.ReplayProtocol.requests().count == afterFirst + 1)
    }

    @Test("translation: detected == target skips the request; cached row short-circuits")
    func translationSkips() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let url = "https://x.example/ep1.mp3"

        // Same language → no request, ever.
        try await seedSubtitle(database: database, url: url, language: "zh")
        let controller = TranslationPollController(
            api: makeAPI(),
            translations: database.translationRepository(),
            subtitles: database.subtitleRepository(),
            targetLanguage: { "zh" },
            subtitleStatuses: { [url: "succeeded"] },
            timerFactory: ManualPollTimerFactory()
        )
        L2ContractTests.ReplayProtocol.reset { _ in .response(status: 200, body: "{}") }
        await controller.refresh()
        #expect(L2ContractTests.ReplayProtocol.requests().isEmpty,
                "same-language subtitles are skipped without a request")

        // Cached translation → succeeded without a request.
        try await database.translationRepository().insert(TranslationRow(
            enclosureUrl: url, status: "succeeded",
            translation: SubtitleSegment.encode([SubtitleSegment(start: 0, end: 4, text: "你好")]),
            language: "de"
        ))
        let deController = TranslationPollController(
            api: makeAPI(),
            translations: database.translationRepository(),
            subtitles: database.subtitleRepository(),
            targetLanguage: { "de" },
            subtitleStatuses: { [url: "succeeded"] },
            timerFactory: ManualPollTimerFactory()
        )
        // detected=en, target=de; the cached row (language=de) short-circuits.
        try await seedSubtitle(database: database, url: url, language: "en")
        await deController.refresh()
        #expect(L2ContractTests.ReplayProtocol.requests().isEmpty)
        #expect(deController.statuses[url] == "succeeded")
    }

    @Test("translation K9: five consecutive failures stop the loop for that URL")
    func translationRetryCap() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let url = "https://x.example/ep1.mp3"
        try await seedSubtitle(database: database, url: url, language: "en")

        let controller = TranslationPollController(
            api: makeAPI(),
            translations: database.translationRepository(),
            subtitles: database.subtitleRepository(),
            targetLanguage: { "zh" },
            subtitleStatuses: { [url: "succeeded"] },
            timerFactory: ManualPollTimerFactory()
        )

        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 200, body: #"{"translation":null}"#)
        }
        for _ in 0..<5 {
            await controller.refresh()
        }
        #expect(controller.statuses[url] == "failed", "K9: cap reached → failure state")
        let requestCount = L2ContractTests.ReplayProtocol.requests().count
        #expect(requestCount == TranslationPollController.failureCap)

        // Further rounds emit nothing — the forever-retry of the old build
        // is gone.
        await controller.refresh()
        await controller.refresh()
        #expect(L2ContractTests.ReplayProtocol.requests().count == requestCount)

        // A language switch resets the map (Dart setTargetLanguage).
        controller.resetForLanguageChange()
        #expect(controller.statuses.isEmpty)
    }

    @Test("a retrying translation stays processing without re-notifying observers each round")
    func translationRetryIsQuiet() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let url = "https://x.example/ep1.mp3"
        try await seedSubtitle(database: database, url: url, language: "en")

        let controller = TranslationPollController(
            api: makeAPI(),
            translations: database.translationRepository(),
            subtitles: database.subtitleRepository(),
            targetLanguage: { "zh" },
            subtitleStatuses: { [url: "succeeded"] },
            timerFactory: ManualPollTimerFactory()
        )
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 200, body: #"{"translation":null}"#)
        }
        await controller.refresh()
        #expect(controller.statuses[url] == "processing")

        final class Flag: @unchecked Sendable { var fired = false }
        let flag = Flag()
        withObservationTracking { _ = controller.statuses } onChange: { flag.fired = true }
        await controller.refresh()
        #expect(controller.statuses[url] == "processing")
        #expect(!flag.fired, "an unchanged status must not re-render the cards and transcript page")
    }

    @Test("translation success persists the row with the encoded payload")
    func translationPersists() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let url = "https://x.example/ep1.mp3"
        try await seedSubtitle(database: database, url: url, language: "en")

        let controller = TranslationPollController(
            api: makeAPI(),
            translations: database.translationRepository(),
            subtitles: database.subtitleRepository(),
            targetLanguage: { "zh" },
            subtitleStatuses: { [url: "succeeded"] },
            timerFactory: ManualPollTimerFactory()
        )
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 200, body: #"{"translation":[{"start":0.0,"end":4.0,"text":"你好"}]}"#)
        }
        await controller.refresh()
        #expect(controller.statuses[url] == "succeeded")
        let stored = try await database.translationRepository().get(byEnclosureURL: url, language: "zh")
        #expect(stored != nil)
        #expect((stored?.segments ?? []).first?.text == "你好")
    }
}
