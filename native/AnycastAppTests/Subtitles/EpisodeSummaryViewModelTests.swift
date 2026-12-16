import Foundation
import Testing
import AnycastKit
@testable import Anycast

/// The reusable episode-summary state machine: language resolution, local
/// cache priority, fast/polled network paths, clean failure copy, bounded
/// cancellation, and converting a quote into a kept moment.
@MainActor
struct EpisodeSummaryViewModelTests {

    // MARK: - Fakes

    @MainActor
    final class FakeSummaryTransport: EpisodeSummaryTransport {
        enum FakeError: Error {
            case exhausted
        }

        var createResults: [Result<V2SummaryResponse, Error>] = []
        var getResults: [Result<V2SummaryResponse, Error>] = []
        private(set) var createCalls: [(enclosureURL: String, language: String)] = []
        private(set) var getCalls: [(episodeKey: String, language: String)] = []

        func createSummary(enclosureURL: String, language: String) async throws -> V2SummaryResponse {
            createCalls.append((enclosureURL, language))
            guard !createResults.isEmpty else { throw FakeError.exhausted }
            return try createResults.removeFirst().get()
        }

        func getSummary(episodeKey: String, language: String) async throws -> V2SummaryResponse {
            getCalls.append((episodeKey, language))
            guard !getResults.isEmpty else { throw FakeError.exhausted }
            return try getResults.removeFirst().get()
        }
    }

