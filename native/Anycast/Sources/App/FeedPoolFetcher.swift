import Foundation
import AnycastKit

/// Immutable identity captured when an import, paste lookup or channel load
/// starts. Revalidated before every authenticated request and again inside
/// local database write transactions.
nonisolated struct FeedPoolSessionPin: Equatable, Sendable {
    let uid: String?
    let generation: UInt64
    /// Non-nil only for cached channel page loads that also pin the feature
    /// flag alongside the account identity.
    let previewEnabled: Bool?
    let contextID: ObjectIdentifier?

    init(
        uid: String?,
        generation: UInt64,
        previewEnabled: Bool? = nil,
        contextID: ObjectIdentifier? = nil
    ) {
        self.uid = uid
        self.generation = generation
        self.previewEnabled = previewEnabled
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
    featureFlags: FeatureFlags? = nil,
    contextID: ObjectIdentifier? = nil
) -> FeedPoolSessionPin {
    let uid = auth?.currentUID.flatMap { $0.isEmpty ? nil : $0 }
    return FeedPoolSessionPin(
        uid: uid,
        generation: auth?.authGeneration ?? 0,
        previewEnabled: featureFlags.map { $0.isEnabled(FeedPoolFetcher.featureFlag) },
        contextID: contextID
    )
}

/// Thread-safe identity guard suitable for GRDB write transactions and
/// background callbacks. It reads the live auth snapshot rather than any
/// MainActor-isolated property.
func makeFeedPoolSessionGuard(
    auth: AuthController?,
    pin: FeedPoolSessionPin,
    featureFlags: FeatureFlags? = nil
) -> @Sendable () -> Bool {
    let snapshot = auth?.requestSnapshot
    let flags = featureFlags
    let expectedUID = pin.uid
    let expectedGeneration = pin.generation
    let expectedPreview = pin.previewEnabled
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
        guard currentUID == expectedUID, currentGeneration == expectedGeneration else {
            return false
        }
        if let expectedPreview {
            let currentPreview = flags?.isEnabled(FeedPoolFetcher.featureFlag) ?? false
            guard currentPreview == expectedPreview else { return false }
        }
        return true
    }
}

@MainActor
func feedPoolSessionMatches(
    auth: AuthController?,
    pin: FeedPoolSessionPin,
    featureFlags: FeatureFlags? = nil
) -> Bool {
    makeFeedPoolSessionGuard(auth: auth, pin: pin, featureFlags: featureFlags)()
}

/// Batch feed reader for pasted addresses and OPML imports. While the
/// shared feed pool preview flag is enabled and a user is signed in, public
/// addresses are batched (at most 20 per request, 2 batches in flight) to the
/// preview endpoint; every non-ok answer, disabled/error response, local or
/// credentialed address falls back to the direct RSS reader.
@MainActor
final class FeedPoolFetcher: PodcastFetchProviding {

    nonisolated static let featureFlag = "feed_pool_preview"
    static let maxURLsPerPreviewBatch = 20
    static let maxConcurrentPreviewBatches = 2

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
    let featureFlags: FeatureFlags
    let fallbackFetcher: any PodcastFetchProviding
    let nowEpochMilliseconds: @MainActor () -> Int64

    init(
        api: APIClient?,
        auth: AuthController?,
        featureFlags: FeatureFlags = FeatureFlags(),
        fallbackFetcher: (any PodcastFetchProviding)? = nil,
        nowEpochMilliseconds: @escaping @MainActor () -> Int64 = {
            Int64((Date().timeIntervalSince1970 * 1_000).rounded())
        }
    ) {
        self.api = api
        self.auth = auth
        self.featureFlags = featureFlags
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
            featureFlags: context.feedSync.featureFlags,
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
            featureFlags: context.feedSync.featureFlags,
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
        context: UIContext,
        featureFlags: FeatureFlags,
        fallbackFetcher: (any PodcastFetchProviding)? = nil
    ) {
        self.init(
            api: context.api,
            auth: context.auth,
            featureFlags: featureFlags,
            fallbackFetcher: fallbackFetcher ?? RSSFetcher(
                client: context.api.client,
                userAgent: AppConfiguration.rssUserAgent
            )
        )
    }

    convenience init(
        api: APIClient?,
        auth: AuthController?,
        featureFlags: FeatureFlags = FeatureFlags(),
        fallback: any PodcastFetchProviding,
        nowEpochMilliseconds: @escaping @MainActor () -> Int64 = {
            Int64((Date().timeIntervalSince1970 * 1_000).rounded())
        }
    ) {
        self.init(
            api: api,
            auth: auth,
            featureFlags: featureFlags,
            fallbackFetcher: fallback,
            nowEpochMilliseconds: nowEpochMilliseconds
        )
    }

