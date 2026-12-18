import Foundation

/// Process-local monotonic lifecycle tokens for subscriptions. SQLite's
/// `INTEGER PRIMARY KEY` can reuse a deleted row id; every subscription add,
/// remove, replacement or K13 displacement invalidates the URL's token so an
/// in-flight response snapshotted before the membership change is rejected.
final class SubscriptionLifecycleRegistry: @unchecked Sendable {
    private let lock = NSLock()
    private var nextToken: UInt64 = 0
    private var tokens: [String: UInt64] = [:]

    func token(for url: String) -> UInt64 {
        guard !url.isEmpty else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        return tokens[url] ?? 0
    }

    @discardableResult
    func invalidate(_ url: String) -> UInt64 {
        guard !url.isEmpty else { return 0 }
        lock.lock()
        defer { lock.unlock() }
        nextToken &+= 1
        if nextToken == 0 { nextToken = 1 }
        tokens[url] = nextToken
        return nextToken
    }

    func invalidate(_ urls: [String]) {
        for url in Set(urls) where !url.isEmpty {
            _ = invalidate(url)
        }
    }
}

/// One consistent read-transaction view of a subscription together with its
/// persisted sync cursor and process-local lifecycle token.
public struct FeedSyncSubscriptionSnapshot: Equatable, Sendable {
    public let subscription: SubscriptionRow
    public let syncCursor: String?
    public let lifecycleToken: UInt64

    public init(
        subscription: SubscriptionRow,
        syncCursor: String?,
        lifecycleToken: UInt64
    ) {
        self.subscription = subscription
        self.syncCursor = syncCursor
        self.lifecycleToken = lifecycleToken
    }
}

/// One updated feed that actually committed inside the page transaction.
public struct FeedSyncAppliedMerge: Equatable, Sendable {
    public let rssFeedUrl: String
    public let subscription: SubscriptionRow
    public let syncCursor: String?
    public let lifecycleToken: UInt64

    public init(
        rssFeedUrl: String,
        subscription: SubscriptionRow,
        syncCursor: String?,
        lifecycleToken: UInt64
    ) {
        self.rssFeedUrl = rssFeedUrl
        self.subscription = subscription
        self.syncCursor = syncCursor
        self.lifecycleToken = lifecycleToken
    }
}

/// Structured result of one page's batched merge transaction.
public struct FeedSyncMergeApplyResult: Equatable, Sendable {
    public let applied: [FeedSyncAppliedMerge]

    public init(applied: [FeedSyncAppliedMerge] = []) {
        self.applied = applied
    }

    public var appliedURLs: [String] { applied.map(\.rssFeedUrl) }
    public var appliedCursors: [String: String] {
        var out: [String: String] = [:]
        for item in applied {
            if let cursor = item.syncCursor {
                out[item.rssFeedUrl] = cursor
            }
        }
        return out
    }
}
