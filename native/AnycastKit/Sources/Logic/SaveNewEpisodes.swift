import Foundation

/// computeNewEpisodes (pages/feeds.dart) — the pure merge decision of an
/// inbox refresh (G8). Local-wins semantics: a subscription is only updated
/// when its stored lastUpdated is nil (first import) or strictly OLDER than
/// the fetched channel's newest pubDate.
public enum SaveNewEpisodes {

    public struct Result: Equatable, Sendable {
        public var subscriptions: [SubscriptionRow]
        public var feedEpisodes: [FeedEpisodeRow]
        public init(subscriptions: [SubscriptionRow], feedEpisodes: [FeedEpisodeRow]) {
            self.subscriptions = subscriptions
            self.feedEpisodes = feedEpisodes
        }
    }

    /// Port of computeNewEpisodes over value types. `fetched` mirrors the
    /// batch of parseFeedResponse outputs (nil = failed feed, skipped).
    /// K4/K5 tolerance: an episode without pubDate is skipped where Dart
    /// force-unwrapped and crashed.
    public static func compute(
        fetched: [PodcastImportData?],
        local subscriptions: [SubscriptionRow]
    ) -> Result {
        var fetchedByURL: [String: PodcastImportData] = [:]
        for entry in fetched {
            guard let entry, let url = entry.subscription.rssFeedUrl else { continue }
            fetchedByURL[url] = entry
        }

        var updatedSubscriptions: [SubscriptionRow] = []
        var updatedEpisodes: [FeedEpisodeRow] = []

        for subscription in subscriptions {
            guard let rssFeedUrl = subscription.rssFeedUrl,
                  let fetched = fetchedByURL[rssFeedUrl]
            else { continue }

            if let localLastUpdated = subscription.lastUpdated {
                // Dart dereferences `fetched.subscription!.lastUpdated!` here
                // and crashes when the fetched value is nil (a first episode
                // without pubDate); skipping the subscription is the port's
                // K4/K5 tolerance for that crash.
                guard let fetchedLastUpdated = fetched.subscription.lastUpdated else { continue }
                if localLastUpdated >= fetchedLastUpdated {
                    continue // local wins
                }
            }

            updatedSubscriptions.append(fetched.subscription)

            if subscription.lastUpdated == nil {
                // First import — or a stored NULL, which Dart treats the
                // same way: only the first (newest) episode is added.
                if let newest = fetched.feedEpisodes.first {
                    updatedEpisodes.append(newest)
                }
                continue
            }
            for episode in fetched.feedEpisodes {
                guard let pubDate = episode.pubDate,
                      pubDate > subscription.lastUpdated!
                else { continue }
                updatedEpisodes.append(episode)
            }
        }

        return Result(subscriptions: updatedSubscriptions, feedEpisodes: updatedEpisodes)
    }
}

/// parseFeedResponse (utils/rss_fetcher.dart:76-129) — the pure RSS body →
/// (subscription, episodes) mapping, G7. Byte-parity notes:
/// - channel description goes through htmlToText + trim; title is trimmed.
/// - imageUrl = <image><url> else itunes:image@href else "".
/// - categories = channel <category> texts joined with ",".
/// - items sorted by pubDate DESC; a nil pubDate sorts LAST (the Dart sort
///   crashed on nil — K5 fix, recorded in G7's note).
/// - onlyFirstEpisode: bound = 1 (or 0 when empty); an item without an
///   `<enclosure>` ELEMENT is SKIPPED but does NOT extend the bound — a feed
///   whose newest item lacks an enclosure imports zero episodes (shipped
///   quirk). An enclosure whose `url` attribute is missing still keeps the
///   episode with enclosureUrl = nil (Dart: RssEnclosure exists whenever the
///   element does; only `enclosure == null` skips).
/// - empty result → lastUpdated = import time (`now` injected for tests);
///   otherwise the FIRST episode's pubDate, even when nil — Dart stores NULL
///   (rss_fetcher.dart:123-127), and compute then keeps re-entering the
///   first-import branch until a dated episode arrives. Swallowing the NULL
///   into `now` would freeze the subscription forever (`now >= pubDate`).
public struct PodcastImportData: Equatable, Sendable {
    public var subscription: SubscriptionRow
    public var feedEpisodes: [FeedEpisodeRow]
    /// Server feed id when this entry came from the shared feed pool.
    public var feedId: String?
    /// Server sync cursor to persist with the subscription on follow/import.
    public var syncCursor: String?

