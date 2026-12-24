import Foundation
import AnycastKit

/// Per-address result from an import fetch. Distinct from a permanent
/// unreachable source so a rate limit or an in-progress backend answer can
/// stay retryable in the import result.
nonisolated enum PodcastFetchState: Equatable, Sendable {
    case success(PodcastImportData)
    case failed
    case waiting
    case rateLimited(retryAfterSeconds: Int?)

    var data: PodcastImportData? {
        if case .success(let data) = self { return data }
        return nil
    }
}

/// RSS batch fetch abstraction over `RSSFetcher` so the import is testable
/// against scripted results (the production default constructs the real
/// fetcher with the pinned K20 browser UA).
protocol PodcastFetchProviding: Sendable {
    func fetchPodcasts(
        urls: [String],
        onlyFirstEpisode: Bool,
        onBatch: (@Sendable (Int, Int, [PodcastImportData?]) -> Void)?
    ) async -> [PodcastImportData]
    func fetchPodcastStates(
        urls: [String],
        onlyFirstEpisode: Bool,
        onBatch: (@Sendable (Int, Int, [PodcastFetchState]) -> Void)?
    ) async -> [PodcastFetchState]
    func fetchPodcastOutcome(
        url: String,
        onlyFirstEpisode: Bool
    ) async -> RSSFetchOutcome
}

extension PodcastFetchProviding {
    func fetchPodcastStates(
        urls: [String],
        onlyFirstEpisode: Bool,
        onBatch: (@Sendable (Int, Int, [PodcastFetchState]) -> Void)? = nil
    ) async -> [PodcastFetchState] {
        var wrapped: (@Sendable (Int, Int, [PodcastImportData?]) -> Void)?
        if let onBatch {
            wrapped = { start, total, rows in
                let states: [PodcastFetchState] = rows.map { row in
                    if let row { return .success(row) }
                    return .failed
                }
                onBatch(start, total, states)
            }
        }
        let fetched = await fetchPodcasts(
            urls: urls,
            onlyFirstEpisode: onlyFirstEpisode,
            onBatch: wrapped
        )
        guard !Task.isCancelled else { return [] }
        var byURL: [String: PodcastImportData] = [:]
        for data in fetched {
            guard let url = data.subscription.rssFeedUrl, byURL[url] == nil else { continue }
            byURL[url] = data
        }
        return urls.map { url in
            byURL[url].map(PodcastFetchState.success) ?? .failed
        }
    }

    func fetchPodcastOutcome(
        url: String,
        onlyFirstEpisode: Bool = true
    ) async -> RSSFetchOutcome {
        let rows = await fetchPodcasts(
            urls: [url], onlyFirstEpisode: onlyFirstEpisode, onBatch: nil
        )
        if let first = rows.first { return .success(first) }
        return .failed
    }
}

extension RSSFetcher: PodcastFetchProviding {}

// MARK: - Plan (the confirm step)

/// What an import would do, before anything is fetched: the shows to bring
/// in, and how many in the file are already followed. Shows are matched by
/// feed address, so a followed show is skipped instead of re-fetched and
/// rewritten.
nonisolated struct ImportPlan: Equatable {
    var entries: [OPMLParser.Entry]
    var alreadyFollowed: Int

    /// Every show in the file is already followed (and the file had shows).
    var isAllFollowed: Bool { entries.isEmpty && alreadyFollowed > 0 }

    /// The file held no feed address at all.
    var isEmptyFile: Bool { entries.isEmpty && alreadyFollowed == 0 }

    static func make(entries: [OPMLParser.Entry], followedURLs: [String]) -> ImportPlan {
        let followed = Set(followedURLs.map(feedKey))
        var seen = Set<String>()
        var fresh: [OPMLParser.Entry] = []
        var skipped = 0
        for entry in entries {
            let key = feedKey(entry.xmlURL)
            // The same address twice in one file counts once.
            guard seen.insert(key).inserted else { continue }
            if followed.contains(key) {
                skipped += 1
            } else {
                fresh.append(entry)
            }
        }
        return ImportPlan(entries: fresh, alreadyFollowed: skipped)
    }

    /// Identity of a feed address: host and path without the scheme, the case
    /// of the host, a trailing slash or a fragment. Stored values are never
    /// rewritten with this; it only decides whether two addresses are the
    /// same feed.
    static func feedKey(_ url: String) -> String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed), let host = components.host else {
            return trimmed.lowercased()
        }
        var path = components.percentEncodedPath
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        if path == "/" { path = "" }
        let port = components.port.map { ":\($0)" } ?? ""
        let query = components.percentEncodedQuery.map { "?\($0)" } ?? ""
        return host.lowercased() + port + path + query
    }

    /// Whether the address can be fetched at all.
    static func isWebAddress(_ url: String) -> Bool {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = components.host, !host.isEmpty
        else { return false }
        return true
    }
}

