import Foundation
import AnycastKit

/// Immutable identity captured when an import, paste lookup or channel load
/// starts. Revalidated before every public request and again inside local
/// database write transactions.
nonisolated struct FeedPoolSessionPin: Equatable, Sendable {
    let uid: String?
    let generation: UInt64
    let contextID: ObjectIdentifier?

    init(
        uid: String?,
        generation: UInt64,
        contextID: ObjectIdentifier? = nil
    ) {
        self.uid = uid
        self.generation = generation
        self.contextID = contextID
    }
}

/// Thread-safe cancellation marker shared with a DB write guard. Once an
/// owning view model invalidates its session, a transaction that was about to
/// commit sees this flag and rolls back even if the auth snapshot alone still
/// matches.
nonisolated final class FeedPoolSessionInvalidation: @unchecked Sendable {
    private let lock = NSLock()
    private var invalid = false

    var isInvalid: Bool {
        lock.lock()
        defer { lock.unlock() }
        return invalid
    }

    func invalidate() {
        lock.lock()
        invalid = true
        lock.unlock()
    }

    func reset() {
        lock.lock()
        invalid = false
        lock.unlock()
    }
}

@MainActor
func makeFeedPoolSessionPin(
    auth: AuthController?,
    contextID: ObjectIdentifier? = nil
) -> FeedPoolSessionPin {
    let uid = auth?.currentUID.flatMap { $0.isEmpty ? nil : $0 }
    return FeedPoolSessionPin(
        uid: uid,
        generation: auth?.authGeneration ?? 0,
        contextID: contextID
    )
}

/// Thread-safe identity guard suitable for GRDB write transactions and
/// background callbacks. It reads the live auth snapshot rather than any
/// MainActor-isolated property.
func makeFeedPoolSessionGuard(
    auth: AuthController?,
    pin: FeedPoolSessionPin
) -> @Sendable () -> Bool {
    let snapshot = auth?.requestSnapshot
    let expectedUID = pin.uid
    let expectedGeneration = pin.generation
    return {
        let currentUID: String?
        let currentGeneration: UInt64
        if let snapshot {
            let current = snapshot.current()
            currentUID = current.uid.flatMap { $0.isEmpty ? nil : $0 }
            currentGeneration = current.generation
        } else {
            currentUID = nil
            currentGeneration = 0
        }
        return currentUID == expectedUID && currentGeneration == expectedGeneration
    }
}

@MainActor
func feedPoolSessionMatches(
    auth: AuthController?,
    pin: FeedPoolSessionPin
) -> Bool {
    makeFeedPoolSessionGuard(auth: auth, pin: pin)()
}

/// Batch feed reader for pasted addresses and OPML imports. Public addresses
/// are sent sequentially in batches of at most four to the public preview
/// endpoint, anonymously (no Authorization) when signed out and with pinned
/// credentials when available. Public RSS is never fetched directly; only
/// explicit local/private boundary addresses use the local reader.
@MainActor
final class FeedPoolFetcher: PodcastFetchProviding {

    /// Backend preview allows at most four inline first fetches and anonymous
    /// admissions per request. Larger batches would return `limited` or
    /// `pending` for the overflow, so public imports are chunked to this size.
    static let maxURLsPerPreviewBatch = 4
    /// Kept for callers that read the old constant; batches are sequential.
    static let maxConcurrentPreviewBatches = 1

    private struct Batch: Sendable {
        let start: Int
        let urls: [String]
    }

    nonisolated private final class FallbackCollector: @unchecked Sendable {
        private let lock = NSLock()
        private var byIndex: [Int: PodcastImportData?] = [:]
        private var recorded = false

        func record(start: Int, rows: [PodcastImportData?]) {
            lock.lock()
            recorded = true
            for (offset, row) in rows.enumerated() {
                byIndex[start + offset] = row
            }
            lock.unlock()
        }

        func snapshot() -> (recorded: Bool, rows: [Int: PodcastImportData?]) {
            lock.lock()
            defer { lock.unlock() }
            return (recorded, byIndex)
        }
    }