    public init(
        subscription: SubscriptionRow,
        feedEpisodes: [FeedEpisodeRow],
        feedId: String? = nil,
        syncCursor: String? = nil
    ) {
        self.subscription = subscription
        self.feedEpisodes = feedEpisodes
        self.feedId = feedId
        self.syncCursor = syncCursor
    }
}

/// Shared row mapping used by the direct RSS parser, feed sync merges and
/// the shared feed pool preview/episodes endpoints. All user-visible values
/// are normalized in one place so every source lands the same local rows.
public enum FeedEpisodeMapping {

    public static func subscription(
        rssFeedUrl: String,
        title: String?,
        description: String?,
        imageUrl: String,
        link: String?,
        categories: [String],
        author: String?,
        email: String?,
        lastUpdated: Int64?
    ) -> SubscriptionRow {
        var subscription = SubscriptionRow()
        subscription.rssFeedUrl = rssFeedUrl
        subscription.title = title?.dartTrimmed()
        subscription.description = HtmlText.htmlToText(description).dartTrimmed()
        subscription.imageUrl = imageUrl
        subscription.link = link
        subscription.categories = categories.joined(separator: ",")
        subscription.author = author
        subscription.email = email
        subscription.lastUpdated = lastUpdated
        return subscription
    }

    public static func episode(
        title: String?,
        description: String?,
        duration: Int64?,
        enclosureUrl: String?,
        pubDate: Int64?,
        imageUrl: String?,
        channelTitle: String?,
        rssFeedUrl: String?,
        guid: String?
    ) -> FeedEpisodeRow {
        var episode = FeedEpisodeRow()
        episode.title = title?.dartTrimmed()
        episode.description = description?.dartTrimmed()
        episode.duration = duration
        episode.enclosureUrl = enclosureUrl
        episode.pubDate = pubDate
        episode.imageUrl = imageUrl
        episode.channelTitle = channelTitle?.dartTrimmed()
        episode.rssFeedUrl = rssFeedUrl
        episode.guid = guid
        return episode
    }

    /// Maps the server preview channel into the subscription row.
    public static func poolSubscription(
        channel: FeedSyncChannel,
        rssFeedUrl: String,
        newestEpisode: FeedPoolEpisode?,
        nowEpochMilliseconds: Int64
    ) -> SubscriptionRow {
        let lastUpdated: Int64?
        if let newestEpisode {
            lastUpdated = newestEpisode.pubDateMs
        } else {
            lastUpdated = nowEpochMilliseconds
        }
        return subscription(
            rssFeedUrl: rssFeedUrl,
            title: channel.title,
            description: channel.description,
            imageUrl: channel.imageUrl ?? "",
            link: channel.link,
            categories: channel.categories,
            author: channel.author,
            email: channel.email,
            lastUpdated: lastUpdated
        )
    }

    public static func poolEpisode(
        _ wire: FeedPoolEpisode,
        channel: FeedSyncChannel?,
        rssFeedUrl: String
    ) -> FeedEpisodeRow {
        let channelImage = channel?.imageUrl ?? ""
        let image: String
        if let wireImage = wire.imageUrl, !wireImage.isEmpty {
            image = wireImage
        } else {
            image = channelImage
        }
        return episode(
            title: wire.title,
            description: wire.description,
            duration: wire.durationMs,
            enclosureUrl: wire.enclosureUrl,
            pubDate: wire.pubDateMs,
            imageUrl: image,
            channelTitle: channel?.title,
            rssFeedUrl: rssFeedUrl,
            guid: wire.guid
        )
    }