// MARK: - Outcome

/// Why one show did not come in. The fetcher reports only "no feed came
/// back", so apart from an address that is not a web address, every failure
/// reads the same.
nonisolated enum ImportFailureReason: Equatable {
    case invalidAddress
    case unreachable
    case waiting
    case rateLimited

    var text: String {
        switch self {
        case .invalidAddress: return "Not a web address"
        case .unreachable: return "Couldn\u{2019}t be reached"
        case .waiting: return "Still preparing. Try again shortly."
        case .rateLimited: return "Too many requests. Try again shortly."
        }
    }
}

nonisolated struct ImportFailure: Equatable {
    var entry: OPMLParser.Entry
    var reason: ImportFailureReason
}

nonisolated struct ImportOutcome: Equatable {
    /// Shows now followed because of this run.
    var imported: [SubscriptionRow] = []
    var failures: [ImportFailure] = []
    /// A database write failed: nothing was persisted.
    var writeFailed = false
    /// The run was cancelled before the write: nothing was persisted.
    var cancelled = false
    /// Episodes this run added to the Inbox.
    var addedEpisodeCount = 0
    /// Shortest server-requested wait from a 429 answer, when one was given.
    var retryAfterSeconds: Int? = nil

    var failedEntries: [OPMLParser.Entry] { failures.map(\.entry) }
}

// MARK: - Importer

/// Fetch every address, then write once. Production passes a
/// `FeedPoolFetcher` bound to the active context; public answers come only
/// from the public preview endpoint in sequential batches of at most four,
/// and only local/private boundary addresses use the local reader. Nothing
/// touches the database until every fetch has finished, so cancelling before
/// that point imports nothing. All first episodes, subscriptions and
/// shared-pool sync states commit in one transaction; a failure means
/// nothing was persisted.
@MainActor
final class PodcastImporter {

    /// Public preview accepts at most four inline first fetches and anonymous
    /// admissions per request, so imports fetch sequentially in batches of at
    /// most four unique feed addresses.
    static let maxURLsPerFetchBatch = 4

    private let database: AppDatabase
    private let auth: AuthController?
    private let fetcher: any PodcastFetchProviding

    init(
        database: AppDatabase,
        auth: AuthController? = nil,
        fetcher: any PodcastFetchProviding = FeedPoolFetcher(api: nil, auth: nil)
    ) {
        self.database = database
        self.auth = auth ?? (fetcher as? FeedPoolFetcher)?.auth
        self.fetcher = fetcher
    }

    convenience init(
        database: AppDatabase,
        context: UIContext,
        fetcher: (any PodcastFetchProviding)? = nil
    ) {
        self.init(
            database: database,
            auth: context.auth,
            fetcher: fetcher ?? FeedPoolFetcher(context: context)
        )
    }

    /// Splits `entries` into shows to import and shows already followed.
    /// An unreadable subscription list counts as "none followed": nothing is
    /// skipped, nothing is lost.
    func plan(entries: [OPMLParser.Entry]) async -> ImportPlan {
        let existing = (try? await database.subscriptionRepository().listAll()) ?? []
        return ImportPlan.make(entries: entries, followedURLs: existing.compactMap(\.rssFeedUrl))
    }

