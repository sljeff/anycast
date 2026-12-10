import UIKit
import Testing
import AnycastKit
@testable import Anycast

/// Batch C page actions on the real Channel page: instant Share, Follow toast
/// rules and the Resume / Play latest primary button.
@Suite(.serialized)
@MainActor
struct ChannelPageActionsTests {

    private func header(_ host: ChannelHost) throws -> ChannelHeaderCell {
        try #require(host.collection.cellForItem(at: IndexPath(item: 0, section: 0)) as? ChannelHeaderCell)
    }

    @Test("Share presents synchronously with the long URL, then the cached short URL; a second tap does not present again")
    func shareIsInstant() async throws {
        let host = try await ChannelHost.make(count: 3)
        defer { host.close() }
        let model = ChannelSessionStore.shared.entry(context: host.context, rssFeedURL: host.rssFeedURL).model
        let longURL = ShareURL.channel(rssFeedURL: host.rssFeedURL)
        let share = try header(host).shareButton
        var presented: [UIActivityViewController] = []
        host.channel.activityPresenter = { presented.append($0) }

        // No await between the tap and the presentation.
        host.channel.shareTapped(share)
        #expect(presented.count == 1)
        #expect(host.channel.lastSharedText == "Test show\n\(longURL)")

        host.channel.shareTapped(share)
        #expect(presented.count == 1, "a second tap while the panel is in flight presented again")

        presented[0].completionWithItemsHandler?(nil, false, nil, nil)
        let short = try #require(URL(string: "https://short.invalid/abc"))
        model.setShortShareURLForTests(short)
        host.channel.shareTapped(share)
        #expect(presented.count == 2)
        #expect(host.channel.lastSharedText == "Test show\nhttps://short.invalid/abc")
    }

    @Test("Follow toast only says what the button does not: latest episode added when the show has episodes")
    func followToastRules() async throws {
        #expect(ChannelViewController.followToast(insertedLatest: true) == "Latest episode added to Inbox")
        #expect(ChannelViewController.followToast(insertedLatest: false) == nil)

        let withEpisodes = try await ChannelHost.make(count: 2)
        defer { withEpisodes.close() }
        var toasts: [String] = []
        withEpisodes.channel.toastSink = { toasts.append($0) }
        try header(withEpisodes).subscribeButton.sendActions(for: .touchUpInside)
        try await withEpisodes.waitFor { !toasts.isEmpty }
        #expect(toasts == ["Latest episode added to Inbox"])

        let empty = try await ChannelHost.make(count: 0)
        defer { empty.close() }
        var emptyToasts: [String] = []
        empty.channel.toastSink = { emptyToasts.append($0) }
        try header(empty).subscribeButton.sendActions(for: .touchUpInside)
        try await empty.waitFor { (try? self.header(empty).subscribeButton.configuration?.title) == "Following" }
        try await empty.settle()
        #expect(emptyToasts.isEmpty)
    }

    @Test("subscribe() reports an inbox insert only once; the repeat finds the episode already there")
    func subscribeReportsInsert() async throws {
        let host = try await ChannelHost.make(count: 2)
        defer { host.close() }
        let model = ChannelSessionStore.shared.entry(context: host.context, rssFeedURL: host.rssFeedURL).model
        _ = await model.subscribe()
        let again = await model.subscribe()
        #expect(again == false)
    }

    @Test("Primary button says Play latest without progress on the newest episode")
    func primaryPlayLatest() async throws {
        let host = try await ChannelHost.make(count: 3)
        defer { host.close() }
        let button = try header(host).latestButton
        #expect(button.configuration?.title == "Play latest")
        #expect(button.accessibilityLabel == "Play latest episode")
        #expect(button.accessibilityIdentifier == "channel-play")
    }

    @Test("Primary button says Resume when the newest episode is in progress, and updates live")
    func primaryResume() async throws {
        let host = try await ChannelHost.make(count: 3, seed: { context, episodes in
            var played = ChannelPlaylistLogic.playlistRow(
                from: episodes[0], playlistId: ChannelPlaylistLogic.defaultPlaylistID
            )
            played.playedDuration = 900_000
            try await context.database.playlistRepository().insertOrUpdateByIndex(
                played, playlistId: ChannelPlaylistLogic.defaultPlaylistID, index: 0
            )
        })
        defer { host.close() }
        try await host.waitFor { (try? self.header(host).latestButton.configuration?.title) == "Resume" }
        let button = try header(host).latestButton
        #expect(button.configuration?.title == "Resume")
        #expect(button.accessibilityLabel == "Resume latest episode")
        #expect(button.accessibilityIdentifier == "channel-play")

        // Progress on an older episode does not make the primary button resume.
        let other = try await ChannelHost.make(count: 3, seed: { context, episodes in
            var played = ChannelPlaylistLogic.playlistRow(
                from: episodes[1], playlistId: ChannelPlaylistLogic.defaultPlaylistID
            )
            played.playedDuration = 900_000
            try await context.database.playlistRepository().insertOrUpdateByIndex(
                played, playlistId: ChannelPlaylistLogic.defaultPlaylistID, index: 0
            )
        })
        defer { other.close() }
        try await other.settle()
        #expect(try header(other).latestButton.configuration?.title == "Play latest")
    }
}
