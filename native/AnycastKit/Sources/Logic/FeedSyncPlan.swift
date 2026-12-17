import Foundation

/// Identity key for an Inbox episode whose feed supplied a non-empty GUID.
public struct FeedSyncGuidKey: Hashable, Sendable {
    public let rssFeedUrl: String
    public let guid: String

    public init(rssFeedUrl: String, guid: String) {
        self.rssFeedUrl = rssFeedUrl
        self.guid = guid
    }
}

/// The existing Inbox identities consulted before inserting synced episodes.
public struct FeedInboxIdentity: Equatable, Sendable {
    public var enclosureUrls: Set<String>
    public var guidKeys: Set<FeedSyncGuidKey>

    public init(enclosureUrls: Set<String> = [], guidKeys: Set<FeedSyncGuidKey> = []) {
        self.enclosureUrls = enclosureUrls
        self.guidKeys = guidKeys
    }

    public static let empty = FeedInboxIdentity()
}

/// Expected persisted sync cursor for generation/ordering validation.
public enum FeedSyncCursorExpectation: Equatable, Sendable {
    case absent
    case present(String)
}

/// One updated feed's transactional Inbox merge.
public struct FeedSyncMerge: Equatable, Sendable {
    public let rssFeedUrl: String
    /// Subscription generation expected to still exist when this merge is
    /// committed. Guards against an unsubscribe + same-URL resubscribe while
    /// a sync response is in flight.
    public let expectedSubscriptionId: Int64?
    public let subscription: SubscriptionRow
    public let episodes: [FeedEpisodeRow]
    /// Cursor to upsert in the same transaction. Nil leaves the existing
    /// cursor untouched (cursors are never deleted by a sync merge).
    public let syncState: FeedSyncStateRow?
    public let identityMode: FeedSyncIdentityMode
    public let hasMore: Bool
    /// When non-nil, the current stored cursor must match this expectation
    /// inside the merge transaction. Guards delete + same-URL resubscribe even
    /// if SQLite reuses the subscription row id.
    public let expectedSyncCursor: FeedSyncCursorExpectation?
    public let expectedLifecycleToken: UInt64

    public init(
        rssFeedUrl: String,
        subscription: SubscriptionRow,
        episodes: [FeedEpisodeRow],
        syncState: FeedSyncStateRow?,
        identityMode: FeedSyncIdentityMode = .guid,
        hasMore: Bool = false,
        expectedSubscriptionId: Int64? = nil,
        expectedSyncCursor: FeedSyncCursorExpectation? = nil,
        expectedLifecycleToken: UInt64 = 0
    ) {
        self.rssFeedUrl = rssFeedUrl
        self.expectedSubscriptionId = expectedSubscriptionId ?? subscription.id
        self.subscription = subscription
        self.episodes = episodes
        self.syncState = syncState
        self.identityMode = identityMode
        self.hasMore = hasMore
        self.expectedSyncCursor = expectedSyncCursor
        self.expectedLifecycleToken = expectedLifecycleToken
    }
}

/// Pure translation of one page of `POST /api/v2/feeds/sync` answers into
/// local Inbox merges, single-source direct fetches, pending rechecks and
/// paging continuations.
public struct FeedSyncPlan: Equatable, Sendable {
    public var merges: [FeedSyncMerge]
    /// Explicit `direct_only` single sources. Cursors are deleted only later,
    /// inside the successful direct-refresh transaction.
    public var directFetchURLs: [String]
    /// Sources whose first pool fetch is still pending; never fetched directly.
    public var pendingURLs: [String]
    /// Updated sources with `has_more == true`, in answer order.
    public var moreFeedURLs: [String]
    /// Deferred sources whose reason is `page_budget`.
    public var deferredPageBudgetURLs: [String]
    /// Deferred sources with `capacity` (or an absent reason).
    public var deferredCapacityURLs: [String]
    /// URLs the server declared invalid; no direct fetch or cursor change.
    public var invalidURLs: [String]
    /// Updated-with-more and page-budget answers only, in answer order.
    public var continuationURLs: [String]
    public var featureFlags: [String: Bool]
    public var isDisabled: Bool
    /// True when an HTTP 200 `ok` payload failed response-shape validation.
    /// Malformed payloads do not update flags, merge rows or trigger direct
    /// fetches.
    public var isMalformed: Bool

