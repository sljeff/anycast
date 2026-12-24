import Foundation
import Observation
import AnycastKit

// MARK: - Pure reducers (lib/pages/discover.dart, 05 §6.3 P1)

/// Display phase of one category page (discover.dart:60-101).
enum DiscoverPagePhase: Equatable {
    case loading
    case loaded(rssURLs: [String])
    /// Centered white "Network Error" (discover.dart:72-78): shown for an
    /// EMPTY channel list, and for a failed fetch — the K4 crash-family fix
    /// (the Dart FutureBuilder would spin forever on a thrown future).
    case networkError
}

enum DiscoverPageReducer {
    static func phase(
        isLoading: Bool,
        failed: Bool,
        channels: [SubscriptionRow]
    ) -> DiscoverPagePhase {
        if isLoading { return .loading }
        if failed || channels.isEmpty { return .networkError }
        return .loaded(rssURLs: channels.compactMap(\.rssFeedUrl))
    }
}

/// What one category page shows while its list loads (P1.4 loading rule):
/// content stays on screen through a refresh and through a failed one; a
/// skeleton appears only when there is nothing to show AND the wait has
/// lasted past `LoadingDelay.threshold`.
enum ContentLoadDisplay: Equatable {
    /// The rows, with nothing else.
    case content
    /// The rows, plus the one-line "Couldn't update" with Retry.
    case contentWithRetry
    /// No rows yet and the wait is past the threshold: the shared skeleton rows.
    case skeleton
    /// No rows yet, inside the threshold: nothing at all (no spinner).
    case blank
    /// No rows and no fetch in flight (failed or empty): the empty state.
    case emptyError
}

enum ContentLoadReducer {
    static func display(
        hasContent: Bool, isFetching: Bool, updateFailed: Bool, skeletonDue: Bool
    ) -> ContentLoadDisplay {
        if hasContent { return updateFailed ? .contentWithRetry : .content }
        if isFetching { return skeletonDue ? .skeleton : .blank }
        return .emptyError
    }
}

/// Directory source behind a Discover category page.
enum DiscoverCategorySource: String, Equatable, Sendable {
    case v1
    case v2
}

/// App-side category entry: retains the active directory id, the legacy id
/// used for V1 fallback, and which directory the entry came from.
struct DiscoverCategoryModel: Equatable, Sendable {
    let id: String
    let name: String
    let v1CategoryID: String
    let source: DiscoverCategorySource

    init(
        id: String,
        name: String,
        v1CategoryID: String? = nil,
        source: DiscoverCategorySource = .v1
    ) {
        self.id = id
        self.name = name
        self.v1CategoryID = v1CategoryID ?? id
        self.source = source
    }

    init(v2 category: DiscoveryCategory) {
        self.init(
            id: String(category.id),
            name: category.name,
            v1CategoryID: category.v1CategoryID,
            source: .v2
        )
    }

    init(v1 category: APIClient.Category) {
        self.init(
            id: category.id,
            name: category.name,
            v1CategoryID: category.id,
            source: .v1
        )
    }
}