    public static func poolImportData(
        rssFeedUrl: String,
        feedId: String,
        syncCursor: String,
        channel: FeedSyncChannel,
        newestEpisode: FeedPoolEpisode?,
        nowEpochMilliseconds: Int64
    ) -> PodcastImportData {
        let subscription = poolSubscription(
            channel: channel,
            rssFeedUrl: rssFeedUrl,
            newestEpisode: newestEpisode,
            nowEpochMilliseconds: nowEpochMilliseconds
        )
        let mappedNewest = newestEpisode.map {
            poolEpisode($0, channel: channel, rssFeedUrl: rssFeedUrl)
        }
        return PodcastImportData(
            subscription: subscription,
            feedEpisodes: mappedNewest.map { [$0] } ?? [],
            feedId: feedId,
            syncCursor: syncCursor
        )
    }
}

public enum PodcastFeedParser {

    public static func parse(
        rssFeedUrl: String,
        xmlData: Data,
        onlyFirstEpisode: Bool = true,
        nowEpochMilliseconds: Int64 = { Int64(Date().timeIntervalSince1970 * 1000) }()
    ) -> PodcastImportData? {
        guard let feed = RSSXMLParser.parse(data: xmlData) else { return nil }

        var subscription = FeedEpisodeMapping.subscription(
            rssFeedUrl: rssFeedUrl,
            title: feed.title,
            description: feed.description,
            imageUrl: feed.imageURL ?? feed.iTunesImageHref ?? "",
            link: feed.link,
            categories: feed.categories,
            author: feed.iTunesAuthor,
            email: feed.iTunesOwnerEmail,
            lastUpdated: nil
        )

        // pubDate DESC via Dart's own (unstable, dual-pivot) sort — the
        // golden locks the exact order of equal-pubDate items. Missing
        // pubDates sort last (K5 tolerance; the Dart sort crashed on nil).
        let items = DartSort.sorted(feed.items) { lhs, rhs in
            switch (lhs.pubDateEpochMilliseconds, rhs.pubDateEpochMilliseconds) {
            case let (l?, r?): return r > l ? 1 : (r < l ? -1 : 0) // DESC
            case (nil, _?): return 1
            case (_?, nil): return -1
            default: return 0
            }
        }

        var feedEpisodes: [FeedEpisodeRow] = []
        var length = onlyFirstEpisode ? 1 : items.count
        if items.isEmpty { length = 0 }

        for index in 0..<length {
            let item = items[index]
            guard item.hasEnclosure else { continue }

            // Deviation from rss_fetcher.dart (summary first): hosts such as
            // Amperwave and Simplecast publish itunes:summary as the
            // description with its tags stripped and nothing in their place,
            // so paragraphs run together ("Public Media.Storytellers:"). A
            // markup description keeps that structure, and the display path
            // already renders a leading '<' as HTML.
            let description = item.description?.dartTrimmed()
            let selectedDescription: String?
            if let description, description.hasPrefix("<") {
                selectedDescription = description
            } else {
                selectedDescription = item.iTunesSummary?.dartTrimmed() ?? description
            }
            let episode = FeedEpisodeMapping.episode(
                title: item.title,
                description: selectedDescription,
                duration: item.iTunesDurationMilliseconds,
                enclosureUrl: item.enclosureURL,
                pubDate: item.pubDateEpochMilliseconds,
                imageUrl: item.iTunesImageHref ?? subscription.imageUrl,
                channelTitle: subscription.title,
                rssFeedUrl: subscription.rssFeedUrl,
                guid: item.guid
            )
            feedEpisodes.append(episode)
        }

        subscription.lastUpdated = feedEpisodes.isEmpty
            ? nowEpochMilliseconds
            : feedEpisodes[0].pubDate
        return PodcastImportData(subscription: subscription, feedEpisodes: feedEpisodes)
    }
}