    let api: APIClient?
    let auth: AuthController?
    let fallbackFetcher: any PodcastFetchProviding
    let nowEpochMilliseconds: @MainActor () -> Int64
    /// Local Retry-After gate so repeated imports/retries do not hammer the
    /// public preview endpoint while a rate-limit window is active.
    private var publicRateLimitedUntilMs: Int64 = 0

    init(
        api: APIClient?,
        auth: AuthController?,
        fallbackFetcher: (any PodcastFetchProviding)? = nil,
        nowEpochMilliseconds: @escaping @MainActor () -> Int64 = {
            Int64((Date().timeIntervalSince1970 * 1_000).rounded())
        }
    ) {
        self.api = api
        self.auth = auth
        self.fallbackFetcher = fallbackFetcher ?? RSSFetcher(
            client: api?.client ?? HTTPClient(),
            userAgent: AppConfiguration.rssUserAgent
        )
        self.nowEpochMilliseconds = nowEpochMilliseconds
    }

    convenience init(context: UIContext) {
        self.init(
            api: context.api,
            auth: context.auth,
            fallbackFetcher: RSSFetcher(
                client: context.api.client,
                userAgent: AppConfiguration.rssUserAgent
            )
        )
    }

    convenience init(
        context: UIContext,
        fallbackFetcher: any PodcastFetchProviding
    ) {
        self.init(
            api: context.api,
            auth: context.auth,
            fallbackFetcher: fallbackFetcher
        )
    }

    convenience init(
        context: UIContext,
        fetcher: any PodcastFetchProviding
    ) {
        self.init(context: context, fallbackFetcher: fetcher)
    }

    convenience init(
        api: APIClient?,
        auth: AuthController?,
        fallback: any PodcastFetchProviding,
        nowEpochMilliseconds: @escaping @MainActor () -> Int64 = {
            Int64((Date().timeIntervalSince1970 * 1_000).rounded())
        }
    ) {
        self.init(
            api: api,
            auth: auth,
            fallbackFetcher: fallback,
            nowEpochMilliseconds: nowEpochMilliseconds
        )
    }

    convenience init(
        api: APIClient?,
        auth: AuthController?,
        fetcher: any PodcastFetchProviding,
        nowEpochMilliseconds: @escaping @MainActor () -> Int64 = {
            Int64((Date().timeIntervalSince1970 * 1_000).rounded())
        }
    ) {
        self.init(
            api: api, auth: auth,
            fallbackFetcher: fetcher, nowEpochMilliseconds: nowEpochMilliseconds
        )
    }

    convenience init(
        api: APIClient?,
        auth: AuthController?,
        rssFetcher: any PodcastFetchProviding,
        nowEpochMilliseconds: @escaping @MainActor () -> Int64 = {
            Int64((Date().timeIntervalSince1970 * 1_000).rounded())
        }
    ) {
        self.init(
            api: api, auth: auth,
            fallbackFetcher: rssFetcher, nowEpochMilliseconds: nowEpochMilliseconds
        )
    }

    convenience init(
        api: APIClient?,
        auth: AuthController?,
        fallbackFetcher: any PodcastFetchProviding,
        now: @escaping @MainActor () -> Date
    ) {
        self.init(
            api: api,
            auth: auth,
            fallbackFetcher: fallbackFetcher,
            nowEpochMilliseconds: {
                Int64((now().timeIntervalSince1970 * 1_000).rounded())
            }
        )
    }

    nonisolated func fetchPodcastOutcome(
        url: String,
        onlyFirstEpisode: Bool = true
    ) async -> RSSFetchOutcome {
        await fetchPodcastOutcomeOnMain(url: url, onlyFirstEpisode: onlyFirstEpisode)
    }

