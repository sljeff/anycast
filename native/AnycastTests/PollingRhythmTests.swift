import Foundation
import Observation
import Testing
@testable import AnycastKit

/// The polling cadence contract for the V2 async pollers: transcription ticks
/// at 5 s and translation at 2 s (the server hands out 2–4 s `poll_after_ms`
/// for active chunked jobs), plus the K27 background silence / K9 translation
/// retry cap ported by `SubtitlePollController` / `TranslationPollController`.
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

    // MARK: - Translation poller (V2 async chunked jobs)

    /// Seed a succeeded subtitle row (language) as the translation input.
    private func seedSubtitle(database: AppDatabase, url: String, language: String) async throws {
        try await database.subtitleRepository().insert(SubtitleRow(
            enclosureUrl: url,
            status: "succeeded",
            subtitle: SubtitleSegment.encode([SubtitleSegment(start: 0, end: 4, text: "Hi")]),
            language: language
        ))
    }

    private func translationDataJSON(id: Int = 0, text: String = "你好") -> String {
        """
        {"schema_version":1,"episode_key":"k","source_engine":"cohere-transcribe-2.0",
         "source_language":"en","target_language":"zh","model":"deepinfra/test","prompt_version":1,
         "segment_count":1,"segments":[{"id":\(id),"start":0.0,"end":4.0,"text":"\(text)"}]}
        """
    }

    private func translationSucceededJSON(sameLanguage: Bool = false) -> String {
        """
        {"status":"succeeded","episode_key":"k","language":"zh","same_language":\(sameLanguage),
         "poll_after_ms":null,"data":\(translationDataJSON())}
        """
    }

    private func translationQueuedJSON(
        status: String = "queued",
        completed: Int = 0,
        total: Int = 3,
        pollAfter: Int = 2_000
    ) -> String {
        """
        {"status":"\(status)","episode_key":"k","language":"zh",
         "progress":{"completed_chunks":\(completed),"total_chunks":\(total)},
         "poll_after_ms":\(pollAfter)}
        """
    }

    private func makeTranslationController(
        database: AppDatabase,
        url: String,
        language: @escaping @MainActor () -> String,
        timerFactory: ManualPollTimerFactory
    ) -> TranslationPollController {
        TranslationPollController(
            api: makeAPI(),
            translations: database.translationRepository(),
            subtitles: database.subtitleRepository(),
            targetLanguage: language,
            subtitleStatuses: { [url: "succeeded"] },
            timerFactory: timerFactory
        )
    }

    @Test("translation poller V2: 2s tick, no target language is silent, first round POSTs the V2 job")
    func translationCadence() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let factory = ManualPollTimerFactory()
        let url = "https://x.example/ep1.mp3"
        try await seedSubtitle(database: database, url: url, language: "en")

        var language = ""
        let controller = makeTranslationController(
            database: database, url: url, language: { language }, timerFactory: factory
        )
        let queued = translationQueuedJSON()
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 202, body: queued)
        }

        controller.start()
        #expect(factory.intervals == [TranslationPollController.pollIntervalMilliseconds])
        #expect(TranslationPollController.pollIntervalMilliseconds == 2_000,
                "the V2 server asks for 2–4 s polls on active jobs")

        // No target language → a round emits nothing (language "" = off).
        await factory.timers.first!.tick()
        #expect(L2ContractTests.ReplayProtocol.requests().isEmpty)

        // Language set → one POST /api/v2/translations.
        language = "zh"
        await factory.timers.first!.tick()
        let requests = L2ContractTests.ReplayProtocol.requests()
        #expect(requests.count == 1)
        let request = requests[0]
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "https://api.anycast.website/api/v2/translations")
        #expect(request.timeoutInterval == 30)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer test-token")
        let body = (try? JSONSerialization.jsonObject(
            with: L2ContractTests.ReplayProtocol.body(of: request)
        )) as? [String: Any]
        #expect(body?["enclosure_url"] as? String == url)
        #expect(body?["language"] as? String == "zh")
        #expect(controller.statuses[url] == "processing")
        #expect(controller.progress[url] == V2TranslationProgress(completedChunks: 0, totalChunks: 3))
    }

    @Test("translation V2: poll_after_ms gates the next GET and progress updates in place")
    func translationPollAfterMs() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let factory = ManualPollTimerFactory()
        let url = "https://x.example/ep1.mp3"
        try await seedSubtitle(database: database, url: url, language: "en")
        let controller = makeTranslationController(
            database: database, url: url, language: { "zh" }, timerFactory: factory
        )

        let queued = translationQueuedJSON(status: "queued", completed: 1, total: 4, pollAfter: 3_000)
        let processing = translationQueuedJSON(status: "processing", completed: 2, total: 4, pollAfter: 3_000)
        L2ContractTests.ReplayProtocol.reset { request in
            request.httpMethod == "POST"
                ? .response(status: 202, body: queued)
                : .response(status: 200, body: processing)
        }

        controller.start()
        await factory.timers.first!.tick()
        #expect(L2ContractTests.ReplayProtocol.requests().count == 1, "phase 1 is the POST")
        #expect(controller.progress[url] == V2TranslationProgress(completedChunks: 1, totalChunks: 4))

        // 3 s wait with a 2 s tick: one tick leaves 1 s, the next polls.
        await factory.timers.first!.tick()
        #expect(L2ContractTests.ReplayProtocol.requests().count == 1, "server cadence must be respected")
        await factory.timers.first!.tick()
        let requests = L2ContractTests.ReplayProtocol.requests()
        #expect(requests.count == 2)
        #expect(requests[1].httpMethod == "GET")
        #expect(requests[1].url?.path.hasPrefix("/api/v2/translations/") == true)
        #expect(requests[1].url?.query == "fields=full")
        #expect(controller.progress[url] == V2TranslationProgress(completedChunks: 2, totalChunks: 4))
    }

    @Test("translation V2: a local row short-circuits with no request")
    func translationCachedRow() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let url = "https://x.example/ep1.mp3"
        try await seedSubtitle(database: database, url: url, language: "en")
        try await database.translationRepository().insert(TranslationRow(
            enclosureUrl: url, status: "succeeded",
            translation: V2TranslationSegment.encode([
                V2TranslationSegment(id: 0, start: 0, end: 4, text: "你好")
            ]),
            language: "zh"
        ))
        let controller = makeTranslationController(
            database: database, url: url, language: { "zh" }, timerFactory: ManualPollTimerFactory()
        )
        L2ContractTests.ReplayProtocol.reset { _ in .response(status: 200, body: "{}") }

        await controller.refresh()
        #expect(L2ContractTests.ReplayProtocol.requests().isEmpty)
        #expect(controller.statuses[url] == "succeeded")
        #expect(controller.progress[url] == nil)
    }

    @Test("translation V2: a response for a language that changed mid-flight is ignored")
    func translationStaleLanguageResponseIgnored() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let url = "https://x.example/ep1.mp3"
        try await seedSubtitle(database: database, url: url, language: "en")

        let language = L2ContractTests.Locked("zh")
        let controller = TranslationPollController(
            api: makeAPI(),
            translations: database.translationRepository(),
            subtitles: database.subtitleRepository(),
            targetLanguage: { language.with { $0 } },
            subtitleStatuses: { [url: "succeeded"] },
            timerFactory: ManualPollTimerFactory()
        )

        // The user switches target language while the POST is on the wire.
        let succeeded = translationSucceededJSON()
        L2ContractTests.ReplayProtocol.reset { _ in
            language.with { $0 = "de" }
            return .response(status: 200, body: succeeded)
        }
        await controller.refresh()

        // The zh response must not write a row or advertise a translation.
        #expect(try await database.translationRepository().get(
            byEnclosureURL: url, language: "zh"
        ) == nil, "a stale-language response must not persist its translation")
        #expect(controller.statuses[url] != "succeeded")
        #expect(controller.progress[url] == nil)

        // A language switch also resets the poller; the URL is then eligible
        // for the NEW language.
        controller.resetForLanguageChange()
        #expect(controller.statuses.isEmpty)
        #expect(controller.progress.isEmpty)

        let sentLanguage = L2ContractTests.Locked<String?>(nil)
        let deSucceeded = translationSucceededJSON()
        L2ContractTests.ReplayProtocol.reset { request in
            let body = (try? JSONSerialization.jsonObject(
                with: L2ContractTests.ReplayProtocol.body(of: request)
            )) as? [String: Any]
            sentLanguage.with { $0 = body?["language"] as? String }
            return .response(status: 200, body: deSucceeded)
        }
        await controller.refresh()
        #expect(sentLanguage.with { $0 } == "de")
        #expect(controller.statuses[url] == "succeeded")
    }

    @Test("translation V2: same_language skips the row write and stops re-requesting this session")
    func translationSameLanguage() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let url = "https://x.example/ep1.mp3"
        try await seedSubtitle(database: database, url: url, language: "en")
        let controller = makeTranslationController(
            database: database, url: url, language: { "zh" }, timerFactory: ManualPollTimerFactory()
        )
        let sameLanguage = translationSucceededJSON(sameLanguage: true)
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 200, body: sameLanguage)
        }

        await controller.refresh()
        #expect(controller.statuses[url] == nil,
                "same_language maps to .mono (nil), never a succeeded translation")
        #expect(controller.progress[url] == nil)
        #expect(try await database.translationRepository().get(
            byEnclosureURL: url, language: "zh"
        ) == nil, "a passthrough answer must not be persisted as a translation")

        await controller.refresh()
        #expect(L2ContractTests.ReplayProtocol.requests().count == 1,
                "the same-language answer must be requested once per language session")

        // A language reset makes the URL eligible again.
        controller.resetForLanguageChange()
        await controller.refresh()
        #expect(L2ContractTests.ReplayProtocol.requests().count == 2)
    }

    @Test("translation V2: POST 202 → GET processing → GET succeeded writes v2Segments and clears progress")
    func translationTwoPhase() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let url = "https://x.example/ep1.mp3"
        try await seedSubtitle(database: database, url: url, language: "en")
        let controller = makeTranslationController(
            database: database, url: url, language: { "zh" }, timerFactory: ManualPollTimerFactory()
        )

        let gets = L2ContractTests.Locked(0)
        let queued = translationQueuedJSON(status: "queued", completed: 0, total: 3)
        let processing = translationQueuedJSON(status: "processing", completed: 2, total: 3)
        let succeeded = translationSucceededJSON()
        L2ContractTests.ReplayProtocol.reset { request in
            if request.httpMethod == "POST" {
                return .response(status: 202, body: queued)
            }
            let count = gets.with { $0 += 1; return $0 }
            return .response(status: 200, body: count == 1 ? processing : succeeded)
        }

        await controller.refresh()
        #expect(controller.statuses[url] == "processing")
        #expect(controller.progress[url] == V2TranslationProgress(completedChunks: 0, totalChunks: 3))

        await controller.refresh()
        #expect(controller.progress[url] == V2TranslationProgress(completedChunks: 2, totalChunks: 3))
        #expect(controller.statuses[url] == "processing")

        await controller.refresh()
        #expect(controller.statuses[url] == "succeeded")
        #expect(controller.progress[url] == nil)
        let stored = try await database.translationRepository().get(
            byEnclosureURL: url, language: "zh"
        )
        let segments = try #require(stored?.v2Segments)
        #expect(segments.first?.id == 0)
        #expect(segments.first?.text == "你好")
        #expect(L2ContractTests.ReplayProtocol.requests().map(\.httpMethod) == ["POST", "GET", "GET"])
    }

    @Test("translation V2: 401 pauses silently and setActive(true) resumes")
    func translationPausesOn401() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let factory = ManualPollTimerFactory()
        let url = "https://x.example/ep1.mp3"
        try await seedSubtitle(database: database, url: url, language: "en")
        let controller = makeTranslationController(
            database: database, url: url, language: { "zh" }, timerFactory: factory
        )

        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 401, body: #"{"error":{"code":"UNAUTHORIZED","message":"Authentication required","retryable":false}}"#)
        }
        await controller.refresh()
        #expect(controller.statuses[url] == nil, "401 must not leave a translating pill")
        #expect(controller.progress[url] == nil)

        // Paused: another round emits nothing.
        await controller.refresh()
        #expect(L2ContractTests.ReplayProtocol.requests().count == 1)

        let succeeded = translationSucceededJSON()
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 200, body: succeeded)
        }
        await controller.setActive(true)
        #expect(controller.statuses[url] == "succeeded")
        #expect(L2ContractTests.ReplayProtocol.requests().count == 1)
    }

    @Test("translation V2: 403 ends the language session silently without retry loops")
    func translationTerminal403() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let url = "https://x.example/ep1.mp3"
        try await seedSubtitle(database: database, url: url, language: "en")
        let controller = makeTranslationController(
            database: database, url: url, language: { "zh" }, timerFactory: ManualPollTimerFactory()
        )
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 403, body: #"{"error":{"code":"FORBIDDEN","message":"Unlock first","retryable":false}}"#)
        }

        await controller.refresh()
        #expect(controller.statuses[url] == nil)
        #expect(controller.progress[url] == nil)
        await controller.refresh()
        #expect(L2ContractTests.ReplayProtocol.requests().count == 1,
                "a terminal answer must not be retried in this language session")
    }

    @Test("translation V2: resumeAfterAuthChange clears the 401 pause and 403 terminal marks")
    func translationResumeAfterAuthChange() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let pausedURL = "https://x.example/ep-auth.mp3"
        let terminalURL = "https://x.example/ep-terminal.mp3"
        try await seedSubtitle(database: database, url: pausedURL, language: "en")
        try await seedSubtitle(database: database, url: terminalURL, language: "en")

        // 401 pauses every round until auth changes.
        let paused = makeTranslationController(
            database: database, url: pausedURL, language: { "zh" },
            timerFactory: ManualPollTimerFactory()
        )
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 401, body: #"{"error":{"code":"UNAUTHORIZED","message":"Authentication required","retryable":false}}"#)
        }
        await paused.refresh()
        #expect(paused.statuses[pausedURL] == nil)
        await paused.refresh()
        #expect(L2ContractTests.ReplayProtocol.requests().count == 1, "a paused round emits nothing")

        paused.resumeAfterAuthChange()
        let succeeded = translationSucceededJSON()
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 200, body: succeeded)
        }
        await paused.refresh()
        #expect(paused.statuses[pausedURL] == "succeeded")

        // 403 ends the URL's session silently; an auth change makes it eligible.
        let terminal = makeTranslationController(
            database: database, url: terminalURL, language: { "zh" },
            timerFactory: ManualPollTimerFactory()
        )
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 403, body: #"{"error":{"code":"FORBIDDEN","message":"Unlock first","retryable":false}}"#)
        }
        await terminal.refresh()
        #expect(terminal.statuses[terminalURL] == nil)
        await terminal.refresh()
        #expect(L2ContractTests.ReplayProtocol.requests().count == 1, "a terminal URL is not retried")

        terminal.resumeAfterAuthChange()
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 200, body: succeeded)
        }
        await terminal.refresh()
        #expect(terminal.statuses[terminalURL] == "succeeded")
    }

    @Test("translation V2: a retryable failed job backs off 10 s before re-POSTing and still hits the K9 cap")
    func translationRetryableFailureBackoff() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let url = "https://x.example/ep-backoff.mp3"
        try await seedSubtitle(database: database, url: url, language: "en")
        let factory = ManualPollTimerFactory()
        let controller = makeTranslationController(
            database: database, url: url, language: { "zh" }, timerFactory: factory
        )
        let queued = translationQueuedJSON(status: "queued", completed: 0, total: 3, pollAfter: 2_000)
        let failed = #"{"status":"failed","episode_key":"k","language":"zh","poll_after_ms":null,"error":{"code":"TRANSLATION_FAILED","message":"Transient","retryable":true}}"#
        L2ContractTests.ReplayProtocol.reset { request in
            request.httpMethod == "POST"
                ? .response(status: 202, body: queued)
                : .response(status: 200, body: failed)
        }

        controller.start()
        await factory.timers.first!.tick()
        #expect(L2ContractTests.ReplayProtocol.requests().count == 1, "phase 1 POST")
        await factory.timers.first!.tick()
        #expect(L2ContractTests.ReplayProtocol.requests().count == 2, "poll_after_ms elapsed → GET")

        // The retryable job failure sets a 10 s backoff: four 2 s ticks
        // leave 2 s on the clock and emit nothing.
        for _ in 0..<4 {
            await factory.timers.first!.tick()
        }
        #expect(L2ContractTests.ReplayProtocol.requests().count == 2,
                "no re-POST during the 10 s backoff")

        // The fifth tick clears the backoff and re-POSTs.
        await factory.timers.first!.tick()
        #expect(L2ContractTests.ReplayProtocol.requests().count == 3)
        #expect(L2ContractTests.ReplayProtocol.requests().last?.httpMethod == "POST")

        // The K9 cap still ends the loop; direct refreshes ignore waits.
        for _ in 0..<12 {
            await controller.refresh()
        }
        #expect(controller.statuses[url] == "failed")
        let requestCount = L2ContractTests.ReplayProtocol.requests().count
        await controller.refresh()
        #expect(L2ContractTests.ReplayProtocol.requests().count == requestCount,
                "a capped URL leaves the loop")
    }

    @Test("translation V2: retryable 429 honors Retry-After silently; the daily budget is terminal")
    func translationRateLimited() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let factory = ManualPollTimerFactory()
        let url = "https://x.example/ep1.mp3"
        try await seedSubtitle(database: database, url: url, language: "en")
        let controller = makeTranslationController(
            database: database, url: url, language: { "zh" }, timerFactory: factory
        )
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(
                status: 429,
                body: #"{"error":{"code":"RATE_LIMITED","message":"Too many","retryable":true}}"#
            )
        }

        controller.start()
        await factory.timers.first!.tick()
        #expect(L2ContractTests.ReplayProtocol.requests().count == 1)
        #expect(controller.statuses[url] == "processing")

        // Retry-After = 60 s: the next 2 s tick must not request again.
        await factory.timers.first!.tick()
        #expect(L2ContractTests.ReplayProtocol.requests().count == 1,
                "Retry-After must gate the retry")

        // DAILY_BUDGET_EXHAUSTED (retryable false) ends silently.
        let daily = makeTranslationController(
            database: database, url: url, language: { "zh" }, timerFactory: ManualPollTimerFactory()
        )
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(
                status: 429,
                body: #"{"error":{"code":"DAILY_BUDGET_EXHAUSTED","message":"Capacity reached","retryable":false}}"#
            )
        }
        await daily.refresh()
        #expect(daily.statuses[url] == nil)
        await daily.refresh()
        #expect(L2ContractTests.ReplayProtocol.requests().count == 1)
    }

    @Test("translation V2: a non-retryable failed job stops immediately; a retryable one hits the K9 cap")
    func translationFailedJobs() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let url = "https://x.example/ep1.mp3"
        try await seedSubtitle(database: database, url: url, language: "en")

        let terminal = makeTranslationController(
            database: database, url: url, language: { "zh" }, timerFactory: ManualPollTimerFactory()
        )
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 200, body: #"{"status":"failed","episode_key":"k","language":"zh","poll_after_ms":null,"error":{"code":"TRANSLATION_FAILED","message":"Bad input","retryable":false}}"#)
        }
        await terminal.refresh()
        #expect(terminal.statuses[url] == "failed")
        await terminal.refresh()
        #expect(L2ContractTests.ReplayProtocol.requests().count == 1, "non-retryable job failure must not loop")

        let retryable = makeTranslationController(
            database: database, url: url, language: { "zh" }, timerFactory: ManualPollTimerFactory()
        )
        let attempts = L2ContractTests.Locked(0)
        let queued = translationQueuedJSON()
        L2ContractTests.ReplayProtocol.reset { request in
            attempts.with { $0 += 1 }
            if request.httpMethod == "POST" {
                return .response(status: 202, body: queued)
            }
            return .response(status: 200, body: #"{"status":"failed","episode_key":"k","language":"zh","poll_after_ms":null,"error":{"code":"TRANSLATION_FAILED","message":"Transient","retryable":true}}"#)
        }
        // A retryable failure clears the active marker, so the loop alternates
        // POST (202) and failing GET; each GET adds one strike. The first
        // strike needs two rounds.
        for _ in 0..<(2 * TranslationPollController.failureCap + 1) {
            await retryable.refresh()
        }
        #expect(retryable.statuses[url] == "failed")
        let count = L2ContractTests.ReplayProtocol.requests().count
        await retryable.refresh()
        #expect(L2ContractTests.ReplayProtocol.requests().count == count,
                "the K9 cap must leave the loop")
    }

    @Test("translation V2: resetForLanguageChange clears statuses, progress, waits and terminal marks")
    func translationResetClearsEverything() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let url = "https://x.example/ep1.mp3"
        try await seedSubtitle(database: database, url: url, language: "en")
        let controller = makeTranslationController(
            database: database, url: url, language: { "zh" }, timerFactory: ManualPollTimerFactory()
        )
        let processing = translationQueuedJSON(status: "processing", completed: 1, total: 5)
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 202, body: processing)
        }
        await controller.refresh()
        #expect(controller.progress[url] != nil)

        controller.resetForLanguageChange()
        #expect(controller.statuses.isEmpty)
        #expect(controller.progress.isEmpty)

        // A new language session may retry the same URL.
        let succeeded = translationSucceededJSON()
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 200, body: succeeded)
        }
        await controller.refresh()
        #expect(controller.statuses[url] == "succeeded")
    }

    @Test("translation progress only notifies observers when the chunk count changes")
    func translationProgressIsQuiet() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let url = "https://x.example/ep1.mp3"
        try await seedSubtitle(database: database, url: url, language: "en")
        let controller = makeTranslationController(
            database: database, url: url, language: { "zh" }, timerFactory: ManualPollTimerFactory()
        )
        let progress = translationQueuedJSON(status: "processing", completed: 1, total: 3)
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 202, body: progress)
        }
        await controller.refresh()
        #expect(controller.progress[url] == V2TranslationProgress(completedChunks: 1, totalChunks: 3))

        final class Flag: @unchecked Sendable { var fired = false }
        let flag = Flag()
        withObservationTracking { _ = controller.progress } onChange: { flag.fired = true }
        await controller.refresh()
        #expect(controller.progress[url] == V2TranslationProgress(completedChunks: 1, totalChunks: 3))
        #expect(!flag.fired, "an unchanged progress value must not tick every observer")
    }

    @Test("a retrying translation stays processing without re-notifying observers each round")
    func translationRetryIsQuiet() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let url = "https://x.example/ep1.mp3"
        try await seedSubtitle(database: database, url: url, language: "en")

        let controller = makeTranslationController(
            database: database, url: url, language: { "zh" }, timerFactory: ManualPollTimerFactory()
        )
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 500, body: "server error")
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

    @Test("translation success persists both V2 segments (with ids) and decodable legacy segments")
    func translationPersists() async throws {
        let (database, databaseDirectory) = try await makeDatabase()
        defer { SandboxCleanup.remove(databaseDirectory, closing: [database.queue]) }
        let url = "https://x.example/ep1.mp3"
        try await seedSubtitle(database: database, url: url, language: "en")

        let controller = makeTranslationController(
            database: database, url: url, language: { "zh" }, timerFactory: ManualPollTimerFactory()
        )
        let succeeded = translationSucceededJSON()
        L2ContractTests.ReplayProtocol.reset { _ in
            .response(status: 200, body: succeeded)
        }
        await controller.refresh()
        #expect(controller.statuses[url] == "succeeded")
        let stored = try #require(try await database.translationRepository().get(
            byEnclosureURL: url, language: "zh"
        ))
        #expect(stored.segments?.first?.text == "你好")
        #expect(stored.v2Segments?.first?.id == 0)
    }
}