    /// `onProgress(finished, answered)`: how many addresses have answered,
    /// and the indices into `entries` that just did, with whether a feed
    /// came back. Called on the main actor, batch by batch.
    func run(
        _ entries: [OPMLParser.Entry],
        onProgress: (@MainActor (_ finished: Int, _ answered: [(index: Int, ok: Bool)]) -> Void)? = nil
    ) async -> ImportOutcome {
        var outcome = ImportOutcome()
        let pin = makeFeedPoolSessionPin(auth: auth)
        let authGuard: (@Sendable () -> Bool)? = auth.map { auth in
            makeFeedPoolSessionGuard(auth: auth, pin: pin)
        }

        // Addresses that cannot be fetched fail without a request.
        var fetchable: [(index: Int, entry: OPMLParser.Entry)] = []
        var invalidIndices: [Int] = []
        for (index, entry) in entries.enumerated() {
            if ImportPlan.isWebAddress(entry.xmlURL) {
                fetchable.append((index, entry))
            } else {
                invalidIndices.append(index)
                outcome.failures.append(ImportFailure(entry: entry, reason: .invalidAddress))
            }
        }
        let invalid = invalidIndices.count
        if invalid > 0 {
            onProgress?(invalid, invalidIndices.map { ($0, false) })
        }

        // Deduplicate exact addresses across the whole import while keeping
        // first-seen request order. Sequential batches of at most four avoid
        // anonymous admission overflow and keep Retry-After stopping global.
        var uniqueURLs: [String] = []
        var offsetsByURL: [String: [Int]] = [:]
        for (offset, item) in fetchable.enumerated() {
            let url = item.entry.xmlURL
            if offsetsByURL[url] == nil {
                uniqueURLs.append(url)
                offsetsByURL[url] = []
            }
            offsetsByURL[url]?.append(offset)
        }

        var fetchStates = Array<PodcastFetchState?>(repeating: nil, count: fetchable.count)
        var answeredFetchable = 0
        var stopState: PodcastFetchState?
        var batchStart = 0
        while batchStart < uniqueURLs.count {
            guard !Task.isCancelled else {
                outcome.cancelled = true
                outcome.failures = []
                return outcome
            }
            if let authGuard, !authGuard() {
                outcome.cancelled = true
                outcome.failures = []
                return outcome
            }

            let batchEnd = min(batchStart + Self.maxURLsPerFetchBatch, uniqueURLs.count)
            let batchURLs = Array(uniqueURLs[batchStart..<batchEnd])
            let batchOffsets = batchURLs
                .flatMap { offsetsByURL[$0] ?? [] }
                .sorted()
            let batchStates: [PodcastFetchState]
            if let stopState {
                batchStates = Array(repeating: stopState, count: batchURLs.count)
            } else {
                let returned = await fetcher.fetchPodcastStates(
                    urls: batchURLs,
                    onlyFirstEpisode: true,
                    onBatch: nil
                )
                guard !Task.isCancelled else {
                    outcome.cancelled = true
                    outcome.failures = []
                    return outcome
                }
                if let authGuard, !authGuard() {
                    outcome.cancelled = true
                    outcome.failures = []
                    return outcome
                }
                guard returned.count == batchURLs.count else {
                    // A fetcher returns short only on cancellation or a
                    // changed session; neither may write partial results.
                    outcome.cancelled = true
                    outcome.failures = []
                    return outcome
                }
                batchStates = returned
            }

            var batchRateLimited = false
            var batchWaiting = false
            var retryAfterSeconds: Int?
            for (offset, url) in batchURLs.enumerated() {
                let state = batchStates[offset]
                for fetchOffset in offsetsByURL[url] ?? [] {
                    fetchStates[fetchOffset] = state
                }
                switch state {
                case .rateLimited(let retryAfter):
                    batchRateLimited = true
                    if let retryAfter, retryAfter > 0 {
                        retryAfterSeconds = max(retryAfterSeconds ?? 0, retryAfter)
                    }
                case .waiting:
                    batchWaiting = true
                case .failed, .success:
                    break
                }
            }
            if batchRateLimited {
                stopState = .rateLimited(retryAfterSeconds: retryAfterSeconds)
            } else if batchWaiting {
                stopState = .waiting
            }

            answeredFetchable += batchOffsets.count
            let answered: [(index: Int, ok: Bool)] = batchOffsets.map { fetchOffset in
                let state = fetchStates[fetchOffset] ?? .failed
                return (fetchable[fetchOffset].index, state.data != nil)
            }
            onProgress?(invalid + answeredFetchable, answered)
            batchStart = batchEnd
        }

        let states: [PodcastFetchState] = fetchStates.map { $0 ?? .failed }
        let urls = fetchable.map(\.entry.xmlURL)

        // Cancelled while fetching, or the pinned account session changed:
        // drop the fetched results; the database has not been touched.
        guard !Task.isCancelled else {
            outcome.cancelled = true
            outcome.failures = []
            return outcome
        }
        if let authGuard, !authGuard() {
            outcome.cancelled = true
            outcome.failures = []
            return outcome
        }
        guard states.count == urls.count || urls.isEmpty else {
            // The fetcher aborts without answers only on cancellation or a
            // changed session; both must not write partial results.
            outcome.cancelled = true
            outcome.failures = []
            return outcome
        }

        var imported: [PodcastImportData] = []
        var seenURLs = Set<String>()
        for (offset, item) in fetchable.enumerated() {
            guard seenURLs.insert(item.entry.xmlURL).inserted else { continue }
            let state = offset < states.count ? states[offset] : .failed
            if let data = state.data {
                imported.append(data)
                continue
            }
            let reason: ImportFailureReason
            switch state {
            case .failed:
                reason = .unreachable
            case .waiting:
                reason = .waiting
            case .rateLimited(let retryAfter):
                reason = .rateLimited
                if let retryAfter, retryAfter > 0 {
                    outcome.retryAfterSeconds = max(
                        outcome.retryAfterSeconds ?? 0, retryAfter
                    )
                }
            case .success:
                reason = .unreachable
            }
            outcome.failures.append(ImportFailure(entry: item.entry, reason: reason))
        }

        // First episodes, subscriptions and shared-pool sync states commit
        // in one transaction; direct RSS entries carry no sync state. The
        // repository skips already-followed URLs and reports actual inserts.
        guard !Task.isCancelled else {
            outcome.cancelled = true
            outcome.failures = []
            return outcome
        }
        if let authGuard, !authGuard() {
            outcome.cancelled = true
            outcome.failures = []
            return outcome
        }
        if !imported.isEmpty {
            do {
                let applied = try await database.feedRepository().applyImport(
                    imported,
                    authGuard: authGuard
                )
                if applied.abortedByAuth {
                    outcome.cancelled = true
                    outcome.failures = []
                    return outcome
                }
                outcome.imported = applied.subscriptions
                outcome.addedEpisodeCount = applied.addedEpisodeCount
            } catch is CancellationError {
                outcome.cancelled = true
                outcome.failures = []
                return outcome
            } catch {
                if Task.isCancelled {
                    outcome.cancelled = true
                    outcome.failures = []
                    return outcome
                }
                outcome.writeFailed = true
                return outcome
            }
        }
        if !outcome.imported.isEmpty {
            // The shows shelf reloads.
            NotificationCenter.default.post(name: ShowsShelfLayout.subscriptionsDidChange, object: nil)
        }
        return outcome
    }
}

