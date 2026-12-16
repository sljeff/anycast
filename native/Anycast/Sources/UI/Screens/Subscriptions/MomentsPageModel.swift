import Foundation
import AnycastKit

/// Pure presentation model for the Moments screen: truthful sync-state copy,
/// All/episode filtering, and card metadata formatting.
struct MomentsPageModel: Equatable {

    enum Filter: Hashable, Equatable, Sendable {
        case all
        case episode(String)

        var episodeURL: String? {
            if case .episode(let url) = self { return url }
            return nil
        }
    }

    struct EpisodeOption: Equatable, Identifiable, Sendable {
        let id: String
        let showTitle: String
        let episodeTitle: String

        var title: String {
            let episode = episodeTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            if !episode.isEmpty { return episode }
            let show = showTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            return show.isEmpty ? "Untitled episode" : show
        }
    }

    enum SyncTapAction: Equatable, Sendable {
        case none
        case retrySync
        case reviewRejected
    }

    enum SyncPill: Equatable {
        case hidden
        case title(String, retry: Bool)

        var text: String? {
            switch self {
            case .hidden: return nil
            case .title(let title, _): return title
            }
        }

        var isRetry: Bool {
            switch self {
            case .hidden: return false
            case .title(_, let retry): return retry
            }
        }
    }

    var moments: [Moment]
    var filter: Filter

    init(moments: [Moment] = [], filter: Filter = .all) {
        self.moments = moments
        self.filter = filter
    }

    // MARK: - Sync status

    /// Truthful status copy derived from the sync controller's state:
    /// `Synced` appears only for `.synced` with no rejected rows.
    static func syncPill(
        status: MomentsSyncController.SyncStatus,
        rejectedCount: Int = 0
    ) -> SyncPill {
        switch status {
        case .signedOut:
            return .hidden
        case .synced:
            if rejectedCount > 0 {
                return .title("Sync issue · Tap to retry", retry: true)
            }
            return .title("Synced", retry: false)
        case .syncing:
            return .title("Syncing…", retry: false)
        case .pending:
            return .title("Pending sync", retry: false)
        case .offline:
            return .title("Offline · Saved locally", retry: false)
        case .partial, .error:
            return .title("Sync issue · Tap to retry", retry: true)
        }
    }

    static func syncStatusText(
        status: MomentsSyncController.SyncStatus,
        rejectedCount: Int = 0
    ) -> String? {
        syncPill(status: status, rejectedCount: rejectedCount).text
    }

    static func needsRetry(
        status: MomentsSyncController.SyncStatus,
        rejectedCount: Int = 0
    ) -> Bool {
        syncPill(status: status, rejectedCount: rejectedCount).isRetry
    }

    /// What tapping the status pill should do. Rejected rows need review/edit
    /// (or an explicit re-queue); transient failures can retry sync directly.
    static func syncTapAction(
        status: MomentsSyncController.SyncStatus,
        rejectedCount: Int = 0
    ) -> SyncTapAction {
        switch status {
        case .signedOut, .syncing, .pending, .offline:
            return .none
        case .synced:
            return rejectedCount > 0 ? .reviewRejected : .none
        case .partial:
            return .reviewRejected
        case .error:
            return rejectedCount > 0 ? .reviewRejected : .retrySync
        }
    }

    static func syncStatusTitle(
        _ status: MomentsSyncController.SyncStatus,
        rejectedCount: Int = 0
    ) -> String? {
        syncStatusText(status: status, rejectedCount: rejectedCount)
    }

    // MARK: - Filtering

    static func filtered(_ moments: [Moment], by filter: Filter) -> [Moment] {
        switch filter {
        case .all:
            return moments
        case .episode(let url):
            let target = url.trimmingCharacters(in: .whitespacesAndNewlines)
            return moments.filter {
                $0.enclosureURL.trimmingCharacters(in: .whitespacesAndNewlines) == target
            }
        }
    }

    static func filtered(_ moments: [Moment], episodeURL: String?) -> [Moment] {
        guard let episodeURL else { return moments }
        return filtered(moments, by: .episode(episodeURL))
    }

    static func filter(_ moments: [Moment], by filter: Filter) -> [Moment] {
        filtered(moments, by: filter)
    }

    static func filter(_ moments: [Moment], episodeURL: String?) -> [Moment] {
        filtered(moments, episodeURL: episodeURL)
    }

    /// The All filter and one option per unique episode, in first-seen order.
    static func episodeOptions(for moments: [Moment]) -> [EpisodeOption] {
        var seen = Set<String>()
        var options: [EpisodeOption] = []
        for moment in moments {
            let url = moment.enclosureURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !url.isEmpty, !seen.contains(url) else { continue }
            seen.insert(url)
            options.append(EpisodeOption(
                id: url,
                showTitle: moment.showTitle,
                episodeTitle: moment.episodeTitle
            ))
        }
        return options
    }

    var episodeOptions: [EpisodeOption] {
        Self.episodeOptions(for: moments)
    }

    var filteredMoments: [Moment] {
        Self.filtered(moments, by: filter)
    }

    // MARK: - Card metadata

    static func lineCount(for moment: Moment) -> Int {
        let nonEmpty = moment.text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !String($0).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return max(1, nonEmpty.count)
    }

    static func sourceMeta(for moment: Moment) -> String {
        switch moment.source {
        case .summaryQuote:
            return "AI Summary"
        case .transcript, .migrated:
            let count = lineCount(for: moment)
            return count > 1 ? "\(count) lines · Transcript" : "1 line"
        }
    }

    static func timestampRangeText(
        startMilliseconds: Int,
        endMilliseconds: Int
    ) -> String {
        let start = max(0, startMilliseconds)
        let end = max(start, endMilliseconds)
        let startText = LyricsTimestamp.string(milliseconds: start)
        guard end != start else { return startText }
        return "\(startText) – \(LyricsTimestamp.string(milliseconds: end))"
    }

    static func timestampRangeText(for moment: Moment) -> String {
        timestampRangeText(
            startMilliseconds: moment.startMilliseconds,
            endMilliseconds: moment.endMilliseconds
        )
    }
}