/// The last successful channel list per source, category and country, kept as
/// JSON in the Caches directory. Reconstructible cache only (the OS may delete
/// it; nothing depends on it, and it never touches the database). Source is
/// part of the file key so V2 entries never read old V1 files and vice versa.
nonisolated struct DiscoverChannelCache: Sendable {

    struct Entry: Codable, Equatable, Sendable {
        var rssFeedUrl: String?
        var title: String?
        var description: String?
        var imageUrl: String?
        var link: String?
        var categories: String?
        var author: String?
        var email: String?
    }

    let directory: URL

    init(directory: URL) { self.directory = directory }

    static let shared = DiscoverChannelCache(
        directory: (E2ELaunch.cacheDirectory
            ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("DiscoverChannels", isDirectory: true)
    )

    private func fileURL(
        categoryID: String, country: String, source: DiscoverCategorySource
    ) -> URL {
        let sourceKey = source == .v2 ? "v2" : "v1"
        let canonicalCountry = SettingsCodec.discoveryCountryCode(for: country)
        let safe = "\(sourceKey)_\(categoryID)_\(canonicalCountry)".map {
            $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" ? $0 : "_"
        }
        return directory.appendingPathComponent(String(safe) + ".json")
    }

    func load(
        categoryID: String, country: String, source: DiscoverCategorySource = .v1
    ) -> [SubscriptionRow]? {
        guard let data = try? Data(contentsOf: fileURL(
            categoryID: categoryID, country: country, source: source
        )),
              let entries = try? JSONDecoder().decode([Entry].self, from: data)
        else { return nil }
        return entries.map {
            SubscriptionRow(
                rssFeedUrl: $0.rssFeedUrl, title: $0.title, description: $0.description,
                imageUrl: $0.imageUrl, link: $0.link, categories: $0.categories,
                author: $0.author, email: $0.email
            )
        }
    }

    func save(
        _ channels: [SubscriptionRow], categoryID: String, country: String,
        source: DiscoverCategorySource = .v1
    ) {
        let entries = channels.map {
            Entry(
                rssFeedUrl: $0.rssFeedUrl, title: $0.title, description: $0.description,
                imageUrl: $0.imageUrl, link: $0.link, categories: $0.categories,
                author: $0.author, email: $0.email
            )
        }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? data.write(
            to: fileURL(categoryID: categoryID, country: country, source: source),
            options: .atomic
        )
    }

    /// Whether a fetched list differs from what is shown, across every
    /// displayed and seed field. Same-URL same-order refreshes still replace
    /// rows when metadata such as description or link changed.
    static func differs(_ lhs: [SubscriptionRow], _ rhs: [SubscriptionRow]) -> Bool {
        func key(_ row: SubscriptionRow) -> [String?] {
            [
                row.rssFeedUrl, row.title, row.description, row.imageUrl,
                row.link, row.categories, row.author, row.email,
            ]
        }
        return lhs.map(key) != rhs.map(key)
    }
}

/// Display phase of the whole-page category fetch (discover.dart:38-46).
/// A failed OR empty category list renders the same centered error label.
enum DiscoverCategoriesPhase: Equatable {
    case loading
    case loaded(names: [String])
    case networkError
}

enum DiscoverCategoriesReducer {
    static func phase(
        isLoading: Bool,
        failed: Bool,
        names: [String]
    ) -> DiscoverCategoriesPhase {
        if isLoading { return .loading }
        if failed || names.isEmpty { return .networkError }
        return .loaded(names: names)
    }

    static func phase(
        isLoading: Bool,
        failed: Bool,
        categories: [APIClient.Category]
    ) -> DiscoverCategoriesPhase {
        phase(isLoading: isLoading, failed: failed, names: categories.map(\.name))
    }

}

/// Search tab list phase (discover.dart:169-204 / 204-293): loading skeleton;
/// empty results; a failed fetch instead of the Dart eternal spinner (K4
/// fix). The sentence drawn for the empty and failed phases lives in
/// `SearchResultState` — this value only says which phase it is.
enum SearchListPhase: Equatable {
    case loading
    case noResults
    case loaded(count: Int)
    case networkError
}

enum SearchListReducer {
    static func phase(isLoading: Bool, failed: Bool, count: Int) -> SearchListPhase {
        if isLoading { return .loading }
        if failed { return .networkError }
        if count == 0 { return .noResults }
        return .loaded(count: count)
    }
}

// MARK: - Category paging (KeepAliveWrapper parity)

/// Category tab selection plus keep-alive bookkeeping (discover.dart:57):
/// a page materializes on first display and NEVER dies afterwards.
/// Selecting an index materializes it AND its two neighbors — the Flutter
/// PageView builds adjacent pages while they are still draggable, so a
/// swipe always lands on an already-live page.
struct DiscoverPagingModel: Equatable {
    private(set) var selectedIndex = 0
    private(set) var aliveIndices: Set<Int> = []

    /// Selects (clamped) and returns the indices that materialized now.
    mutating func select(_ index: Int, pageCount: Int) -> [Int] {
        guard pageCount > 0 else { return [] }
        let clamped = min(max(index, 0), pageCount - 1)
        selectedIndex = clamped
        return materialize([clamped, clamped - 1, clamped + 1], pageCount: pageCount)
    }

    /// Marks the given indices alive (bounds-checked); returns the newly
    /// materialized subset in ascending order.
    mutating func materialize(_ indices: [Int], pageCount: Int) -> [Int] {
        var created: [Int] = []
        for index in indices.sorted()
        where (0..<pageCount).contains(index) && !aliveIndices.contains(index) {
            aliveIndices.insert(index)
            created.append(index)
        }
        return created
    }
}

/// Country-change reload scope. Dart wraps EVERY alive category page in its
/// own `Obx(() => FutureBuilder(... countryCode.value))`
/// (discover.dart:59-64) — a change re-runs every alive builder at once, so
/// ALL alive pages refetch immediately, not only the selected one.
enum DiscoverCountryReload {
    static func reloadTargets(aliveIndices: Set<Int>) -> Set<Int> { aliveIndices }
}

// MARK: - View models

/// One category's channel list — the per-page FutureBuilder
/// (discover.dart:57-103). Instances live for the tab's lifetime
/// (KeepAliveWrapper); a reload replaces the list in place. The fetch
/// starts on FIRST display (Flutter builds a page only when it scrolls
/// into view), which is what `hasLoaded` tracks — the Dart Obx country
/// rebuild then re-runs every page that was ever built.
///
/// V2 pages page through 20-row chart snapshots with an opaque cursor. The
/// first page replaces rows; later pages append unseen rows. V1 pages are a
/// single fixed list. The legacy V1 fallback is allowed only before the
/// first V2 page succeeds; after that a failure keeps the V2 rows and marks
/// `updateFailed` for the content-with-Retry bar.
@MainActor
@Observable
final class DiscoverCategoryPageModel {

    let categoryID: String
    let v1CategoryID: String
    private let preferredSource: DiscoverCategorySource

    /// Active directory source. Starts at the category list's source and
    /// switches to V1 only for an allowed first-page fallback.
    private(set) var source: DiscoverCategorySource
    /// True once the first fetch has been requested — the Obx-alive marker
    /// for country-change reloads.
    private(set) var hasLoaded = false
    private(set) var isLoading = true
    private(set) var failed = false
    /// A fetch is in flight (with or without rows on screen).
    private(set) var isFetching = true
    /// The refresh failed while rows from the cache or an earlier fetch stay
    /// on screen ("Couldn't update" + Retry).
    private(set) var updateFailed = false
    private(set) var channels: [SubscriptionRow] = []
    /// Opaque V2 continuation cursor; nil means no further page is known.
    private(set) var nextCursor: String?
    private(set) var isLoadingMore = false

    private struct SeenChannelKeys {
        var feedUrls: Set<String> = []
        var appleIDs: Set<Int64> = []
        var podcastGUIDs: Set<String> = []

        func contains(_ channel: DiscoveryChannel) -> Bool {
            if feedUrls.contains(channel.feedUrl) { return true }
            if let appleID = channel.appleId, appleIDs.contains(appleID) { return true }
            if let guid = channel.podcastGuid, podcastGUIDs.contains(guid) { return true }
            return false
        }

        mutating func insert(_ channel: DiscoveryChannel) {
            feedUrls.insert(channel.feedUrl)
            if let appleID = channel.appleId { appleIDs.insert(appleID) }
            if let guid = channel.podcastGuid { podcastGUIDs.insert(guid) }
        }
    }

    private var generation: UInt64 = 0
    private var lastCountry: String?
    private var hasSuccessfulV2Page = false
    private var seenKeys = SeenChannelKeys()
    private var nextPageInFlight = false
    private let api: APIClient
    private let cache: DiscoverChannelCache

    init(
        categoryID: String,
        v1CategoryID: String? = nil,
        source: DiscoverCategorySource = .v1,
        api: APIClient,
        cache: DiscoverChannelCache = .shared
    ) {
        self.categoryID = categoryID
        self.v1CategoryID = v1CategoryID ?? categoryID
        self.preferredSource = source
        self.source = source
        self.api = api
        self.cache = cache
    }

    private var activeCacheCategoryID: String {
        source == .v2 ? categoryID : v1CategoryID
    }

    func display(skeletonDue: Bool) -> ContentLoadDisplay {
        ContentLoadReducer.display(
            hasContent: !channels.isEmpty, isFetching: isFetching,
            updateFailed: updateFailed, skeletonDue: skeletonDue
        )
    }

    var phase: DiscoverPagePhase {
        DiscoverPageReducer.phase(isLoading: isLoading, failed: failed, channels: channels)
    }

    /// First display starts the fetch; later calls are explicit reloads
    /// (country change) and never re-trigger off display alone.
    func loadIfNeeded(country: String) {
        guard !hasLoaded else { return }
        load(country: country)
    }

    /// Country/manual reload: reset the cursor and generation, drop late
    /// responses, and start from the category's preferred source.
    func load(country: String) {
        let country = SettingsCodec.discoveryCountryCode(for: country)
        hasLoaded = true
        let previousCountry = lastCountry
        let previousSource = source
        let countryChanged = previousCountry != nil && previousCountry != country
        lastCountry = country
        generation &+= 1
        let generation = self.generation

        nextCursor = nil
        nextPageInFlight = false
        isLoadingMore = false
        seenKeys = SeenChannelKeys()

        let keepV2Success = source == .v2 && hasSuccessfulV2Page && !countryChanged
        source = preferredSource
        hasSuccessfulV2Page = source == .v2 && keepV2Success
        failed = false
        updateFailed = false
        isFetching = true
        if countryChanged || previousSource != source {
            channels = []
        }
        if channels.isEmpty,
           let cached = cache.load(
               categoryID: activeCacheCategoryID, country: country, source: source
           ),
           !cached.isEmpty {
            channels = cached
        }
        isLoading = channels.isEmpty

        Task { [weak self] in
            await self?.runInitialLoad(country: country, generation: generation)
        }
    }

    /// Loads the next V2 page when scrolling near the end. At most one
    /// next-page request is in flight; a terminal cursor or a failed page
    /// stops automatic requests until an explicit reload/Retry.
    func loadMoreIfNeeded() async {
        guard hasLoaded, !isLoading, !isFetching, !failed, !updateFailed,
              !isLoadingMore, !nextPageInFlight,
              source == .v2, let cursor = nextCursor,
              let country = lastCountry, let appleID = Int(categoryID)
        else { return }
        let requestGeneration = generation
        nextPageInFlight = true
        isLoadingMore = true
        updateFailed = false

        do {
            let response = try await api.discoveryChartsV2(
                categoryID: appleID, country: country, cursor: cursor
            )
            guard requestGeneration == generation else { return }
            switch response.status {
            case .ok, .degraded:
                guard let rawChannels = response.channels,
                      DiscoveryChartsResponse.isValidPage(
                          status: response.status, channels: rawChannels,
                          nextCursor: response.nextCursor
                      )
                else {
                    finishNextPageFailure(requestGeneration)
                    return
                }
                applyNextV2Page(
                    rawChannels, nextCursor: response.nextCursor, country: country,
                    generation: requestGeneration
                )
            case .failed:
                finishNextPageFailure(requestGeneration)
            }
        } catch let error as V2Error where error.code == "cursor_expired" && error.status == 400 {
            guard requestGeneration == generation else { return }
            await restartV2AfterExpiredCursor(country: country)
        } catch {
            guard requestGeneration == generation else { return }
            finishNextPageFailure(requestGeneration)
        }
    }

    // MARK: - Initial load

    private func runInitialLoad(country: String, generation: UInt64) async {
        guard generation == self.generation else { return }
        if source == .v2 {
            await loadV2FirstPage(country: country, generation: generation)
        } else {
            await loadV1(country: country, generation: generation)
        }
    }

    private func loadV2FirstPage(country: String, generation: UInt64) async {
        guard generation == self.generation, source == .v2 else { return }
        guard let appleID = Int(categoryID) else {
            await handleInitialV2Failure(country: country, generation: generation)
            return
        }
        do {
            let response = try await api.discoveryChartsV2(
                categoryID: appleID, country: country, cursor: nil
            )
            guard generation == self.generation, source == .v2 else { return }
            switch response.status {
            case .ok, .degraded:
                guard let rawChannels = response.channels,
                      DiscoveryChartsResponse.isValidPage(
                          status: response.status, channels: rawChannels,
                          nextCursor: response.nextCursor
                      )
                else {
                    await handleInitialV2Failure(country: country, generation: generation)
                    return
                }
                applyV2FirstPage(
                    rawChannels, nextCursor: response.nextCursor, country: country,
                    generation: generation
                )
            case .failed:
                await handleInitialV2Failure(country: country, generation: generation)
            }
        } catch {
            await handleInitialV2Failure(country: country, generation: generation)
        }
    }

    private func handleInitialV2Failure(country: String, generation: UInt64) async {
        guard generation == self.generation, source == .v2 else { return }
        if hasSuccessfulV2Page {
            finishInitialFailureWithoutFallback(generation: generation)
            return
        }
        // Only before the first successful V2 page: switch to V1 using the
        // legacy category id, reset paging and load the V1-keyed cache only.
        self.generation &+= 1
        let fallbackGeneration = self.generation
        source = .v1
        nextCursor = nil
        nextPageInFlight = false
        isLoadingMore = false
        seenKeys = SeenChannelKeys()
        let cached = cache.load(categoryID: v1CategoryID, country: country, source: .v1) ?? []
        if DiscoverChannelCache.differs(channels, cached) {
            channels = cached
        } else if channels.isEmpty {
            channels = []
        }
        failed = false
        updateFailed = false
        isFetching = true
        isLoading = channels.isEmpty
        await loadV1(country: country, generation: fallbackGeneration)
    }

    private func loadV1(country: String, generation: UInt64) async {
        guard generation == self.generation else { return }
        do {
            let fetched = try await api.discoveryV1Channels(
                categoryID: v1CategoryID, country: country
            )
            guard generation == self.generation else { return }
            if DiscoverChannelCache.differs(channels, fetched) {
                channels = fetched
            }
            cache.save(
                fetched, categoryID: v1CategoryID, country: country, source: .v1
            )
            failed = false
            updateFailed = false
        } catch {
            guard generation == self.generation else { return }
            if channels.isEmpty {
                failed = true
                updateFailed = false
            } else {
                failed = false
                updateFailed = true
            }
        }
        guard generation == self.generation else { return }
        nextCursor = nil
        nextPageInFlight = false
        isLoadingMore = false
        isFetching = false
        isLoading = false
    }

    private func applyV2FirstPage(
        _ rawChannels: [DiscoveryChannel],
        nextCursor: String?,
        country: String,
        generation: UInt64
    ) {
        guard generation == self.generation, source == .v2 else { return }
        let rows = rawChannels.map(\.subscriptionRow)
        hasSuccessfulV2Page = true
        if DiscoverChannelCache.differs(channels, rows) {
            channels = rows
        }
        var keys = SeenChannelKeys()
        for channel in rawChannels { keys.insert(channel) }
        seenKeys = keys
        self.nextCursor = nextCursor
        failed = false
        updateFailed = false
        isFetching = false
        isLoading = false
        isLoadingMore = false
        nextPageInFlight = false
        cache.save(rows, categoryID: categoryID, country: country, source: .v2)
    }

    private func finishInitialFailureWithoutFallback(generation: UInt64) {
        guard generation == self.generation else { return }
        isFetching = false
        isLoading = false
        isLoadingMore = false
        nextPageInFlight = false
        if channels.isEmpty {
            failed = true
            updateFailed = false
        } else {
            failed = false
            updateFailed = true
        }
    }

    // MARK: - Next page and cursor recovery

    private func applyNextV2Page(
        _ rawChannels: [DiscoveryChannel],
        nextCursor: String?,
        country: String,
        generation: UInt64
    ) {
        guard generation == self.generation, source == .v2 else { return }
        var additions: [SubscriptionRow] = []
        var keys = seenKeys
        for channel in rawChannels {
            guard additions.count < 20 else { break }
            guard !keys.contains(channel) else { continue }
            keys.insert(channel)
            additions.append(channel.subscriptionRow)
        }
        seenKeys = keys
        if !additions.isEmpty {
            let updated = channels + additions
            if DiscoverChannelCache.differs(channels, updated) {
                channels = updated
            }
        }
        cache.save(channels, categoryID: categoryID, country: country, source: .v2)
        self.nextCursor = nextCursor
        failed = false
        updateFailed = false
        isFetching = false
        isLoading = false
        isLoadingMore = false
        nextPageInFlight = false
        hasSuccessfulV2Page = true
    }

    private func finishNextPageFailure(_ generation: UInt64) {
        guard generation == self.generation else { return }
        isLoadingMore = false
        nextPageInFlight = false
        isFetching = false
        isLoading = false
        if channels.isEmpty {
            failed = true
            updateFailed = false
        } else {
            failed = false
            updateFailed = true
        }
    }

    /// `cursor_expired` on a continuation: keep existing rows visible and
    /// restart the same V2 chart from page 1 (no V1 call). Replace rows only
    /// if that page succeeds.
    private func restartV2AfterExpiredCursor(country: String) async {
        generation &+= 1
        let recoveryGeneration = generation
        nextCursor = nil
        nextPageInFlight = false
        isLoadingMore = false
        isFetching = true
        updateFailed = false
        failed = false
        guard let appleID = Int(categoryID) else {
            finishRecoveryFailure(generation: recoveryGeneration)
            return
        }
        do {
            let response = try await api.discoveryChartsV2(
                categoryID: appleID, country: country, cursor: nil
            )
            guard recoveryGeneration == generation else { return }
            switch response.status {
            case .ok, .degraded:
                guard let rawChannels = response.channels,
                      DiscoveryChartsResponse.isValidPage(
                          status: response.status, channels: rawChannels,
                          nextCursor: response.nextCursor
                      )
                else {
                    finishRecoveryFailure(generation: recoveryGeneration)
                    return
                }
                applyRecoveredV2FirstPage(
                    rawChannels, nextCursor: response.nextCursor, country: country,
                    generation: recoveryGeneration
                )
            case .failed:
                finishRecoveryFailure(generation: recoveryGeneration)
            }
        } catch {
            guard recoveryGeneration == generation else { return }
            finishRecoveryFailure(generation: recoveryGeneration)
        }
    }

    private func applyRecoveredV2FirstPage(
        _ rawChannels: [DiscoveryChannel],
        nextCursor: String?,
        country: String,
        generation: UInt64
    ) {
        guard generation == self.generation, source == .v2 else { return }
        let rows = rawChannels.map(\.subscriptionRow)
        channels = rows
        var keys = SeenChannelKeys()
        for channel in rawChannels { keys.insert(channel) }
        seenKeys = keys
        self.nextCursor = nextCursor
        failed = false
        updateFailed = false
        isFetching = false
        isLoading = false
        isLoadingMore = false
        nextPageInFlight = false
        hasSuccessfulV2Page = true
        cache.save(rows, categoryID: categoryID, country: country, source: .v2)
    }

    private func finishRecoveryFailure(generation: UInt64) {
        guard generation == self.generation else { return }
        isLoadingMore = false
        nextPageInFlight = false
        isFetching = false
        isLoading = false
        if channels.isEmpty {
            failed = true
            updateFailed = false
        } else {
            failed = false
            updateFailed = true
        }
    }
}

/// The Discover tab state (discover.dart:33-111): the category fetch, the
/// paging/keep-alive bookkeeping, and the per-category page models.
@MainActor
@Observable
final class DiscoverViewModel {

    /// Internal-set for test injection; production writes flow through
    /// `loadCategories` only.
    var categories: [DiscoverCategoryModel] = []
    private(set) var categoriesLoading = true
    private(set) var categoriesFailed = false
    private(set) var paging = DiscoverPagingModel()
    private(set) var pages: [Int: DiscoverCategoryPageModel] = [:]

    private let api: APIClient
    private let countryProvider: () -> String
    private let cache: DiscoverChannelCache
    private var categoriesGeneration: UInt64 = 0

    init(
        api: APIClient,
        countryProvider: @escaping () -> String,
        cache: DiscoverChannelCache = .shared
    ) {
        self.api = api
        self.countryProvider = countryProvider
        self.cache = cache
    }

    var categoriesPhase: DiscoverCategoriesPhase {
        DiscoverCategoriesReducer.phase(
            isLoading: categoriesLoading,
            failed: categoriesFailed,
            names: categories.map(\.name)
        )
    }

    var currentCountry: String {
        SettingsCodec.discoveryCountryCode(for: countryProvider())
    }

    /// V2 categories first, without requiring sign-in; a missing, malformed
    /// or failed V2 answer falls back to the whole V1 category list.
    /// The shell prewarms the tab at launch, so this fires from viewDidLoad.
    func loadCategories() {
        categoriesLoading = true
        categoriesFailed = false
        categoriesGeneration &+= 1
        let generation = categoriesGeneration
        let api = self.api
        Task { [weak self] in
            var loaded: [DiscoverCategoryModel]?
            do {
                let response = try await api.discoveryCategoriesV2()
                if response.status.isData,
                   let categories = response.categories,
                   DiscoveryCategoriesResponse.isValidCategoryCatalog(categories) {
                    loaded = categories.map { DiscoverCategoryModel(v2: $0) }
                }
            } catch {
                loaded = nil
            }
            if loaded == nil {
                do {
                    let legacy = try await api.listCategories()
                    loaded = legacy.map { DiscoverCategoryModel(v1: $0) }
                } catch {
                    loaded = nil
                }
            }
            guard let self, self.categoriesGeneration == generation else { return }
            if let loaded {
                self.categories = loaded
                self.categoriesFailed = false
            } else {
                self.categories = []
                self.categoriesFailed = true
            }
            self.categoriesLoading = false
            self.buildPagesIfNeeded()
        }
    }

    /// Selects a category (tab tap, swipe settle, or mid-drag scrub): the
    /// selection materializes its page models plus the neighbors (so a drag
    /// lands on live pages) and starts the SELECTED page's first fetch —
    /// the Flutter PageView builds exactly the page it shows. Returns the
    /// NEW indices for the caller to install view controllers for.
    func selectCategory(_ index: Int) -> [Int] {
        let created = paging.select(index, pageCount: categories.count)
        for index in created {
            let category = categories[index]
            pages[index] = DiscoverCategoryPageModel(
                categoryID: category.id,
                v1CategoryID: category.v1CategoryID,
                source: category.source,
                api: api,
                cache: cache
            )
        }
        if let selected = pages[paging.selectedIndex] {
            selected.loadIfNeeded(country: currentCountry)
        }
        return created
    }

    /// Country change (discover.dart:59-64): every page whose Obx is alive
    /// (ever built) refetches with the new code immediately — not just the
    /// selected one.
    func countryDidChange() {
        let country = currentCountry
        for index in DiscoverCountryReload.reloadTargets(aliveIndices: paging.aliveIndices) {
            guard let page = pages[index], page.hasLoaded else { continue }
            page.load(country: country)
        }
    }

    private func buildPagesIfNeeded() {
        guard !categories.isEmpty, pages.isEmpty else { return }
        _ = selectCategory(0)
    }
}

nonisolated enum SearchResultsSource: Equatable, Sendable {
    case v2
    case v1
}

nonisolated struct SearchChannelsPage: Sendable {
    let rows: [SubscriptionRow]
    let identityKeys: [Set<String>]
    let nextCursor: String?

    init(rows: [SubscriptionRow], identityKeys: [Set<String>]? = nil, nextCursor: String?) {
        self.rows = rows
        self.identityKeys = identityKeys ?? rows.map { row in
            SearchDiscoveryIdentity.channelKeys(
                feedURL: row.rssFeedUrl ?? "", appleId: nil, podcastGuid: nil
            )
        }
        self.nextCursor = nextCursor
    }
}

nonisolated struct SearchEpisodeIdentity: Equatable, Sendable {
    let feedKey: String
    let enclosureKey: String
    let guidKey: String
    let appleTrackId: Int64?
    let titleKey: String
    let pubDateMs: Int64?

    init(
        feedURL: String,
        enclosureURL: String,
        guid: String?,
        appleTrackId: Int64?,
        title: String,
        pubDateMs: Int64?
    ) {
        self.feedKey = SearchDiscoveryIdentity.normalizedURLKey(feedURL)
        self.enclosureKey = SearchDiscoveryIdentity.normalizedURLKey(enclosureURL)
        self.guidKey = SearchDiscoveryIdentity.normalizedEpisodeGUID(guid)
        self.appleTrackId = (appleTrackId ?? 0) > 0 ? appleTrackId : nil
        self.titleKey = SearchDiscoveryIdentity.normalizedText(title)
        self.pubDateMs = pubDateMs
    }

    init(item: APIClient.EpisodeWithChannel, appleTrackId: Int64? = nil) {
        self.init(
            feedURL: item.channel.rssFeedUrl ?? "",
            enclosureURL: item.episode.enclosureUrl ?? "",
            guid: item.episode.guid,
            appleTrackId: appleTrackId,
            title: item.episode.title ?? "",
            pubDateMs: item.episode.pubDate
        )
    }

    init(episode: DiscoverySearchEpisode) {
        self.init(
            feedURL: episode.channel.feedUrl,
            enclosureURL: episode.enclosureUrl,
            guid: episode.guid,
            appleTrackId: episode.appleTrackId,
            title: episode.title,
            pubDateMs: episode.pubDateMs
        )
    }
}

/// Cross-page episode dedupe state. Rows with a feed use feed + enclosure
/// first; rows without one dedupe by normalized enclosure against all seen
/// enclosures. A feed + guid pair only dedupes when no differing non-empty
/// enclosure has been seen for that guid (preserving enclosure-mode distinct
/// episodes), then Apple track ids and same-feed title + date fingerprints
/// apply.
nonisolated struct SearchEpisodeDedupeState: Equatable, Sendable {
    private var feedEnclosureKeys: Set<String> = []
    private var allEnclosureKeys: Set<String> = []
    private var guidEnclosures: [String: Set<String>] = [:]
    private var appleTrackIds: Set<Int64> = []
    private var feedTitleDateKeys: Set<String> = []

    mutating func accepts(_ identity: SearchEpisodeIdentity) -> Bool {
        let feed = identity.feedKey
        let enclosure = identity.enclosureKey

        if !enclosure.isEmpty {
            if feed.isEmpty {
                if allEnclosureKeys.contains(enclosure) { return false }
            } else if feedEnclosureKeys.contains(SearchEpisodeAccess.key(feed, enclosure)) {
                return false
            }
        }

        var guidKey: String?
        var distinctGuidAudio = false
        if !feed.isEmpty, !identity.guidKey.isEmpty {
            let key = SearchEpisodeAccess.key(feed, identity.guidKey)
            guidKey = key
            if let priorEnclosures = guidEnclosures[key] {
                if enclosure.isEmpty { return false }
                distinctGuidAudio = priorEnclosures.contains { $0 != enclosure }
                if !distinctGuidAudio { return false }
            }
        }

        if let apple = identity.appleTrackId, appleTrackIds.contains(apple) {
            return false
        }

        var titleDateKey: String?
        if !feed.isEmpty, !identity.titleKey.isEmpty, let pubDate = identity.pubDateMs {
            let key = SearchEpisodeAccess.key(feed, identity.titleKey, String(pubDate))
            titleDateKey = key
            if !distinctGuidAudio, feedTitleDateKeys.contains(key) { return false }
        }

        if !enclosure.isEmpty {
            allEnclosureKeys.insert(enclosure)
            if !feed.isEmpty {
                feedEnclosureKeys.insert(SearchEpisodeAccess.key(feed, enclosure))
            }
        }
        if let guidKey {
            var enclosures = guidEnclosures[guidKey] ?? []
            if !enclosure.isEmpty { enclosures.insert(enclosure) }
            guidEnclosures[guidKey] = enclosures
        }
        if let apple = identity.appleTrackId { appleTrackIds.insert(apple) }
        if let titleDateKey { feedTitleDateKeys.insert(titleDateKey) }
        return true
    }
}

nonisolated private enum SearchEpisodeAccess {
    static func key(_ parts: String...) -> String {
        parts.joined(separator: "\u{0}")
    }
}

nonisolated struct SearchEpisodesPage: Sendable {
    let items: [APIClient.EpisodeWithChannel]
    let identities: [SearchEpisodeIdentity]
    let nextCursor: String?

    init(
        items: [APIClient.EpisodeWithChannel],
        identities: [SearchEpisodeIdentity]? = nil,
        nextCursor: String?
    ) {
        self.items = items
        self.identities = identities ?? items.map { SearchEpisodeIdentity(item: $0) }
        self.nextCursor = nextCursor
    }
}

nonisolated enum SearchDiscoveryIdentity {
    static func normalizedURLKey(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        guard let components = URLComponents(string: trimmed),
              let rawHost = components.host, !rawHost.isEmpty,
              let scheme = components.scheme?.lowercased()
        else { return trimmed.lowercased() }
        let host = rawHost.lowercased()
        let defaultPort = (scheme == "http" && components.port == 80)
            || (scheme == "https" && components.port == 443)
        let port = defaultPort ? nil : components.port
        let authority = host + (port.map { ":\($0)" } ?? "")
        let path = components.percentEncodedPath.isEmpty ? "/" : components.percentEncodedPath
        let query = components.percentEncodedQuery.map { "?\($0)" } ?? ""
        return "\(scheme)://\(authority)\(path)\(query)"
    }

    static func normalizedText(_ raw: String) -> String {
        let folded = raw.precomposedStringWithCompatibilityMapping
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return folded.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    static func normalizedEpisodeGUID(_ raw: String?) -> String {
        guard let raw else { return "" }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func channelKeys(
        feedURL: String, appleId: Int64?, podcastGuid: String?
    ) -> Set<String> {
        var keys: Set<String> = []
        let feed = normalizedURLKey(feedURL)
        if !feed.isEmpty { keys.insert("feed:\(feed)") }
        if let appleId, appleId > 0 { keys.insert("apple:\(appleId)") }
        let guid = normalizedText(podcastGuid ?? "")
        if !guid.isEmpty { keys.insert("guid:\(guid)") }
        return keys
    }
}

nonisolated enum SearchPageProviderError: Error, Equatable, Sendable {
    case unavailable
}

/// The global SearchPage state (discover.dart:113-306): the two tab
/// searches. Submitting a query fetches only the segment that is showing.
/// Each tab keeps independent V2 cursor paging and generation state; a first
/// V2 page failure falls back to V1, while later-page failures keep V2 rows.
@MainActor
@Observable
final class SearchPageViewModel {

    let searchText: String
    private(set) var country: String

    private(set) var channels: [SubscriptionRow] = []
    private(set) var episodes: [APIClient.EpisodeWithChannel] = []
    private(set) var channelsLoading = true
    private(set) var channelsFailed = false
    private(set) var episodesLoading = true
    private(set) var episodesFailed = false
    /// True once this search's channels request completed without error,
    /// including zero rows. A failure leaves it false.
    private(set) var channelsLoaded = false
    /// True once this search's episodes request completed without error,
    /// including zero rows. A failure leaves it false.
    private(set) var episodesLoaded = false

    private(set) var channelsSource: SearchResultsSource?
    private(set) var episodesSource: SearchResultsSource?
    private(set) var channelsNextCursor: String?
    private(set) var episodesNextCursor: String?
    private(set) var channelsPageFailed = false
    private(set) var episodesPageFailed = false
    private(set) var channelsLoadingMore = false
    private(set) var episodesLoadingMore = false

    private var channelsGeneration: UInt64 = 0
    private var episodesGeneration: UInt64 = 0
    private var channelsStarted = false
    private var episodesStarted = false
    private var channelsHasSuccessfulV2Page = false
    private var episodesHasSuccessfulV2Page = false
    private var channelsPageInFlight = false
    private var episodesPageInFlight = false
    private var channelsNeedsV2Restart = false
    private var episodesNeedsV2Restart = false
    private var channelsSeenKeys: Set<String> = []
    private var episodesSeen = SearchEpisodeDedupeState()

    private let channelsV2: (@Sendable (String, String, String?) async throws -> SearchChannelsPage)?
    private let channelsV1: @Sendable (String) async throws -> [SubscriptionRow]
    private let episodesV2: (@Sendable (String, String, String?) async throws -> SearchEpisodesPage)?
    private let episodesV1: @Sendable (String) async throws -> [APIClient.EpisodeWithChannel]

    /// Legacy single-page transport used by existing V1/debug tests.
    init(
        searchText: String,
        fetchChannels: @escaping @Sendable (String) async throws -> [SubscriptionRow],
        fetchEpisodes: @escaping @Sendable (String) async throws -> [APIClient.EpisodeWithChannel]
    ) {
        self.searchText = searchText
        self.country = ""
        self.channelsV2 = nil
        self.channelsV1 = fetchChannels
        self.episodesV2 = nil
        self.episodesV1 = fetchEpisodes
    }

    /// V2-paged transport with V1 first-page fallback.
    init(
        searchText: String,
        country: String,
        channelsV2: @escaping @Sendable (String, String, String?) async throws -> SearchChannelsPage,
        channelsV1: @escaping @Sendable (String) async throws -> [SubscriptionRow],
        episodesV2: @escaping @Sendable (String, String, String?) async throws -> SearchEpisodesPage,
        episodesV1: @escaping @Sendable (String) async throws -> [APIClient.EpisodeWithChannel]
    ) {
        self.searchText = searchText
        self.country = SettingsCodec.discoveryCountryCode(for: country)
        self.channelsV2 = channelsV2
        self.channelsV1 = channelsV1
        self.episodesV2 = episodesV2
        self.episodesV1 = episodesV1
    }

    convenience init(searchText: String, api: APIClient) {
        self.init(
            searchText: searchText,
            fetchChannels: { try await api.searchChannels(keyword: $0) },
            fetchEpisodes: { try await api.searchEpisodes(keyword: $0) }
        )
    }

    convenience init(searchText: String, api: APIClient, country: String) {
        self.init(
            searchText: searchText,
            country: country,
            channelsV2: { query, country, cursor in
                let response = try await api.discoverySearchPodcastsV2(
                    query: query, country: country, cursor: cursor
                )
                guard response.status.isData, let raw = response.channels,
                      DiscoverySearchPodcastsResponse.isValidPage(
                          status: response.status, channels: raw, nextCursor: response.nextCursor
                      )
                else { throw SearchPageProviderError.unavailable }
                return SearchChannelsPage(
                    rows: raw.map(\.subscriptionRow),
                    identityKeys: raw.map {
                        SearchDiscoveryIdentity.channelKeys(
                            feedURL: $0.feedUrl, appleId: $0.appleId, podcastGuid: $0.podcastGuid
                        )
                    },
                    nextCursor: response.nextCursor
                )
            },
            channelsV1: { try await api.searchChannels(keyword: $0) },
            episodesV2: { query, country, cursor in
                let response = try await api.discoverySearchEpisodesV2(
                    query: query, country: country, cursor: cursor
                )
                guard response.status.isData, let raw = response.episodes,
                      DiscoverySearchEpisodesResponse.isValidPage(
                          status: response.status, episodes: raw, nextCursor: response.nextCursor
                      )
                else { throw SearchPageProviderError.unavailable }
                return SearchEpisodesPage(
                    items: raw.map(\.episodeWithChannel),
                    identities: raw.map { SearchEpisodeIdentity(episode: $0) },
                    nextCursor: response.nextCursor
                )
            },
            episodesV1: { try await api.searchEpisodes(keyword: $0) }
        )
    }

    var channelsPhase: SearchListPhase {
        SearchListReducer.phase(
            isLoading: channelsLoading, failed: channelsFailed, count: channels.count
        )
    }

    var episodesPhase: SearchListPhase {
        SearchListReducer.phase(
            isLoading: episodesLoading, failed: episodesFailed, count: episodes.count
        )
    }

    func search() {
        startChannelsFirstPage()
        startEpisodesFirstPage()
    }

    func activate(tab index: Int) {
        if index == 1 {
            guard !episodesLoaded, !(episodesStarted && episodesLoading) else { return }
            startEpisodesFirstPage()
        } else {
            guard !channelsLoaded, !(channelsStarted && channelsLoading) else { return }
            startChannelsFirstPage()
        }
    }

    func retry(tab index: Int) {
        if index == 1 {
            retryEpisodes()
        } else {
            retryChannels()
        }
    }

    /// Country change resets both tabs' cursors and generations. Tabs that
    /// already started refetch under the new country; unstarted tabs wait.
    func countryDidChange(to newCountry: String) {
        let normalized = SettingsCodec.discoveryCountryCode(for: newCountry)
        guard normalized != country else { return }
        country = normalized
        guard channelsV2 != nil || episodesV2 != nil else { return }
        let reloadChannels = channelsStarted
        let reloadEpisodes = episodesStarted
        channelsGeneration &+= 1
        episodesGeneration &+= 1
        channelsPageInFlight = false
        episodesPageInFlight = false
        channelsLoadingMore = false
        episodesLoadingMore = false
        channelsPageFailed = false
        episodesPageFailed = false
        channelsNextCursor = nil
        episodesNextCursor = nil
        channelsSource = nil
        episodesSource = nil
        channelsHasSuccessfulV2Page = false
        episodesHasSuccessfulV2Page = false
        channelsNeedsV2Restart = false
        episodesNeedsV2Restart = false
        channelsSeenKeys = []
        episodesSeen = SearchEpisodeDedupeState()
        if reloadChannels { startChannelsFirstPage() } else {
            channels = []
            channelsLoading = true
            channelsFailed = false
            channelsLoaded = false
            channelsStarted = false
        }
        if reloadEpisodes { startEpisodesFirstPage() } else {
            episodes = []
            episodesLoading = true
            episodesFailed = false
            episodesLoaded = false
            episodesStarted = false
        }
    }

    private func isValidChannelsPage(_ page: SearchChannelsPage) -> Bool {
        guard page.rows.count <= 20 else { return false }
        guard !page.rows.isEmpty || page.nextCursor == nil else { return false }
        if let cursor = page.nextCursor, cursor.isEmpty { return false }
        return page.rows.allSatisfy {
            guard let url = $0.rssFeedUrl else { return false }
            return !url.isEmpty
        }
    }

    private func isValidEpisodesPage(_ page: SearchEpisodesPage) -> Bool {
        guard page.items.count <= 20 else { return false }
        guard !page.items.isEmpty || page.nextCursor == nil else { return false }
        if let cursor = page.nextCursor, cursor.isEmpty { return false }
        return page.items.allSatisfy {
            guard let url = $0.episode.enclosureUrl else { return false }
            return !url.isEmpty
        }
    }

    // MARK: - Channels

    private func startChannelsFirstPage() {
        channelsStarted = true
        channelsGeneration &+= 1
        let generation = channelsGeneration
        channelsLoading = true
        channelsFailed = false
        channelsLoaded = false
        channelsPageFailed = false
        channelsLoadingMore = false
        channelsPageInFlight = false
        channelsNextCursor = nil
        channelsSeenKeys = []
        channelsSource = nil
        channelsHasSuccessfulV2Page = false
        channelsNeedsV2Restart = false
        let query = searchText
        let country = self.country
        Task { [weak self] in
            await self?.runChannelsFirstPage(
                generation: generation, query: query, country: country
            )
        }
    }

    private func runChannelsFirstPage(
        generation: UInt64, query: String, country: String
    ) async {
        guard generation == channelsGeneration else { return }
        if let channelsV2 {
            do {
                let page = try await channelsV2(query, country, nil)
                guard generation == channelsGeneration else { return }
                guard isValidChannelsPage(page) else { throw SearchPageProviderError.unavailable }
                applyChannelsFirstPage(page, source: .v2, generation: generation)
                return
            } catch {
                guard generation == channelsGeneration else { return }
                // Only the first page is allowed to fall back to V1.
            }
        }
        await runChannelsV1Fallback(
            generation: generation, query: query, legacy: channelsV2 == nil
        )
    }

    private func runChannelsV1Fallback(
        generation: UInt64, query: String, legacy: Bool
    ) async {
        do {
            let rows = try await channelsV1(query)
            guard generation == channelsGeneration else { return }
            if legacy {
                channels = rows
                channelsSource = .v1
            } else {
                applyChannelsFirstPage(
                    SearchChannelsPage(rows: rows, nextCursor: nil),
                    source: .v1, generation: generation, filterIdentities: false
                )
            }
            channelsFailed = false
            channelsLoaded = true
            channelsLoading = false
        } catch {
            guard generation == channelsGeneration else { return }
            channels = []
            channelsFailed = true
            channelsLoaded = false
            channelsLoading = false
            channelsPageFailed = false
            channelsLoadingMore = false
            channelsPageInFlight = false
            channelsNextCursor = nil
            channelsSource = nil
            channelsHasSuccessfulV2Page = false
        }
    }

    private func applyChannelsFirstPage(
        _ page: SearchChannelsPage,
        source: SearchResultsSource,
        generation: UInt64,
        filterIdentities: Bool = true
    ) {
        guard generation == channelsGeneration else { return }
        var seen: Set<String> = []
        let rows = filterIdentities
            ? filteredChannels(page, seen: &seen, limit: 20)
            : page.rows
        channels = rows
        channelsSeenKeys = seen
        channelsNextCursor = (source == .v2 && rows.count < 100) ? page.nextCursor : nil
        channelsSource = source
        channelsHasSuccessfulV2Page = source == .v2
        channelsNeedsV2Restart = false
        channelsLoading = false
        channelsFailed = false
        channelsLoaded = true
        channelsPageFailed = false
        channelsLoadingMore = false
        channelsPageInFlight = false
    }

    private func filteredChannels(
        _ page: SearchChannelsPage, seen: inout Set<String>, limit: Int
    ) -> [SubscriptionRow] {
        var output: [SubscriptionRow] = []
        for (index, row) in page.rows.enumerated() {
            guard output.count < limit else { break }
            var keys = index < page.identityKeys.count
                ? page.identityKeys[index]
                : SearchDiscoveryIdentity.channelKeys(
                    feedURL: row.rssFeedUrl ?? "", appleId: nil, podcastGuid: nil
                )
            if keys.isEmpty, let url = row.rssFeedUrl, !url.isEmpty {
                keys = ["feed:\(SearchDiscoveryIdentity.normalizedURLKey(url))"]
            }
            if !keys.isEmpty, !keys.isDisjoint(with: seen) { continue }
            seen.formUnion(keys)
            output.append(row)
        }
        return output
    }

    private func retryChannels() {
        guard !(channelsStarted && channelsLoading),
              !channelsPageInFlight,
              !channelsLoadingMore else { return }
        if channelsPageFailed {
            if channelsNeedsV2Restart
                || (channelsSource == .v2 && channelsHasSuccessfulV2Page
                    && channelsNextCursor == nil) {
                guard !channelsPageInFlight else { return }
                channelsPageInFlight = true
                channelsLoadingMore = true
                channelsPageFailed = false
                let generation = channelsGeneration
                Task { [weak self] in
                    guard let self, self.channelsGeneration == generation else { return }
                    await self.performChannelsRestart(country: self.country)
                }
                return
            }
            if channelsSource == .v2, channelsHasSuccessfulV2Page,
               channelsNextCursor != nil {
                Task { [weak self] in await self?.loadMoreChannels(retrying: true) }
                return
            }
        }
        startChannelsFirstPage()
    }

    func loadMoreIfNeeded(tab index: Int) async {
        if index == 1 {
            await loadMoreEpisodes(retrying: false)
        } else {
            await loadMoreChannels(retrying: false)
        }
    }

    private func loadMoreChannels(retrying: Bool) async {
        guard channelsLoaded, !channelsLoading, !channelsFailed,
              channelsHasSuccessfulV2Page, channelsSource == .v2,
              channels.count < 100, let cursor = channelsNextCursor,
              channelsV2 != nil,
              !channelsPageInFlight, !channelsLoadingMore,
              (!channelsPageFailed || retrying)
        else { return }
        let generation = channelsGeneration
        let query = searchText
        let country = self.country
        channelsPageInFlight = true
        channelsLoadingMore = true
        channelsPageFailed = false
        do {
            guard let channelsV2 else { throw SearchPageProviderError.unavailable }
            let page = try await channelsV2(query, country, cursor)
            guard generation == channelsGeneration else { return }
            guard isValidChannelsPage(page) else { throw SearchPageProviderError.unavailable }
            var seen = channelsSeenKeys
            let additions = filteredChannels(
                page, seen: &seen, limit: min(20, 100 - channels.count)
            )
            channels.append(contentsOf: additions)
            channelsSeenKeys = seen
            channelsNextCursor = channels.count >= 100 ? nil : page.nextCursor
            channelsPageInFlight = false
            channelsLoadingMore = false
            channelsPageFailed = false
            channelsFailed = false
            channelsLoaded = true
        } catch let error as V2Error
            where error.code == "cursor_expired" && error.status == 400
        {
            guard generation == channelsGeneration else { return }
            channelsLoadingMore = true
            channelsPageFailed = false
            await performChannelsRestart(country: country)
        } catch {
            guard generation == channelsGeneration else { return }
            channelsPageInFlight = false
            channelsLoadingMore = false
            channelsPageFailed = true
            channelsFailed = false
            channelsLoaded = true
        }
    }

    /// Keep the existing V2 rows visible until a fresh page-1 request
    /// succeeds. This recovery never calls V1.
    private func performChannelsRestart(country: String) async {
        channelsGeneration &+= 1
        let generation = channelsGeneration
        channelsNextCursor = nil
        channelsNeedsV2Restart = false
        channelsLoadingMore = true
        channelsPageInFlight = true
        channelsPageFailed = false
        guard let channelsV2 else {
            channelsPageInFlight = false
            channelsLoadingMore = false
            channelsPageFailed = true
            channelsNeedsV2Restart = true
            return
        }
        do {
            let page = try await channelsV2(searchText, country, nil)
            guard generation == channelsGeneration else { return }
            guard isValidChannelsPage(page) else { throw SearchPageProviderError.unavailable }
            applyChannelsFirstPage(page, source: .v2, generation: generation)
        } catch {
            guard generation == channelsGeneration else { return }
            channelsPageInFlight = false
            channelsLoadingMore = false
            channelsPageFailed = true
            channelsNeedsV2Restart = true
            channelsNextCursor = nil
            channelsFailed = false
            channelsLoaded = true
        }
    }

    // MARK: - Episodes

    private func startEpisodesFirstPage() {
        episodesStarted = true
        episodesGeneration &+= 1
        let generation = episodesGeneration
        episodesLoading = true
        episodesFailed = false
        episodesLoaded = false
        episodesPageFailed = false
        episodesLoadingMore = false
        episodesPageInFlight = false
        episodesNextCursor = nil
        episodesSeen = SearchEpisodeDedupeState()
        episodesSource = nil
        episodesHasSuccessfulV2Page = false
        episodesNeedsV2Restart = false
        let query = searchText
        let country = self.country
        Task { [weak self] in
            await self?.runEpisodesFirstPage(
                generation: generation, query: query, country: country
            )
        }
    }

    private func runEpisodesFirstPage(
        generation: UInt64, query: String, country: String
    ) async {
        guard generation == episodesGeneration else { return }
        if let episodesV2 {
            do {
                let page = try await episodesV2(query, country, nil)
                guard generation == episodesGeneration else { return }
                guard isValidEpisodesPage(page) else { throw SearchPageProviderError.unavailable }
                applyEpisodesFirstPage(page, source: .v2, generation: generation)
                return
            } catch {
                guard generation == episodesGeneration else { return }
            }
        }
        await runEpisodesV1Fallback(
            generation: generation, query: query, legacy: episodesV2 == nil
        )
    }

    private func runEpisodesV1Fallback(
        generation: UInt64, query: String, legacy: Bool
    ) async {
        do {
            let fetched = try await episodesV1(query)
            guard generation == episodesGeneration else { return }
            if legacy {
                episodes = fetched
                episodesSource = .v1
            } else {
                applyEpisodesFirstPage(
                    SearchEpisodesPage(items: fetched, nextCursor: nil),
                    source: .v1, generation: generation, filterIdentities: false
                )
            }
            episodesFailed = false
            episodesLoaded = true
            episodesLoading = false
        } catch {
            guard generation == episodesGeneration else { return }
            episodes = []
            episodesFailed = true
            episodesLoaded = false
            episodesLoading = false
            episodesPageFailed = false
            episodesLoadingMore = false
            episodesPageInFlight = false
            episodesNextCursor = nil
            episodesSource = nil
            episodesHasSuccessfulV2Page = false
        }
    }

    private func applyEpisodesFirstPage(
        _ page: SearchEpisodesPage,
        source: SearchResultsSource,
        generation: UInt64,
        filterIdentities: Bool = true
    ) {
        guard generation == episodesGeneration else { return }
        var seen = SearchEpisodeDedupeState()
        let items = filterIdentities
            ? filteredEpisodes(page, seen: &seen, limit: 20)
            : page.items
        episodes = items
        episodesSeen = seen
        episodesNextCursor = (source == .v2 && items.count < 100) ? page.nextCursor : nil
        episodesSource = source
        episodesHasSuccessfulV2Page = source == .v2
        episodesNeedsV2Restart = false
        episodesLoading = false
        episodesFailed = false
        episodesLoaded = true
        episodesPageFailed = false
        episodesLoadingMore = false
        episodesPageInFlight = false
    }

    private func filteredEpisodes(
        _ page: SearchEpisodesPage, seen: inout SearchEpisodeDedupeState, limit: Int
    ) -> [APIClient.EpisodeWithChannel] {
        var output: [APIClient.EpisodeWithChannel] = []
        for (index, item) in page.items.enumerated() {
            guard output.count < limit else { break }
            let identity = index < page.identities.count
                ? page.identities[index]
                : SearchEpisodeIdentity(item: item)
            guard seen.accepts(identity) else { continue }
            output.append(item)
        }
        return output
    }

    private func retryEpisodes() {
        guard !(episodesStarted && episodesLoading),
              !episodesPageInFlight,
              !episodesLoadingMore else { return }
        if episodesPageFailed {
            if episodesNeedsV2Restart
                || (episodesSource == .v2 && episodesHasSuccessfulV2Page
                    && episodesNextCursor == nil) {
                guard !episodesPageInFlight else { return }
                episodesPageInFlight = true
                episodesLoadingMore = true
                episodesPageFailed = false
                let generation = episodesGeneration
                Task { [weak self] in
                    guard let self, self.episodesGeneration == generation else { return }
                    await self.performEpisodesRestart(country: self.country)
                }
                return
            }
            if episodesSource == .v2, episodesHasSuccessfulV2Page,
               episodesNextCursor != nil {
                Task { [weak self] in await self?.loadMoreEpisodes(retrying: true) }
                return
            }
        }
        startEpisodesFirstPage()
    }

    private func loadMoreEpisodes(retrying: Bool) async {
        guard episodesLoaded, !episodesLoading, !episodesFailed,
              episodesHasSuccessfulV2Page, episodesSource == .v2,
              episodes.count < 100, let cursor = episodesNextCursor,
              episodesV2 != nil,
              !episodesPageInFlight, !episodesLoadingMore,
              (!episodesPageFailed || retrying)
        else { return }
        let generation = episodesGeneration
        let query = searchText
        let country = self.country
        episodesPageInFlight = true
        episodesLoadingMore = true
        episodesPageFailed = false
        do {
            guard let episodesV2 else { throw SearchPageProviderError.unavailable }
            let page = try await episodesV2(query, country, cursor)
            guard generation == episodesGeneration else { return }
            guard isValidEpisodesPage(page) else { throw SearchPageProviderError.unavailable }
            var seen = episodesSeen
            let additions = filteredEpisodes(
                page, seen: &seen, limit: min(20, 100 - episodes.count)
            )
            episodes.append(contentsOf: additions)
            episodesSeen = seen
            episodesNextCursor = episodes.count >= 100 ? nil : page.nextCursor
            episodesPageInFlight = false
            episodesLoadingMore = false
            episodesPageFailed = false
            episodesFailed = false
            episodesLoaded = true
        } catch let error as V2Error
            where error.code == "cursor_expired" && error.status == 400
        {
            guard generation == episodesGeneration else { return }
            episodesLoadingMore = true
            episodesPageFailed = false
            await performEpisodesRestart(country: country)
        } catch {
            guard generation == episodesGeneration else { return }
            episodesPageInFlight = false
            episodesLoadingMore = false
            episodesPageFailed = true
            episodesFailed = false
            episodesLoaded = true
        }
    }

    private func performEpisodesRestart(country: String) async {
        episodesGeneration &+= 1
        let generation = episodesGeneration
        episodesNextCursor = nil
        episodesNeedsV2Restart = false
        episodesLoadingMore = true
        episodesPageInFlight = true
        episodesPageFailed = false
        guard let episodesV2 else {
            episodesPageInFlight = false
            episodesLoadingMore = false
            episodesPageFailed = true
            episodesNeedsV2Restart = true
            return
        }
        do {
            let page = try await episodesV2(searchText, country, nil)
            guard generation == episodesGeneration else { return }
            guard isValidEpisodesPage(page) else { throw SearchPageProviderError.unavailable }
            applyEpisodesFirstPage(page, source: .v2, generation: generation)
        } catch {
            guard generation == episodesGeneration else { return }
            episodesPageInFlight = false
            episodesLoadingMore = false
            episodesPageFailed = true
            episodesNeedsV2Restart = true
            episodesNextCursor = nil
            episodesFailed = false
            episodesLoaded = true
        }
    }
}