    private func fetchPodcastOutcomeOnMain(
        url: String,
        onlyFirstEpisode: Bool
    ) async -> RSSFetchOutcome {
        let pin = makeFeedPoolSessionPin(auth: auth)
        let matchesSession = makeFeedPoolSessionGuard(auth: auth, pin: pin)
        if FeedSyncURLBoundary.requiresDirectFetch(url) {
            let outcome = await fallbackFetcher.fetchPodcastOutcome(
                url: url, onlyFirstEpisode: onlyFirstEpisode
            )
            guard !Task.isCancelled, matchesSession() else { return .failed }
            if case .success(let data) = outcome {
                return .success(sanitizeDirect(data))
            }
            return outcome
        }
        guard let api, !Task.isCancelled, matchesSession() else { return .failed }
        if remainingRateLimitSeconds() != nil { return .failed }
        do {
            let response = try await api.previewFeedsOptionalAuthV2(
                expectedUID: pin.uid,
                expectedGeneration: pin.generation,
                urls: [url]
            )
            guard !Task.isCancelled else { return .failed }
            guard matchesSession() else { return .failed }
            guard let answer = response.feeds?.first, answer.url == url else {
                return .failed
            }
            switch answer.status {
            case .ok:
                guard let feedId = answer.feedId,
                      let channel = answer.channel,
                      let syncCursor = answer.syncCursor
                else { return .failed }
                let data = FeedEpisodeMapping.poolImportData(
                    rssFeedUrl: url,
                    feedId: feedId,
                    syncCursor: syncCursor,
                    channel: channel,
                    newestEpisode: answer.newestEpisode,
                    nowEpochMilliseconds: nowEpochMilliseconds()
                )
                return .success(data)
            case .blocked:
                return .accessRestricted
            case .pending, .unreachable, .notAFeed, .limited:
                return .failed
            }
        } catch let error as APIClient.APIError where error == .uidMismatch {
            return .failed
        } catch let error as V2Error where isRateLimit(error) {
            recordRateLimit(error.retryAfterSeconds ?? 60)
            return .failed
        } catch {
            guard !Task.isCancelled, matchesSession() else { return .failed }
            return .failed
        }
    }

    nonisolated func fetchPodcasts(
        urls: [String],
        onlyFirstEpisode: Bool = true,
        onBatch: (@Sendable (Int, Int, [PodcastImportData?]) -> Void)? = nil
    ) async -> [PodcastImportData] {
        await fetchPodcastsOnMain(
            urls: urls,
            onlyFirstEpisode: onlyFirstEpisode,
            onBatch: onBatch
        )
    }

    private func fetchPodcastsOnMain(
        urls: [String],
        onlyFirstEpisode: Bool,
        onBatch: (@Sendable (Int, Int, [PodcastImportData?]) -> Void)?
    ) async -> [PodcastImportData] {
        let states = await fetchPodcastStatesOnMain(
            urls: urls,
            onlyFirstEpisode: onlyFirstEpisode
        ) { start, total, batchStates in
            onBatch?(start, total, batchStates.map(\.data))
        }
        return states.compactMap(\.data)
    }

    /// Ordered per-address import outcomes. Public URLs are sent sequentially
    /// in batches of at most four; duplicate addresses are fetched once and
    /// retain their original input positions. A 429 stops further public
    /// requests for its Retry-After window instead of hammering, and never
    /// falls back to public RSS. Local/private boundary addresses still use
    /// the local reader.
    nonisolated func fetchPodcastStates(
        urls: [String],
        onlyFirstEpisode: Bool = true,
        onBatch: (@Sendable (Int, Int, [PodcastFetchState]) -> Void)? = nil
    ) async -> [PodcastFetchState] {
        return await fetchPodcastStatesOnMain(
            urls: urls,
            onlyFirstEpisode: onlyFirstEpisode,
            onBatch: onBatch
        )
    }