    public init(
        merges: [FeedSyncMerge] = [],
        directFetchURLs: [String] = [],
        pendingURLs: [String] = [],
        moreFeedURLs: [String] = [],
        deferredPageBudgetURLs: [String] = [],
        deferredCapacityURLs: [String] = [],
        invalidURLs: [String] = [],
        continuationURLs: [String] = [],
        featureFlags: [String: Bool] = [:],
        isDisabled: Bool = false,
        isMalformed: Bool = false
    ) {
        self.merges = merges
        self.directFetchURLs = directFetchURLs
        self.pendingURLs = pendingURLs
        self.moreFeedURLs = moreFeedURLs
        self.deferredPageBudgetURLs = deferredPageBudgetURLs
        self.deferredCapacityURLs = deferredCapacityURLs
        self.invalidURLs = invalidURLs
        self.continuationURLs = continuationURLs
        self.featureFlags = featureFlags
        self.isDisabled = isDisabled
        self.isMalformed = isMalformed
    }

    /// Translates a decoded HTTP 200 sync answer. The response must cover
    /// exactly the URLs requested on this page — local subscriptions outside
    /// the current page are not part of the coverage set.
    public static func plan(
        response: FeedSyncResponse,
        requestedURLs: [String],
        subscriptions: [SubscriptionRow],
        existingEnclosureURLs: Set<String>,
        existingGuidKeys: Set<FeedSyncGuidKey> = [],
        existingSyncCursors: [String: String]? = nil,
        existingLifecycleTokens: [String: UInt64] = [:],
        nowEpochMilliseconds: Int64 = Int64((Date().timeIntervalSince1970 * 1_000).rounded())
    ) -> FeedSyncPlan {
        if response.status == .disabled {
            var allURLs: [String] = []
            for subscription in subscriptions {
                guard let url = subscription.rssFeedUrl, !url.isEmpty else { continue }
                appendUnique(url, to: &allURLs)
            }
            return FeedSyncPlan(
                directFetchURLs: allURLs,
                featureFlags: response.features,
                isDisabled: true
            )
        }

        var requestedUnique: [String] = []
        for url in requestedURLs where !url.isEmpty {
            appendUnique(url, to: &requestedUnique)
        }
        let answerURLs = response.feeds.map(\.url)
        let answerSet = Set(answerURLs)
        let requestedSet = Set(requestedUnique)
        let coverageValid = response.feeds.count == requestedUnique.count
            && answerURLs.count == answerSet.count
            && answerSet == requestedSet
        guard coverageValid else {
            return FeedSyncPlan(featureFlags: [:], isMalformed: true)
        }

        var localByURL: [String: SubscriptionRow] = [:]
        for subscription in subscriptions {
            guard let url = subscription.rssFeedUrl, !url.isEmpty else { continue }
            if localByURL[url] == nil {
                localByURL[url] = subscription
            }
        }

        var enclosureUrls = existingEnclosureURLs
        var guidKeys = existingGuidKeys
        var merges: [FeedSyncMerge] = []
        var directFetchURLs: [String] = []
        var pendingURLs: [String] = []
        var moreFeedURLs: [String] = []
        var deferredPageBudgetURLs: [String] = []
        var deferredCapacityURLs: [String] = []
        var invalidURLs: [String] = []
        var continuationURLs: [String] = []

        for answer in response.feeds {
            switch answer {
            case .unchanged:
                break

            case let .updated(
                url,
                feedId,
                identityMode,
                channel,
                episodes,
                syncCursor,
                hasMore
            ):
                guard let local = localByURL[url] else { continue }
                let feedURL = local.rssFeedUrl ?? url
                var processed: [FeedEpisodeRow] = []
                var kept: [FeedEpisodeRow] = []

                for wire in episodes {
                    let row = makeEpisode(wire, localSubscription: local, rssFeedUrl: feedURL)
                    processed.append(row)

                    if let enclosureUrl = row.enclosureUrl,
                       !enclosureUrl.isEmpty,
                       enclosureUrls.contains(enclosureUrl) {
                        continue
                    }
                    if identityMode == .guid,
                       let guid = row.guid,
                       !guid.isEmpty {
                        let key = FeedSyncGuidKey(rssFeedUrl: feedURL, guid: guid)
                        if guidKeys.contains(key) { continue }
                        guidKeys.insert(key)
                    }
                    if let enclosureUrl = row.enclosureUrl, !enclosureUrl.isEmpty {
                        enclosureUrls.insert(enclosureUrl)
                    }
                    kept.append(row)
                }

                let subscription = makeSubscription(
                    channel: channel,
                    localSubscription: local,
                    rssFeedUrl: feedURL,
                    processedEpisodes: processed
                )
                let syncState = syncCursor.map {
                    FeedSyncStateRow(
                        rssFeedUrl: feedURL,
                        feedId: feedId,
                        syncCursor: $0,
                        syncedAt: nowEpochMilliseconds
                    )
                }
                let cursorExpectation: FeedSyncCursorExpectation? = existingSyncCursors.map {
                    if let cursor = $0[url] { return .present(cursor) }
                    return .absent
                }
                merges.append(FeedSyncMerge(
                    rssFeedUrl: feedURL,
                    subscription: subscription,
                    episodes: kept,
                    syncState: syncState,
                    identityMode: identityMode,
                    hasMore: hasMore,
                    expectedSubscriptionId: local.id,
                    expectedSyncCursor: cursorExpectation,
                    expectedLifecycleToken: existingLifecycleTokens[url] ?? 0
                ))
                if hasMore {
                    appendUnique(url, to: &moreFeedURLs)
                    appendUnique(url, to: &continuationURLs)
                }

            case let .deferred(url, reason):
                if reason == .pageBudget {
                    appendUnique(url, to: &deferredPageBudgetURLs)
                    appendUnique(url, to: &continuationURLs)
                } else {
                    appendUnique(url, to: &deferredCapacityURLs)
                }

            case let .pending(url):
                appendUnique(url, to: &pendingURLs)

            case let .directOnly(url, _):
                appendUnique(url, to: &directFetchURLs)

            case let .invalid(url):
                appendUnique(url, to: &invalidURLs)
            }
        }

        return FeedSyncPlan(
            merges: merges,
            directFetchURLs: directFetchURLs,
            pendingURLs: pendingURLs,
            moreFeedURLs: moreFeedURLs,
            deferredPageBudgetURLs: deferredPageBudgetURLs,
            deferredCapacityURLs: deferredCapacityURLs,
            invalidURLs: invalidURLs,
            continuationURLs: continuationURLs,
            featureFlags: response.features
        )
    }