    nonisolated final class WaitRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Int] = []
        private var sleepStarted = false

        func record(_ milliseconds: Int) {
            lock.lock()
            values.append(milliseconds)
            sleepStarted = true
            lock.unlock()
        }

        var all: [Int] {
            lock.lock(); defer { lock.unlock() }
            return values
        }

        var hasStartedSleeping: Bool {
            lock.lock(); defer { lock.unlock() }
            return sleepStarted
        }
    }

    // MARK: - Helpers

    private let url = "https://example.test/episode.mp3"

    private func makeStore() throws -> (EpisodeSummaryStore, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("summary-vm-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (EpisodeSummaryStore(directory: directory), directory)
    }

    private func payload(tldr: String = "A short take.") -> V2SummaryPayload {
        V2SummaryPayload(
            episodeKey: APIClient.episodeKey(forEnclosureURL: url),
            language: "zh",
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

    private func makeViewModel(
        transport: FakeSummaryTransport,
        store: EpisodeSummaryStore,
        targetLanguage: String = "zh",
        detectedLanguage: String? = "en",
        sleeper: @escaping @Sendable (Int) async throws -> Void = { _ in },
        maxPollAttempts: Int = 25
    ) -> EpisodeSummaryViewModel {
        EpisodeSummaryViewModel(
            transport: transport,
            store: store,
            enclosureURL: url,
            targetLanguage: { targetLanguage },
            detectedLanguage: { detectedLanguage },
            sleeper: sleeper,
            maxPollAttempts: maxPollAttempts
        )
    }

    private func succeeded(_ payload: V2SummaryPayload) -> V2SummaryResponse {
        V2SummaryResponse(
            status: "succeeded", episodeKey: "k", language: "zh", data: payload
        )
    }

    private func processing(pollAfter: Int) -> V2SummaryResponse {
        V2SummaryResponse(
            status: "processing", episodeKey: "k", language: "zh", pollAfterMs: pollAfter
        )
    }

    private func failed(
        status: Int = 429,
        code: String = "RATE_LIMITED",
        retryable: Bool = true
    ) -> V2SummaryResponse {
        V2SummaryResponse(
            status: "failed",
            error: V2Error(status: status, code: code, message: "Failure", retryable: retryable)
        )
    }

    private func failure(_ state: EpisodeSummaryViewModel.State) -> (
        message: String, requiresLogin: Bool, retryable: Bool
    )? {
        guard case .failed(let message, let requiresLogin, let retryable) = state else {
            return nil
        }
        return (message, requiresLogin, retryable)
    }

    // MARK: - Language resolution

    @Test("Summary language follows target, then detected, then English")
    func languageResolution() {
        #expect(EpisodeSummaryViewModel.resolveSummaryLanguage(
            targetLanguage: "fr", detectedLanguage: "en"
        ) == "fr")
        #expect(EpisodeSummaryViewModel.resolveSummaryLanguage(
            targetLanguage: "  ", detectedLanguage: "en"
        ) == "en")
        #expect(EpisodeSummaryViewModel.resolveSummaryLanguage(
            targetLanguage: "", detectedLanguage: nil
        ) == "en")
        #expect(EpisodeSummaryViewModel.resolveSummaryLanguage(
            targetLanguage: "", detectedLanguage: "en-US"
        ) == "en")
        #expect(EpisodeSummaryViewModel.resolveSummaryLanguage(
            targetLanguage: "", detectedLanguage: "zh-TW"
        ) == "zh_hant")
        #expect(EpisodeSummaryViewModel.resolveSummaryLanguage(
            targetLanguage: " ZH ", detectedLanguage: "en"
        ) == "zh")
        // An unknown detected code falls back to English instead of sending
        // a language the backend rejects.
        #expect(EpisodeSummaryViewModel.resolveSummaryLanguage(
            targetLanguage: "", detectedLanguage: "klingon"
        ) == "en")
    }

    // MARK: - Cache

    @Test("A local cache hit shows instantly and never touches the network")
    func cacheHitSkipsNetwork() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cached = payload(tldr: "Cached")
        try await store.save(cached, forEnclosureURL: url, language: "zh")

        let transport = FakeSummaryTransport()
        let viewModel = makeViewModel(transport: transport, store: store)
        await viewModel.load()

        #expect(viewModel.state == .loaded(cached))
        #expect(transport.createCalls.isEmpty)
        #expect(transport.getCalls.isEmpty)
    }

    @Test("Retry skips the cache and fetches a fresh summary")
    func retrySkipsCache() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        try await store.save(payload(tldr: "Cached"), forEnclosureURL: url, language: "zh")

        let transport = FakeSummaryTransport()
        let fresh = payload(tldr: "Fresh")
        transport.createResults = [.success(succeeded(fresh))]
        let viewModel = makeViewModel(transport: transport, store: store)

        await viewModel.retry()
        #expect(viewModel.state == .loaded(fresh))
        #expect(transport.createCalls.count == 1)
        #expect(await store.load(forEnclosureURL: url, language: "zh")?.tldr == "Fresh")
    }

    // MARK: - Network flow

    @Test("POST 200 saves the summary and reports loaded")
    func fastPath() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = FakeSummaryTransport()
        let summary = payload()
        transport.createResults = [.success(succeeded(summary))]
        let viewModel = makeViewModel(transport: transport, store: store)

        await viewModel.load()

        #expect(viewModel.state == .loaded(summary))
        #expect(transport.createCalls.count == 1)
        #expect(transport.createCalls.first?.language == "zh")
        #expect(await store.load(forEnclosureURL: url, language: "zh") == summary)
    }

    @Test("POST 202 polls GET at the server cadence and saves the finished summary")
    func pollingPath() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = FakeSummaryTransport()
        let summary = payload()
        transport.createResults = [.success(processing(pollAfter: 3_000))]
        transport.getResults = [
            .success(processing(pollAfter: 2_000)),
            .success(succeeded(summary)),
        ]
        let waits = WaitRecorder()
        let viewModel = makeViewModel(
            transport: transport, store: store, sleeper: { waits.record($0) }
        )

        await viewModel.load()

        #expect(viewModel.state == .loaded(summary))
        #expect(transport.createCalls.count == 1)
        #expect(transport.getCalls.count == 2)
        #expect(waits.all == [3_000, 2_000], "clamped server poll_after_ms values")
        #expect(await store.load(forEnclosureURL: url, language: "zh") == summary)
    }

    @Test("Polling stops after the bounded attempt limit")
    func pollingAttemptCap() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = FakeSummaryTransport()
        transport.createResults = [.success(processing(pollAfter: 2_000))]
        transport.getResults = Array(
            repeating: .success(processing(pollAfter: 2_000)), count: 10
        )
        let viewModel = makeViewModel(
            transport: transport, store: store, sleeper: { _ in }, maxPollAttempts: 3
        )

        await viewModel.load()

        let failure = try #require(failure(viewModel.state))
        #expect(failure.retryable)
        #expect(failure.message == EpisodeSummaryViewModel.Copy.timeout)
        #expect(transport.getCalls.count == 3, "the poll loop is bounded")
    }

    // MARK: - Failures

    @Test("Failed, missing, auth, rate-limit and transport errors map to clean states")
    func failureMapping() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        func loadedState(_ response: V2SummaryResponse) async -> EpisodeSummaryViewModel.State {
            let transport = FakeSummaryTransport()
            transport.createResults = [.success(response)]
            let viewModel = makeViewModel(transport: transport, store: store)
            await viewModel.load()
            return viewModel.state
        }

        // In-body non-retryable job failure.
        let jobFailed = V2SummaryResponse(
            status: "failed",
            jobError: V2TranscriptJobError(
                code: "UPSTREAM_ERROR", message: "Bad upstream", retryable: false
            )
        )
        var result = try #require(failure(await loadedState(jobFailed)))
        #expect(result.retryable == false)
        #expect(result.requiresLogin == false)

        // A missing job offers a retry (POST can recreate it).
        result = try #require(failure(await loadedState(
            V2SummaryResponse(status: "missing")
        )))
        #expect(result.retryable)
        #expect(result.message == EpisodeSummaryViewModel.Copy.missing)

        // 401 asks the sheet to offer Sign in.
        result = try #require(failure(await loadedState(failed(status: 401, code: "UNAUTHORIZED"))))
        #expect(result.requiresLogin)
        #expect(result.retryable == false)
        #expect(result.message == EpisodeSummaryViewModel.Copy.signIn)

        // Rate limit is retryable copy, not a raw server message.
        result = try #require(failure(await loadedState(failed())))
        #expect(result.retryable)
        #expect(result.message == EpisodeSummaryViewModel.Copy.tooMany)

        // Daily budget exhaustion is terminal.
        result = try #require(failure(await loadedState(
            failed(code: "DAILY_BUDGET_EXHAUSTED", retryable: false)
        )))
        #expect(result.retryable == false)
        #expect(result.message == EpisodeSummaryViewModel.Copy.capacity)

        // Transport failure is retryable network copy.
        let transport = FakeSummaryTransport()
        transport.createResults = [.failure(URLError(.notConnectedToInternet))]
        let viewModel = makeViewModel(transport: transport, store: store)
        await viewModel.load()
        result = try #require(failure(viewModel.state))
        #expect(result.retryable)
        #expect(result.message == EpisodeSummaryViewModel.Copy.network)
    }

    @Test("A GET failure after a queued POST surfaces the same clean states")
    func pollingFailureMapping() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }

        // In-body job failure on the poll.
        let failedTransport = FakeSummaryTransport()
        failedTransport.createResults = [.success(processing(pollAfter: 2_000))]
        failedTransport.getResults = [.success(V2SummaryResponse(
            status: "failed",
            jobError: V2TranscriptJobError(
                code: "UPSTREAM_TIMEOUT", message: "Timed out", retryable: true
            )
        ))]
        var viewModel = makeViewModel(transport: failedTransport, store: store, sleeper: { _ in })
        await viewModel.load()
        var result = try #require(failure(viewModel.state))
        #expect(result.retryable)
        #expect(result.message == EpisodeSummaryViewModel.Copy.timeout)

        // A 401 on the poll offers Sign in.
        let authTransport = FakeSummaryTransport()
        authTransport.createResults = [.success(processing(pollAfter: 2_000))]
        authTransport.getResults = [.success(failed(status: 401, code: "UNAUTHORIZED"))]
        viewModel = makeViewModel(transport: authTransport, store: store, sleeper: { _ in })
        await viewModel.load()
        result = try #require(failure(viewModel.state))
        #expect(result.requiresLogin)
        #expect(result.message == EpisodeSummaryViewModel.Copy.signIn)
    }

    @Test("Retry after a failure loads the summary")
    func retryAfterFailure() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = FakeSummaryTransport()
        let summary = payload()
        transport.createResults = [
            .success(V2SummaryResponse(status: "missing")),
            .success(succeeded(summary)),
        ]
        let viewModel = makeViewModel(transport: transport, store: store)

        await viewModel.load()
        #expect(failure(viewModel.state) != nil)

        await viewModel.retry()
        #expect(viewModel.state == .loaded(summary))
    }

    // MARK: - Cancellation

    @Test("Cancelling mid-poll stops cleanly without publishing a late result")
    func cancellationStopsCleanly() async throws {
        let (store, directory) = try makeStore()
        defer { try? FileManager.default.removeItem(at: directory) }
        let transport = FakeSummaryTransport()
        transport.createResults = [.success(processing(pollAfter: 2_000))]
        transport.getResults = [.success(succeeded(payload()))]
        let waits = WaitRecorder()
        let viewModel = makeViewModel(
            transport: transport,
            store: store,
            sleeper: { milliseconds in
                waits.record(milliseconds)
                try await Task.sleep(for: .seconds(30))
            }
        )

        let loading = Task { await viewModel.load() }
        for _ in 0..<200 where !waits.hasStartedSleeping {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(waits.hasStartedSleeping)

        viewModel.cancel()
        await loading.value

        #expect(viewModel.state == .idle)
        #expect(transport.getCalls.isEmpty, "the cancelled sleep never issued the GET")
        #expect(await store.load(forEnclosureURL: url, language: "zh") == nil)
    }

    // MARK: - Moments

    @Test("Keeping a quote persists a moment with the episode's metadata")
    func keepMomentFromQuote() async throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("summary-moments-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try await AppDatabase.openAt(
            directory.appendingPathComponent("moments.sqlite"), localeIdentifier: "en_US"
        )
        defer {
            try? database.queue.close()
            try? FileManager.default.removeItem(at: directory)
        }
        let repository = database.momentRepository()

        let episode = EpisodeSummaryEpisode(
            enclosureURL: url,
            rssFeedURL: "https://example.test/feed.xml",
            title: "Episode title",
            showTitle: "Show title",
            artworkURL: "https://example.test/art.jpg",
            detectedLanguage: "en"
        )
        let quote = V2SummaryQuote(
            text: "The translated quote.",
            originalText: "Original quote.",
            timestampSeconds: 61
        )
        let moment = try #require(EpisodeSummaryMomentFactory.moment(for: quote, episode: episode))
        #expect(moment.enclosureURL == url)
        #expect(moment.rssFeedURL == "https://example.test/feed.xml")
        #expect(moment.episodeTitle == "Episode title")
        #expect(moment.showTitle == "Show title")
        #expect(moment.artworkURL == "https://example.test/art.jpg")
        #expect(moment.startMilliseconds == 61_000)
        #expect(moment.endMilliseconds == 61_000)
        #expect(moment.text == "Original quote.", "the source-language line is the moment text")
        #expect(moment.translation == "The translated quote.")
        #expect(moment.source == .summaryQuote)

        #expect(try await repository.add(moment, ownerScope: "") == .added)
        #expect(try await repository.contains(ownerScope: "", enclosureURL: url, startMilliseconds: 61_000))
        let saved = try #require(try await repository.fetch(ownerScope: "", id: moment.canonicalID))
        #expect(saved.source == "summary_quote")
        #expect(saved.quoteText == "Original quote.")

        // Quotes without a timestamp cannot be replayed, so they offer none.
        #expect(EpisodeSummaryMomentFactory.moment(
            for: V2SummaryQuote(text: "No time", timestampSeconds: nil), episode: episode
        ) == nil)
    }
}