    private func fetchPodcastStatesOnMain(
        urls: [String],
        onlyFirstEpisode: Bool,
        onBatch: (@Sendable (Int, Int, [PodcastFetchState]) -> Void)?
    ) async -> [PodcastFetchState] {
        guard !urls.isEmpty else { return [] }
        let pin = makeFeedPoolSessionPin(auth: auth)
        let matchesSession = makeFeedPoolSessionGuard(auth: auth, pin: pin)

        var ordered = Array<PodcastFetchState?>(repeating: nil, count: urls.count)
        var cache: [String: PodcastFetchState] = [:]
        var publicPaused = false
        var pauseState: PodcastFetchState = .waiting

        var start = 0
        while start < urls.count {
            guard !Task.isCancelled, matchesSession() else { return [] }
            let end = min(start + Self.maxURLsPerPreviewBatch, urls.count)
            let chunk = Array(urls[start..<end])

            // Deduplicate within this input-order chunk while recording every
            // original offset so duplicates receive the same result.
            var order: [String] = []
            var offsetsByURL: [String: [Int]] = [:]
            for (offset, url) in chunk.enumerated() {
                if offsetsByURL[url] == nil {
                    order.append(url)
                    offsetsByURL[url] = [offset]
                } else {
                    offsetsByURL[url]?.append(offset)
                }
            }

            var chunkStates = Array<PodcastFetchState?>(repeating: nil, count: chunk.count)
            var pendingPublic: [(url: String, offsets: [Int])] = []
            var pendingBoundary: [(url: String, offsets: [Int])] = []

            for url in order {
                let offsets = offsetsByURL[url] ?? []
                if let cached = cache[url] {
                    for offset in offsets { chunkStates[offset] = cached }
                    continue
                }
                if FeedSyncURLBoundary.requiresDirectFetch(url) {
                    pendingBoundary.append((url, offsets))
                } else if publicPaused {
                    let state: PodcastFetchState
                    if case .rateLimited = pauseState,
                       let remaining = remainingRateLimitSeconds() {
                        state = .rateLimited(retryAfterSeconds: remaining)
                    } else {
                        state = pauseState
                    }
                    for offset in offsets { chunkStates[offset] = state }
                    cache[url] = state
                } else {
                    pendingPublic.append((url, offsets))
                }
            }

            if !pendingPublic.isEmpty {
                if let remaining = remainingRateLimitSeconds() {
                    let state = PodcastFetchState.rateLimited(
                        retryAfterSeconds: remaining
                    )
                    for item in pendingPublic {
                        for offset in item.offsets { chunkStates[offset] = state }
                        cache[item.url] = state
                    }
                    publicPaused = true
                    pauseState = state
                } else if let api {
                    guard matchesSession(), !Task.isCancelled else { return [] }
                    let previewURLs = pendingPublic.map(\.url)
                    do {
                        let response = try await api.previewFeedsOptionalAuthV2(
                            expectedUID: pin.uid,
                            expectedGeneration: pin.generation,
                            urls: previewURLs
                        )
                        guard !Task.isCancelled else { return [] }
                        guard matchesSession() else { return [] }
                        if let answers = response.feeds,
                           answers.count == previewURLs.count,
                           zip(answers, previewURLs).allSatisfy({ $0.url == $1 }) {
                            var sawTransient = false
                            for (position, item) in pendingPublic.enumerated() {
                                let answer = answers[position]
                                let state: PodcastFetchState
                                switch answer.status {
                                case .ok:
                                    if let feedId = answer.feedId,
                                       let channel = answer.channel,
                                       let syncCursor = answer.syncCursor {
                                        state = .success(FeedEpisodeMapping.poolImportData(
                                            rssFeedUrl: item.url,
                                            feedId: feedId,
                                            syncCursor: syncCursor,
                                            channel: channel,
                                            newestEpisode: answer.newestEpisode,
                                            nowEpochMilliseconds: nowEpochMilliseconds()
                                        ))
                                    } else {
                                        state = .failed
                                    }
                                case .blocked, .unreachable, .notAFeed:
                                    state = .failed
                                case .pending, .limited:
                                    state = .waiting
                                    sawTransient = true
                                }
                                for offset in item.offsets { chunkStates[offset] = state }
                                cache[item.url] = state
                            }
                            if sawTransient {
                                publicPaused = true
                                pauseState = .waiting
                            }
                        } else {
                            for item in pendingPublic {
                                for offset in item.offsets { chunkStates[offset] = .failed }
                                cache[item.url] = .failed
                            }
                        }
                    } catch let error as V2Error where isRateLimit(error) {
                        let seconds = max(1, error.retryAfterSeconds ?? 60)
                        recordRateLimit(seconds)
                        let state = PodcastFetchState.rateLimited(
                            retryAfterSeconds: seconds
                        )
                        for item in pendingPublic {
                            for offset in item.offsets { chunkStates[offset] = state }
                            cache[item.url] = state
                        }
                        publicPaused = true
                        pauseState = state
                    } catch let error as APIClient.APIError where error == .uidMismatch {
                        return []
                    } catch let error as V2Error {
                        let state: PodcastFetchState
                        if error.status >= 500 || error.status == 408 {
                            state = .waiting
                            publicPaused = true
                            pauseState = .waiting
                        } else {
                            state = .failed
                        }
                        for item in pendingPublic {
                            for offset in item.offsets { chunkStates[offset] = state }
                            cache[item.url] = state
                        }
                    } catch {
                        guard !Task.isCancelled else { return [] }
                        guard matchesSession() else { return [] }
                        // Transport/malformed failure: report a retryable wait
                        // and stop further public preview requests this run.
                        let state = PodcastFetchState.waiting
                        for item in pendingPublic {
                            for offset in item.offsets { chunkStates[offset] = state }
                            cache[item.url] = state
                        }
                        publicPaused = true
                        pauseState = .waiting
                    }
                } else {
                    for item in pendingPublic {
                        for offset in item.offsets { chunkStates[offset] = .failed }
                        cache[item.url] = .failed
                    }
                }
            }

            guard !Task.isCancelled, matchesSession() else { return [] }
            if !pendingBoundary.isEmpty {
                let boundaryURLs = pendingBoundary.map(\.url)
                let returned = await fallbackFetcher.fetchPodcasts(
                    urls: boundaryURLs,
                    onlyFirstEpisode: onlyFirstEpisode,
                    onBatch: nil
                )
                guard !Task.isCancelled else { return [] }
                guard matchesSession() else { return [] }
                var directByURL: [String: PodcastImportData] = [:]
                for data in returned {
                    guard let url = data.subscription.rssFeedUrl,
                          directByURL[url] == nil
                    else { continue }
                    directByURL[url] = sanitizeDirect(data)
                }
                for item in pendingBoundary {
                    let state: PodcastFetchState
                    if let data = directByURL[item.url] {
                        state = .success(data)
                    } else {
                        state = .failed
                    }
                    for offset in item.offsets { chunkStates[offset] = state }
                    cache[item.url] = state
                }
            }

            guard !Task.isCancelled, matchesSession() else { return [] }
            let completed = chunkStates.map { $0 ?? .failed }
            for (offset, state) in completed.enumerated() {
                ordered[start + offset] = state
            }
            onBatch?(start, urls.count, completed)
            start = end
        }
        guard !Task.isCancelled, matchesSession() else { return [] }
        return ordered.map { $0 ?? .failed }
    }

    private func sanitizeDirect(_ data: PodcastImportData) -> PodcastImportData {
        var copy = data
        copy.feedId = nil
        copy.syncCursor = nil
        return copy
    }

    private func isRateLimit(_ error: V2Error) -> Bool {
        error.status == 429 || error.code == "RATE_LIMITED"
            || error.code.hasPrefix("RATE_LIMIT")
    }

    private func recordRateLimit(_ seconds: Int) {
        let clamped = min(max(seconds, 1), 86_400)
        let until = nowEpochMilliseconds() + Int64(clamped) * 1_000
        publicRateLimitedUntilMs = max(publicRateLimitedUntilMs, until)
    }

    private func remainingRateLimitSeconds() -> Int? {
        let remainingMs = publicRateLimitedUntilMs - nowEpochMilliseconds()
        guard remainingMs > 0 else { return nil }
        return max(1, Int((remainingMs + 999) / 1_000))
    }
}