    // MARK: - Field mapping (PodcastFeedParser parity)

    private static func makeEpisode(
        _ wire: FeedSyncEpisode,
        localSubscription: SubscriptionRow,
        rssFeedUrl: String
    ) -> FeedEpisodeRow {
        FeedEpisodeRow(
            title: wire.title.dartTrimmed(),
            description: wire.description.dartTrimmed(),
            duration: wire.durationMs,
            enclosureUrl: wire.enclosureUrl,
            pubDate: wire.pubDateMs ?? wire.firstSeenMs,
            imageUrl: wire.imageUrl,
            channelTitle: localSubscription.title,
            rssFeedUrl: rssFeedUrl,
            guid: wire.guid
        )
    }

    private static func makeSubscription(
        channel: FeedSyncChannel,
        localSubscription: SubscriptionRow,
        rssFeedUrl: String,
        processedEpisodes: [FeedEpisodeRow]
    ) -> SubscriptionRow {
        var subscription = SubscriptionRow()
        subscription.id = localSubscription.id
        subscription.rssFeedUrl = rssFeedUrl
        subscription.title = channel.title?.dartTrimmed()
        subscription.description = HtmlText.htmlToText(channel.description).dartTrimmed()
        subscription.imageUrl = channel.imageUrl ?? ""
        subscription.link = channel.link
        subscription.categories = channel.categories.joined(separator: ",")
        subscription.author = channel.author
        subscription.email = channel.email

        let stored = localSubscription.lastUpdated
        let latest = processedEpisodes.compactMap(\.pubDate).max()
        if let stored, let latest {
            subscription.lastUpdated = max(stored, latest)
        } else if let stored {
            subscription.lastUpdated = stored
        } else {
            subscription.lastUpdated = latest
        }
        return subscription
    }

    private static func appendUnique(_ value: String, to array: inout [String]) {
        if !array.contains(value) { array.append(value) }
    }
}