// MARK: - Inbox trim hold

/// The Inbox trims episodes over its limit every 60 s. An import adds one
/// episode per show, so the trim waits while an import runs and until the
/// person has seen the result and tapped Done.
@MainActor
enum InboxTrimHold {
    private(set) static var holders = 0

    static var isHeld: Bool { holders > 0 }

    static func acquire() { holders += 1 }

    static func release() { holders = max(0, holders - 1) }
}

// MARK: - Copy

/// Every string of the import sheet and the export row, in one place.
nonisolated enum ImportCopy {

    static func shows(_ count: Int) -> String { count == 1 ? "1 show" : "\(count) shows" }

    // Confirm
    static func confirmTitle(count: Int) -> String { "Import \(shows(count))" }
    static let noFeedsTitle = "No podcast feeds in this file."
    static func allFollowedTitle(total: Int) -> String {
        total == 1 ? "You already follow this show." : "You already follow all \(total)."
    }
    static func confirmSubtitle(filename: String?, alreadyFollowed: Int) -> String {
        var parts: [String] = []
        if let filename, !filename.isEmpty { parts.append("From \(filename)") }
        if alreadyFollowed > 0 { parts.append("\(alreadyFollowed) already followed") }
        return parts.joined(separator: " \u{00B7} ")
    }
    static func confirmButton(count: Int) -> String { "Import \(shows(count))" }
    static let chooseAnotherFile = "Choose another file"
    static let chooseFile = "Choose a file"
    static let done = "Done"
    static let cancel = "Cancel"

    // Progress
    static func progressCount(finished: Int, total: Int) -> String { "\(finished) of \(total)" }

    // Result
    static func resultTitle(imported: Int) -> String {
        imported == 0 ? "No shows imported" : "\(shows(imported)) imported"
    }
    static func failedSummary(count: Int) -> String { "\(count) couldn\u{2019}t be reached" }
    static func waitingSummary(count: Int) -> String {
        "\(count) couldn\u{2019}t be imported yet"
    }
    static func retryButton(count: Int) -> String { "Try \(count) again" }
    static let writeFailedTitle = "Couldn\u{2019}t save. Nothing was imported."

    /// The Inbox-limit line; nil when nothing will leave the Inbox.
    static func inboxLimitNote(inboxCount: Int, limit: Int) -> String? {
        let removed = inboxCount - limit
        guard removed > 0 else { return nil }
        let older = removed == 1 ? "1 older one" : "\(removed) older ones"
        return "Your Inbox keeps the latest \(limit) episodes, so \(older) will leave it. "
            + "The shows stay in Library."
    }

    // Export
    static let exportFileName = "Anycast Subscriptions.opml"
    static let exportFailed = "Couldn\u{2019}t create the file. Try again."
    static let exportEmpty = "No shows yet"
    static let exportFooter =
        "Export covers the shows you follow. Playlist, history and transcripts stay on this iPhone."
}