    convenience init(
        api: APIClient?,
        auth: AuthController?,
        featureFlags: FeatureFlags = FeatureFlags(),
        fetcher: any PodcastFetchProviding,
        nowEpochMilliseconds: @escaping @MainActor () -> Int64 = {
            Int64((Date().timeIntervalSince1970 * 1_000).rounded())
        }
    ) {
        self.init(
            api: api, auth: auth, featureFlags: featureFlags,
            fallbackFetcher: fetcher, nowEpochMilliseconds: nowEpochMilliseconds
        )
    }

    convenience init(
        api: APIClient?,
        auth: AuthController?,
        featureFlags: FeatureFlags = FeatureFlags(),
        rssFetcher: any PodcastFetchProviding,
        nowEpochMilliseconds: @escaping @MainActor () -> Int64 = {
            Int64((Date().timeIntervalSince1970 * 1_000).rounded())
        }
    ) {
        self.init(
            api: api, auth: auth, featureFlags: featureFlags,
            fallbackFetcher: rssFetcher, nowEpochMilliseconds: nowEpochMilliseconds
        )
    }

    convenience init(
        api: APIClient?,
        auth: AuthController?,
        featureFlags: FeatureFlags = FeatureFlags(),
        fallbackFetcher: any PodcastFetchProviding,
        now: @escaping @MainActor () -> Date
    ) {
        self.init(
            api: api,
            auth: auth,
            featureFlags: featureFlags,
            fallbackFetcher: fallbackFetcher,
            nowEpochMilliseconds: {
                Int64((now().timeIntervalSince1970 * 1_000).rounded())
            }
        )
    }

    private var poolGateOpen: Bool {
        guard let api, let auth, let uid = auth.currentUID, !uid.isEmpty else {
            return false
        }
        _ = api
        return featureFlags.isEnabled(Self.featureFlag)
    }

    private struct ChunkOutcome: Sendable {
        let results: [PodcastImportData?]
        let aborted: Bool
    }

    func fetchPodcasts(
        urls: [String],
        onlyFirstEpisode: Bool = true,
        onBatch: (@Sendable (Int, Int, [PodcastImportData?]) -> Void)? = nil
    ) async -> [PodcastImportData] {
        guard !urls.isEmpty else { return [] }
        let pin = makeFeedPoolSessionPin(auth: auth)
        let matchesSession = makeFeedPoolSessionGuard(auth: auth, pin: pin)

        guard poolGateOpen else {
            let results = await fallbackFetcher.fetchPodcasts(
                urls: urls,
                onlyFirstEpisode: onlyFirstEpisode,
                onBatch: onBatch
            )
            guard !Task.isCancelled, matchesSession() else { return [] }
            return results
        }

        let batches: [Batch] = stride(
            from: 0, to: urls.count, by: Self.maxURLsPerPreviewBatch
        ).map { start in
            Batch(
                start: start,
                urls: Array(urls[start..<min(start + Self.maxURLsPerPreviewBatch, urls.count)])
            )
        }
        var ordered = Array<PodcastImportData?>(repeating: nil, count: urls.count)
        var aborted = false
        await withTaskGroup(of: (Int, ChunkOutcome).self) { group in
            var next = 0
            var emitIndex = 0
            var completed: [Int: [PodcastImportData?]] = [:]
            func addBatch(_ index: Int) {
                let batch = batches[index]
                group.addTask { [self] in
                    let outcome = await fetchChunk(
                        batch.urls,
                        onlyFirstEpisode: onlyFirstEpisode,
                        pin: pin,
                        matchesSession: matchesSession
                    )
                    return (index, outcome)
                }
            }
            while next < min(Self.maxConcurrentPreviewBatches, batches.count) {
                addBatch(next)
                next += 1
            }
            while let (index, outcome) = await group.next() {
                if aborted { continue }
                if outcome.aborted || !matchesSession() {
                    aborted = true
                    group.cancelAll()
                    continue
                }
                completed[index] = outcome.results
                if next < batches.count {
                    if matchesSession() {
                        addBatch(next)
                        next += 1
                    } else {
                        aborted = true
                        group.cancelAll()
                    }
                }
                while !aborted, let ready = completed.removeValue(forKey: emitIndex) {
                    let batch = batches[emitIndex]
                    if batch.start < ordered.count {
                        for (offset, value) in ready.enumerated()
                        where batch.start + offset < ordered.count {
                            ordered[batch.start + offset] = value
                        }
                    }
                    onBatch?(batch.start, urls.count, ready)
                    emitIndex += 1
                }
            }
        }
        guard !aborted, !Task.isCancelled, matchesSession() else { return [] }
        return ordered.compactMap { $0 }
    }

    private func fetchChunk(
        _ urls: [String],
        onlyFirstEpisode: Bool,
        pin: FeedPoolSessionPin,
        matchesSession: @escaping @Sendable () -> Bool
    ) async -> ChunkOutcome {
        let empty = Array<PodcastImportData?>(repeating: nil, count: urls.count)
        guard !Task.isCancelled, matchesSession() else {
            return ChunkOutcome(results: empty, aborted: true)
        }
        var results = Array<PodcastImportData?>(repeating: nil, count: urls.count)

        if featureFlags.isEnabled(Self.featureFlag),
           let api,
           let uid = pin.uid,
           !uid.isEmpty {
            let eligible = urls.enumerated().filter {
                !FeedSyncURLBoundary.requiresDirectFetch($0.element)
            }
            if !eligible.isEmpty {
                guard matchesSession() else {
                    return ChunkOutcome(results: empty, aborted: true)
                }
                let previewURLs = eligible.map(\.element)
                do {
                    let response = try await api.previewFeedsV2(
                        expectedUID: uid,
                        expectedGeneration: pin.generation,
                        urls: previewURLs
                    )
                    guard !Task.isCancelled else {
                        return ChunkOutcome(results: empty, aborted: false)
                    }
                    guard matchesSession() else {
                        return ChunkOutcome(results: empty, aborted: true)
                    }
                    // Every answer must line up positionally with the
                    // requested URL. A reordered, duplicated or mismatched
                    // URL list is unsafe: discard the whole preview batch
                    // and use the direct reader below.
                    if response.status == .ok,
                       let answers = response.feeds,
                       answers.count == previewURLs.count,
                       zip(answers, previewURLs).allSatisfy({ $0.url == $1 }) {
                        for (position, entry) in eligible.enumerated() {
                            let answer = answers[position]
                            guard answer.status == .ok,
                                  let feedId = answer.feedId,
                                  let channel = answer.channel,
                                  let syncCursor = answer.syncCursor
                            else { continue }
                            results[entry.offset] = FeedEpisodeMapping.poolImportData(
                                rssFeedUrl: entry.element,
                                feedId: feedId,
                                syncCursor: syncCursor,
                                channel: channel,
                                newestEpisode: answer.newestEpisode,
                                nowEpochMilliseconds: nowEpochMilliseconds()
                            )
                        }
                    }
                } catch {
                    guard !Task.isCancelled else {
                        return ChunkOutcome(results: empty, aborted: false)
                    }
                    guard matchesSession() else {
                        return ChunkOutcome(results: empty, aborted: true)
                    }
                    // Any preview transport/decoding/status failure falls
                    // back to the direct RSS reader below.
                }
            }
        }

        guard !Task.isCancelled else {
            return ChunkOutcome(results: empty, aborted: false)
        }
        guard matchesSession() else {
            return ChunkOutcome(results: empty, aborted: true)
        }
        let fallbackOffsets = urls.indices.filter { results[$0] == nil }
        if !fallbackOffsets.isEmpty {
            let fallbackURLs = fallbackOffsets.map { urls[$0] }
            let collector = FallbackCollector()
            let returned = await fallbackFetcher.fetchPodcasts(
                urls: fallbackURLs,
                onlyFirstEpisode: onlyFirstEpisode
            ) { start, _, rows in
                collector.record(start: start, rows: rows)
            }
            guard !Task.isCancelled else {
                return ChunkOutcome(results: empty, aborted: false)
            }
            guard matchesSession() else {
                return ChunkOutcome(results: empty, aborted: true)
            }
            let collected = collector.snapshot()
            var directByOffset: [Int: PodcastImportData] = [:]
            if collected.recorded {
                for localIndex in fallbackURLs.indices {
                    if let data = collected.rows[localIndex] ?? nil {
                        directByOffset[fallbackOffsets[localIndex]] = sanitizeDirect(data)
                    }
                }
            }
            for data in returned {
                guard let url = data.subscription.rssFeedUrl,
                      let localIndex = fallbackURLs.firstIndex(of: url)
                else { continue }
                let originalOffset = fallbackOffsets[localIndex]
                if directByOffset[originalOffset] == nil {
                    directByOffset[originalOffset] = sanitizeDirect(data)
                }
            }
            if !collected.recorded, returned.count == fallbackURLs.count {
                for (localIndex, data) in returned.enumerated() {
                    directByOffset[fallbackOffsets[localIndex]] = sanitizeDirect(data)
                }
            }
            for (offset, data) in directByOffset {
                results[offset] = data
            }
        }
        guard matchesSession() else {
            return ChunkOutcome(results: empty, aborted: true)
        }
        return ChunkOutcome(results: results, aborted: false)
    }

    private func sanitizeDirect(_ data: PodcastImportData) -> PodcastImportData {
        var copy = data
        copy.feedId = nil
        copy.syncCursor = nil
        return copy
    }
}
