import Foundation
import Testing
import UIKit
import AnycastKit
@testable import Anycast

@Suite(.serialized)
@MainActor
struct ShareDeepLinkRouterTests {

    private let router = URLRouter(bundleIdentifier: "com.kindjeff.anycast")

    private func url(_ string: String) -> URL {
        URL(string: string) ?? URL(fileURLWithPath: "/")
    }

    private let rss = "https%3A%2F%2Ffeeds.example.test%2Fshow.xml"
    private let enclosure = "https%3A%2F%2Fcdn.example.test%2Fep1.mp3"

    @Test("Custom-scheme and website channel/player links classify with validated parameters")
    func validShareLinks() {
        #expect(router.classify(url("anycast://channel?rssfeedurl=\(rss)")) ==
            .channel(rssFeedURL: "https://feeds.example.test/show.xml"))
        #expect(router.classify(url("anycast://player?rssfeedurl=\(rss)&enclosureurl=\(enclosure)&t=125")) ==
            .player(
                rssFeedURL: "https://feeds.example.test/show.xml",
                enclosureURL: "https://cdn.example.test/ep1.mp3",
                startSeconds: 125
            ))
        #expect(router.classify(url("https://anycast.website/channel?rssfeedurl=\(rss)")) ==
            .channel(rssFeedURL: "https://feeds.example.test/show.xml"))
        #expect(router.classify(url("https://anycast.website/player?rssfeedurl=\(rss)&enclosureurl=\(enclosure)&t=0")) ==
            .player(
                rssFeedURL: "https://feeds.example.test/show.xml",
                enclosureURL: "https://cdn.example.test/ep1.mp3",
                startSeconds: 0
            ))
        #expect(router.classify(url("https://anycast-share.com/AbC_12-xyz")) ==
            .shortLink(key: "AbC_12-xyz"))
        #expect(router.classify(url("https://ANYCAST-SHARE.COM/abc")) == .shortLink(key: "abc"))
    }

    @Test("Optional start seconds clamp to 86,400 and invalid values are ignored")
    func startSeconds() {
        #expect(URLRouter.parseStartSeconds("999999999") == 86_400)
        #expect(URLRouter.parseStartSeconds("86400") == 86_400)
        #expect(URLRouter.parseStartSeconds(" 42 ") == 42)
        #expect(URLRouter.parseStartSeconds("-1") == nil)
        #expect(URLRouter.parseStartSeconds("abc") == nil)
        #expect(URLRouter.parseStartSeconds("1.5") == nil)
        #expect(URLRouter.parseStartSeconds(nil) == nil)

        let clamped = router.classify(url("anycast://player?rssfeedurl=\(rss)&enclosureurl=\(enclosure)&t=999999"))
        #expect(clamped == .player(
            rssFeedURL: "https://feeds.example.test/show.xml",
            enclosureURL: "https://cdn.example.test/ep1.mp3",
            startSeconds: 86_400
        ))
        let invalid = router.classify(url("anycast://player?rssfeedurl=\(rss)&enclosureurl=\(enclosure)&t=-4"))
        #expect(invalid == .player(
            rssFeedURL: "https://feeds.example.test/show.xml",
            enclosureURL: "https://cdn.example.test/ep1.mp3",
            startSeconds: nil
        ))
    }

    @Test("Private, credentialed, non-http(s), and malformed share links are rejected")
    func invalidShareLinks() {
        let invalid = [
            "anycast://channel",
            "anycast://channel?rssfeedurl=http%3A%2F%2Flocalhost%2Ffeed.xml",
            "anycast://channel?rssfeedurl=http%3A%2F%2F127.0.0.1%2Ffeed.xml",
            "anycast://channel?rssfeedurl=http%3A%2F%2F192.168.1.10%2Ffeed.xml",
            "anycast://channel?rssfeedurl=https%3A%2F%2Fuser%3Apass%40feeds.example.test%2Fshow.xml",
            "anycast://channel?rssfeedurl=ftp%3A%2F%2Ffeeds.example.test%2Fshow.xml",
            "anycast://channel?rssfeedurl=not-a-url",
            "anycast://player?rssfeedurl=\(rss)",
            "anycast://player?rssfeedurl=\(rss)&enclosureurl=http%3A%2F%2Flocalhost%2Fep.mp3",
            "anycast://player?rssfeedurl=\(rss)&enclosureurl=https%3A%2F%2Fuser%3Apass%40cdn.example.test%2Fep.mp3",
            "http://anycast.website/channel?rssfeedurl=\(rss)",
            "https://evil.example/channel?rssfeedurl=\(rss)",
            "https://user:pass@anycast.website/channel?rssfeedurl=\(rss)",
            "https://anycast.website/other?rssfeedurl=\(rss)",
            "https://anycast-share.com/",
            "https://anycast-share.com/a/b",
            "https://anycast-share.com/\(String(repeating: "a", count: 129))",
            "https://anycast-share.com/abc%2Fdef",
            "anycast://other?rssfeedurl=\(rss)",
            "mailto:support@example.com",
        ]
        for string in invalid {
            #expect(router.classify(url(string)) == .unhandled, "\(string)")
        }
    }

    @Test("Redirect targets accept only validated website channel/player links")
    func redirectValidation() {
        #expect(router.validatedShareRedirect(url("https://anycast.website/channel?rssfeedurl=\(rss)")) ==
            .channel(rssFeedURL: "https://feeds.example.test/show.xml"))
        #expect(router.validatedShareRedirect(url("https://anycast.website/player?rssfeedurl=\(rss)&enclosureurl=\(enclosure)")) ==
            .player(
                rssFeedURL: "https://feeds.example.test/show.xml",
                enclosureURL: "https://cdn.example.test/ep1.mp3",
                startSeconds: nil
            ))
        #expect(router.validatedShareRedirect(url("https://evil.example/channel?rssfeedurl=\(rss)")) == nil)
        #expect(router.validatedShareRedirect(url("http://anycast.website/channel?rssfeedurl=\(rss)")) == nil)
        #expect(router.validatedShareRedirect(url("https://anycast-share.com/another")) == nil)
        #expect(router.validatedShareRedirect(url("https://anycast.website/channel?rssfeedurl=http%3A%2F%2Flocalhost")) == nil)
        // Never blindly delegate to `classify`: custom schemes, credentials,
        // and non-standard ports are all rejected for redirect targets.
        #expect(router.validatedShareRedirect(url("anycast://channel?rssfeedurl=\(rss)")) == nil)
        #expect(router.validatedShareRedirect(url("anycast://player?rssfeedurl=\(rss)&enclosureurl=\(enclosure)")) == nil)
        #expect(router.validatedShareRedirect(url("https://user:pass@anycast.website/channel?rssfeedurl=\(rss)")) == nil)
        #expect(router.validatedShareRedirect(url("https://anycast.website:8443/channel?rssfeedurl=\(rss)")) == nil)
        #expect(router.validatedShareRedirect(url("https://anycast.website:8443/player?rssfeedurl=\(rss)&enclosureurl=\(enclosure)")) == nil)
        #expect(router.validatedShareRedirect(url("https://anycast.website:443/channel?rssfeedurl=\(rss)")) ==
            .channel(rssFeedURL: "https://feeds.example.test/show.xml"))
        // Exact host and percent-encoded path comparison: trailing-dot hosts
        // and percent-encoded paths must not validate as redirect targets.
        #expect(router.validatedShareRedirect(url("https://anycast.website./channel?rssfeedurl=\(rss)")) == nil)
        #expect(router.validatedShareRedirect(url("https://anycast.website./player?rssfeedurl=\(rss)&enclosureurl=\(enclosure)")) == nil)
        #expect(router.validatedShareRedirect(url("https://anycast.website/%63hannel?rssfeedurl=\(rss)")) == nil)
        #expect(router.validatedShareRedirect(url("https://anycast.website/%70layer?rssfeedurl=\(rss)&enclosureurl=\(enclosure)")) == nil)
        // Classification itself also ignores non-standard ports.
        #expect(router.classify(url("https://anycast.website:8443/channel?rssfeedurl=\(rss)")) == .unhandled)
        #expect(router.classify(url("https://anycast-share.com:8443/key123")) == .unhandled)
    }

    @Test("Form-encoded share query values decode + as space and %2B as literal +")
    func formEncodedQueryDecoding() {
        let feed = "https://feeds.example.test/my show+plus.xml"
        let shareURL = ShareURL.channel(rssFeedURL: feed)
        #expect(router.classify(url(shareURL)) == .channel(rssFeedURL: feed))
        let player = ShareURL.player(rssFeedURL: feed, enclosureURL: "https://cdn.example.test/ep +1.mp3")
        #expect(router.classify(url(player)) == .player(
            rssFeedURL: feed,
            enclosureURL: "https://cdn.example.test/ep +1.mp3",
            startSeconds: nil
        ))
        // Explicitly distinguish `+` (space) from `%2B` (literal plus).
        #expect(router.classify(url("anycast://channel?rssfeedurl=https%3A%2F%2Ffeeds.example.test%2Fa+b.xml")) ==
            .channel(rssFeedURL: "https://feeds.example.test/a b.xml"))
        #expect(router.classify(url("anycast://channel?rssfeedurl=https%3A%2F%2Ffeeds.example.test%2Fa%2Bb.xml")) ==
            .channel(rssFeedURL: "https://feeds.example.test/a+b.xml"))
        #expect(router.classify(url("anycast://player?rssfeedurl=https%3A%2F%2Ffeeds.example.test%2Fa+b.xml&enclosureurl=https%3A%2F%2Fcdn.example.test%2Fep%2B1.mp3")) ==
            .player(
                rssFeedURL: "https://feeds.example.test/a b.xml",
                enclosureURL: "https://cdn.example.test/ep+1.mp3",
                startSeconds: nil
            ))
    }
}

@Suite(.serialized)
@MainActor
struct ShareDeepLinkRootTests {

    private struct Recorder {
        var destinations: [URLRouter.Destination] = []
    }

    private func waitUntil(
        timeout: TimeInterval = 2,
        _ condition: @MainActor () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private let rss = "https%3A%2F%2Ffeeds.example.test%2Fshow.xml"
    private let enclosure = "https%3A%2F%2Fcdn.example.test%2Fep1.mp3"

    @Test("Cold-start links keep only the latest share deep link until install")
    func coldStartQueueing() async throws {
        let box = try await FeedPoolTestSupport.makeContext(signedIn: false)
        defer { box.close() }
        FeedPoolWire.reset { _ in .text(404, "missing") }

        let resolvedURLs = FeedPoolLocked<[URL]>([])
        let target = URL(string: "https://anycast.website/channel?rssfeedurl=\(rss)")!
        let root = RootViewController(shortLinkResolver: { url in
            resolvedURLs.update { $0 + [url] }
            return target
        })
        var recorded: [URLRouter.Destination] = []
        root.deepLinkHandler = { (destination: URLRouter.Destination, _: UIContext) in
            recorded.append(destination)
        }

        root.handleOpenURL(URL(string: "anycast://channel?rssfeedurl=\(rss)")!)
        root.handleOpenURL(URL(string: "anycast://player?rssfeedurl=\(rss)&enclosureurl=\(enclosure)&t=30")!)
        root.handleOpenURL(URL(string: "https://anycast-share.com/key123")!)
        root.handleOpenURL(URL(string: "https://anycast.website/player")!)

        #expect(recorded.isEmpty)
        #expect(resolvedURLs.get().isEmpty)

        root.install(box.context)
        await waitUntil { recorded.count == 1 }
        try? await Task.sleep(for: .milliseconds(80))
        #expect(recorded == [.channel(rssFeedURL: "https://feeds.example.test/show.xml")])
        #expect(resolvedURLs.get() == [URL(string: "https://anycast-share.com/key123")!])
        root.viewIfLoaded?.window?.isHidden = true
    }

    @Test("Cold-start direct links replace earlier queued share intents")
    func coldStartLatestDirectShareLink() async throws {
        let box = try await FeedPoolTestSupport.makeContext(signedIn: false)
        defer { box.close() }
        FeedPoolWire.reset { _ in .text(404, "missing") }

        let root = RootViewController(shortLinkResolver: { _ in nil })
        var recorded: [URLRouter.Destination] = []
        root.deepLinkHandler = { (destination: URLRouter.Destination, _: UIContext) in
            recorded.append(destination)
        }
        root.handleOpenURL(URL(string: "anycast://channel?rssfeedurl=\(rss)")!)
        root.handleOpenURL(URL(string: "anycast://player?rssfeedurl=\(rss)&enclosureurl=\(enclosure)&t=30")!)
        root.install(box.context)
        #expect(recorded == [
            .player(
                rssFeedURL: "https://feeds.example.test/show.xml",
                enclosureURL: "https://cdn.example.test/ep1.mp3",
                startSeconds: 30
            ),
        ])
        root.viewIfLoaded?.window?.isHidden = true
    }

    @Test("A slower superseded short-link resolution never dispatches after a newer share link")
    func competingShortLinkIntents() async throws {
        let box = try await FeedPoolTestSupport.makeContext(signedIn: false)
        defer { box.close() }
        FeedPoolWire.reset { _ in .text(404, "missing") }

        let targetA = URL(string: "https://anycast.website/channel?rssfeedurl=https%3A%2F%2Ffeeds.example.test%2Fa.xml")!
        let targetB = URL(string: "https://anycast.website/channel?rssfeedurl=https%3A%2F%2Ffeeds.example.test%2Fb.xml")!
        let slowContinuation = FeedPoolLocked<CheckedContinuation<URL?, Never>?>(nil)
        let root = RootViewController(shortLinkResolver: { url in
            if url.lastPathComponent == "slow" {
                return await withCheckedContinuation { continuation in
                    slowContinuation.update { _ in continuation }
                }
            }
            return targetB
        })
        var recorded: [URLRouter.Destination] = []
        root.deepLinkHandler = { (destination: URLRouter.Destination, _: UIContext) in
            recorded.append(destination)
        }
        root.loadViewIfNeeded()
        root.install(box.context)

        root.handleOpenURL(URL(string: "https://anycast-share.com/slow")!)
        await waitUntil { slowContinuation.get() != nil }
        root.handleOpenURL(URL(string: "https://anycast-share.com/fast")!)
        await waitUntil { recorded.count == 1 }
        #expect(recorded == [.channel(rssFeedURL: "https://feeds.example.test/b.xml")])

        let continuation = slowContinuation.get()
        continuation?.resume(returning: targetA)
        try? await Task.sleep(for: .milliseconds(120))
        #expect(recorded.count == 1, "superseded slow resolution must not present")
        #expect(recorded == [.channel(rssFeedURL: "https://feeds.example.test/b.xml")])
        root.viewIfLoaded?.window?.isHidden = true
    }

    @Test("Warm routing dispatches valid links and rejects unsafe short-link targets")
    func warmRoutingAndShortLinkValidation() async throws {
        let box = try await FeedPoolTestSupport.makeContext(signedIn: false)
        defer { box.close() }
        FeedPoolWire.reset { _ in .text(404, "missing") }

        let targets: [String: URL?] = [
            "good": URL(string: "https://anycast.website/channel?rssfeedurl=\(rss)"),
            "goodPlayer": URL(string: "https://anycast.website/player?rssfeedurl=\(rss)&enclosureurl=\(enclosure)&t=42"),
            "offOrigin": URL(string: "https://evil.example/channel?rssfeedurl=\(rss)"),
            "otherShort": URL(string: "https://anycast-share.com/another"),
            "http": URL(string: "http://anycast.website/channel?rssfeedurl=\(rss)"),
            "badFeed": URL(string: "https://anycast.website/channel?rssfeedurl=http%3A%2F%2Flocalhost%2Ffeed"),
            "none": nil,
        ]
        let root = RootViewController(shortLinkResolver: { url in
            targets[url.lastPathComponent] ?? nil
        })
        var recorded: [URLRouter.Destination] = []
        root.deepLinkHandler = { (destination: URLRouter.Destination, _: UIContext) in
            recorded.append(destination)
        }
        root.loadViewIfNeeded()
        root.install(box.context)

        root.handleOpenURL(URL(string: "anycast://channel?rssfeedurl=\(rss)")!)
        root.handleOpenURL(URL(string: "https://anycast.website/player?rssfeedurl=\(rss)&enclosureurl=\(enclosure)&t=7")!)
        root.handleOpenURL(URL(string: "https://anycast.website/channel?rssfeedurl=http%3A%2F%2F127.0.0.1%2Ffeed")!)
        #expect(recorded == [
            .channel(rssFeedURL: "https://feeds.example.test/show.xml"),
            .player(
                rssFeedURL: "https://feeds.example.test/show.xml",
                enclosureURL: "https://cdn.example.test/ep1.mp3",
                startSeconds: 7
            ),
        ])

        root.handleOpenURL(URL(string: "https://anycast-share.com/good")!)
        await waitUntil { recorded.count == 3 }
        #expect(recorded.last == .channel(rssFeedURL: "https://feeds.example.test/show.xml"))
        root.handleOpenURL(URL(string: "https://anycast-share.com/goodPlayer")!)
        await waitUntil { recorded.count == 4 }
        #expect(recorded.last == .player(
            rssFeedURL: "https://feeds.example.test/show.xml",
            enclosureURL: "https://cdn.example.test/ep1.mp3",
            startSeconds: 42
        ))
        for key in ["offOrigin", "otherShort", "http", "badFeed", "none"] {
            root.handleOpenURL(URL(string: "https://anycast-share.com/\(key)")!)
        }
        try? await Task.sleep(for: .milliseconds(150))
        #expect(recorded.count == 4)
        root.viewIfLoaded?.window?.isHidden = true
    }

    @Test("Replacing a share chain dismisses prior channel and its presented player atomically")
    func replacingShareChainDismissesPriorChannelAndPlayer() async throws {
        let box = try await FeedPoolTestSupport.makeContext(signedIn: false)
        defer { box.close() }
        defer { FeedPoolWire.reset { _ in .text(404, "missing") } }
        FeedPoolWire.reset { _ in .text(404, "missing") }

        let root = RootViewController(shortLinkResolver: { _ in nil })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.rootViewController = root
        window.makeKeyAndVisible()
        root.loadViewIfNeeded()
        root.install(box.context)
        defer { window.isHidden = true }

        let playerA = URL(string: "anycast://player?rssfeedurl=\(rss)&enclosureurl=https%3A%2F%2Fcdn.example.test%2Fa.mp3&t=30")!
        root.handleOpenURL(playerA)
        await waitUntil(timeout: 5) {
            guard let presented = root.presentedViewController as? ChannelViewController else { return false }
            return !presented.isBeingPresented
        }
        var oldChannel: ChannelViewController? = try #require(
            root.presentedViewController as? ChannelViewController
        )
        oldChannel?.prefetchesShortShareURL = false
        oldChannel?.opensPlayerPageForDeepLink = false
        oldChannel?.loadViewIfNeeded()
        let oldChannelID = ObjectIdentifier(oldChannel!)

        var playerModal: UIViewController? = UIViewController()
        playerModal?.view.backgroundColor = .black
        playerModal?.modalPresentationStyle = .pageSheet
        oldChannel?.present(playerModal!, animated: false)
        await waitUntil(timeout: 5) {
            guard let channel = oldChannel, let modal = playerModal else { return false }
            return channel.presentedViewController === modal && !modal.isBeingPresented
        }
        if let channel = oldChannel, let modal = playerModal {
            #expect(channel.presentedViewController === modal)
        }

        weak var weakOldChannel: ChannelViewController? = oldChannel
        weak var weakPlayerModal: UIViewController? = playerModal
        oldChannel = nil
        playerModal = nil

        let playerB = URL(string: "anycast://player?rssfeedurl=\(rss)&enclosureurl=https%3A%2F%2Fcdn.example.test%2Fb.mp3&t=10")!
        root.handleOpenURL(playerB)
        await waitUntil(timeout: 5) {
            guard let presented = root.presentedViewController as? ChannelViewController else { return false }
            return ObjectIdentifier(presented) != oldChannelID &&
                presented.presentingViewController === root &&
                !presented.isBeingPresented
        }
        var newChannel: ChannelViewController? = try #require(
            root.presentedViewController as? ChannelViewController
        )
        #expect(ObjectIdentifier(newChannel!) != oldChannelID)
        #expect(newChannel?.presentingViewController === root)

        newChannel?.dismiss(animated: false)
        newChannel = nil
        await waitUntil(timeout: 5) {
            root.presentedViewController == nil &&
                weakOldChannel == nil &&
                weakPlayerModal == nil
        }
        #expect(root.presentedViewController == nil)
        #expect(weakOldChannel == nil, "prior share channel must be dismissed with its chain")
        #expect(weakPlayerModal == nil, "player modal above the prior channel must be dismissed too")
    }

    @Test("Late transition callback after prior dismissal preserves unrelated sheet and presents B cleanly")
    func lateTransitionCompletionPreservesUnrelatedSheet() async throws {
        let box = try await FeedPoolTestSupport.makeContext(signedIn: false)
        defer { box.close() }
        defer { FeedPoolWire.reset { _ in .text(404, "missing") } }
        FeedPoolWire.reset { _ in .text(404, "missing") }

        let root = RootViewController(shortLinkResolver: { _ in nil })
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.rootViewController = root
        window.makeKeyAndVisible()
        root.loadViewIfNeeded()
        root.install(box.context)
        defer { window.isHidden = true }

        let playerA = URL(string: "anycast://player?rssfeedurl=\(rss)&enclosureurl=https%3A%2F%2Fcdn.example.test%2Fa.mp3&t=30")!
        root.handleOpenURL(playerA)
        await waitUntil(timeout: 5) {
            guard let presented = root.presentedViewController as? ChannelViewController else { return false }
            return !presented.isBeingPresented
        }
        var prior: ChannelViewController? = try #require(
            root.presentedViewController as? ChannelViewController
        )
        prior?.prefetchesShortShareURL = false
        prior?.opensPlayerPageForDeepLink = false
        let priorID = ObjectIdentifier(prior!)
        weak var weakPrior: ChannelViewController? = prior
        prior = nil

        // Delay the dismissal callback to simulate an in-flight transition
        // whose completion arrives after the prior sheet is already gone.
        var delayedCompletion: (() -> Void)?
        root.scheduleTransitionWait = { completion in
            delayedCompletion = completion
            return true
        }
        let playerB = URL(string: "anycast://player?rssfeedurl=\(rss)&enclosureurl=https%3A%2F%2Fcdn.example.test%2Fb.mp3&t=10")!
        root.handleOpenURL(playerB)
        #expect(delayedCompletion != nil)

        // The prior sheet is dismissed independently, and an unrelated sheet
        // S is presented by root before the transition callback fires.
        root.presentedViewController?.dismiss(animated: false)
        await waitUntil(timeout: 5) { root.presentedViewController == nil }
        let unrelatedSheet = UIViewController()
        unrelatedSheet.view.backgroundColor = .systemBackground
        unrelatedSheet.modalPresentationStyle = .pageSheet
        root.present(unrelatedSheet, animated: false)
        await waitUntil(timeout: 5) {
            root.presentedViewController === unrelatedSheet && !unrelatedSheet.isBeingPresented
        }
        #expect(root.presentedViewController === unrelatedSheet)

        // Now the stale transition callback fires: it must not dismiss S;
        // B should present from S cleanly.
        delayedCompletion?()
        delayedCompletion = nil
        await waitUntil(timeout: 5) {
            guard let top = root.topMostPresented() as? ChannelViewController else { return false }
            return ObjectIdentifier(top) != priorID &&
                top.presentingViewController === unrelatedSheet &&
                !top.isBeingPresented
        }
        let newChannel = try #require(
            root.topMostPresented() as? ChannelViewController
        )
        #expect(ObjectIdentifier(newChannel) != priorID)
        #expect(root.presentedViewController === unrelatedSheet, "unrelated sheet must remain presented")
        #expect(newChannel.presentingViewController === unrelatedSheet)

        newChannel.dismiss(animated: false)
        await waitUntil(timeout: 5) { unrelatedSheet.presentedViewController == nil }
        #expect(root.presentedViewController === unrelatedSheet)
        root.dismiss(animated: false)
        await waitUntil(timeout: 5) { root.presentedViewController == nil }
        #expect(weakPrior == nil, "prior share channel must remain gone")
    }
}

@Suite(.serialized)
@MainActor
struct ShareDeepLinkSearchTests {

    @Test("Pasted website share links yield their embedded public feed URL")
    func feedAddressExtraction() {
        let rss = "https://feeds.example.test/show.xml"
        let encoded = "https%3A%2F%2Ffeeds.example.test%2Fshow.xml"
        let enclosure = "https%3A%2F%2Fcdn.example.test%2Fep1.mp3"
        #expect(FeedAddress.parse("https://anycast.website/channel?rssfeedurl=\(encoded)") == rss)
        #expect(FeedAddress.parse("  https://anycast.website/player?rssfeedurl=\(encoded)&enclosureurl=\(enclosure)&t=12  ") == rss)
        #expect(FeedAddress.parse("https://ANYCAST.WEBSITE/channel?rssfeedurl=\(encoded)") == rss)
        let invalidShares = [
            "https://anycast.website/channel?rssfeedurl=http%3A%2F%2Flocalhost%2Ffeed",
            "https://anycast.website/channel",
            "https://anycast.website/player?rssfeedurl=http%3A%2F%2F192.168.1.10%2Ffeed.xml",
            "https://anycast.website/channel?rssfeedurl=https%3A%2F%2Fuser%3Apass%40feeds.example.test%2Fshow.xml",
            "https://user:pass@anycast.website/channel?rssfeedurl=\(encoded)",
        ]
        for invalidShare in invalidShares {
            #expect(FeedAddress.parse(invalidShare) == invalidShare, "invalid share links remain a feed-address input")
            #expect(FeedAddress.parseResult(invalidShare) == .invalidShare(invalidShare))
        }
        #expect(FeedAddress.parse("https://anycast.website/player?rssfeedurl=\(encoded)") == rss)
        #expect(FeedAddress.parse("https://anycast.website/player?rssfeedurl=\(encoded)&enclosureurl=http%3A%2F%2F127.0.0.1%2Fep.mp3") == rss)
        #expect(FeedAddress.parse("https://anycast-share.com/abc123") == "https://anycast-share.com/abc123")
        #expect(FeedAddress.kind(of: "https://anycast-share.com/abc123") == .rssOrOther)
        #expect(FeedAddress.host(of: "https://anycast.website/channel?rssfeedurl=\(encoded)") == "anycast.website")
    }

    @Test("Website and short-link hosts are never accepted as direct RSS feed URLs")
    func directoryHosts() {
        #expect(DiscoveryFeedURLPolicy.isDirectoryHost("anycast.website"))
        #expect(DiscoveryFeedURLPolicy.isDirectoryHost("anycast-share.com"))
        #expect(DiscoveryFeedURLPolicy.isDirectoryHost("www.anycast.website"))
        #expect(DiscoveryFeedURLPolicy.isDirectoryHost("app.anycast-share.com"))
        #expect(DiscoveryFeedURLPolicy.validatedFeedURL("https://anycast.website/channel?rssfeedurl=https%3A%2F%2Ffeeds.example.test%2Fshow.xml") == nil)
        #expect(DiscoveryFeedURLPolicy.validatedFeedURL("https://anycast-share.com/abc") == nil)
        #expect(DiscoveryFeedURLPolicy.validatedFeedURL("https://feeds.example.test/show.xml") == "https://feeds.example.test/show.xml")
    }

    @Test("Restricted search address shows the neutral host-restriction copy")
    func restrictedAddressCopy() async {
        let page = SearchFeedAddressViewController(
            context: nil,
            followed: { [] },
            subscribe: { _ in true },
            resolve: { _, _ in nil },
            fetchOutcome: { _ in RSSFetchOutcome.accessRestricted }
        )
        page.loadViewIfNeeded()
        page.load(address: "https://feeds.example.test/show.xml")
        for _ in 0..<100 where page.phase == .loading {
            try? await Task.sleep(for: .milliseconds(20))
        }
        #expect(page.phase == .accessRestricted)
        let label = Self.label("search-feed-message", in: page.view)
        #expect(label?.text == "This podcast's host restricts external apps from loading its feed.")
        #expect(label?.isHidden == false)
    }

    @Test("Invalid pasted share URLs show the invalid-link state with zero network or recent writes")
    func invalidPastedShareNeverSearches() async throws {
        let box = try await FeedPoolTestSupport.makeContext(signedIn: false)
        defer { box.close() }
        FeedPoolWire.reset { _ in
            Issue.record("invalid share address must not trigger any network request")
            return .text(500, "unexpected")
        }
        let fetchCalls = FeedPoolLocked(0)
        let addressPage = SearchFeedAddressViewController(
            context: box.context,
            followed: { [] },
            subscribe: { _ in true },
            resolve: { _, _ in nil },
            fetchOutcome: { _ in
                fetchCalls.update { $0 + 1 }
                return .success(PodcastImportData(
                    subscription: SubscriptionRow(rssFeedUrl: "https://feeds.example.test/show.xml"),
                    feedEpisodes: []
                ))
            }
        )
        let suiteName = "ShareDeepLinkSearchTests.invalid.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let recent = RecentSearchStore(defaults: defaults)
        let page = SearchPageViewController(
            context: box.context,
            recentStore: recent,
            loadCategories: { [] },
            feedAddressPage: addressPage
        )
        page.loadViewIfNeeded()

        let channelCalls = FeedPoolLocked(0)
        let episodeCalls = FeedPoolLocked(0)
        let invalid = "https://anycast.website/channel?rssfeedurl=http%3A%2F%2Flocalhost%2Ffeed"
        page.search(
            invalid,
            channels: { _ in
                channelCalls.update { $0 + 1 }
                return []
            },
            episodes: { _ in
                episodeCalls.update { $0 + 1 }
                return []
            }
        )
        try? await Task.sleep(for: .milliseconds(120))
        #expect(page.isShowingFeedAddress)
        #expect(!addressPage.view.isHidden)
        #expect(addressPage.phase == .invalidShare)
        #expect(addressPage.address == invalid)
        let label = Self.label("search-feed-message", in: addressPage.view)
        #expect(label?.text == SearchFeedAddressViewController.invalidShareText)
        #expect(channelCalls.get() == 0)
        #expect(episodeCalls.get() == 0)
        #expect(fetchCalls.get() == 0)
        #expect(recent.queries.isEmpty)
    }

    private static func label(_ identifier: String, in view: UIView) -> UILabel? {
        if let label = view as? UILabel, label.accessibilityIdentifier == identifier { return label }
        for subview in view.subviews {
            if let found = label(identifier, in: subview) { return found }
        }
        return nil
    }
}

@Suite(.serialized)
@MainActor
struct ShareDeepLinkRSSOutcomeTests {

    @Test("HTTP 403 and HTML block pages map to accessRestricted; ordinary failures stay failed")
    func accessRestrictedClassification() async {
        let fetcher = RSSFetcher(
            client: HTTPClient(protocolClasses: [FeedPoolWire.self]),
            userAgent: "test"
        )
        let cases: [(FeedPoolWire.Outcome, RSSFetchOutcome)] = [
            (.text(403, "Forbidden"), .accessRestricted),
            (.response(status: 451, body: Data("blocked".utf8)), .accessRestricted),
            (.response(status: 200, body: Data("<html><head><title>403 Forbidden</title></head><body>denied by IP ACL = not in whitelist</body></html>".utf8), headers: ["Content-Type": "text/html"]), .accessRestricted),
            (.text(404, "missing"), .failed),
            (.text(500, "boom"), .failed),
            (.response(status: 200, body: Data("<html><head><title>403 Forbidden</title></head></html>".utf8), headers: ["Content-Type": "text/html"]), .accessRestricted),
        ]
        for (outcome, expected) in cases {
            FeedPoolWire.reset { _ in outcome }
            let actual = await fetcher.fetchPodcastOutcome(url: "https://feeds.example.test/show.xml")
            #expect(actual == expected)
        }
        // A normal feed still succeeds.
        FeedPoolWire.reset { _ in
            .response(
                status: 200,
                body: FeedPoolTestSupport.rssXML(title: "Show", episodes: [("Ep", "https://cdn.example/ep.mp3")]),
                headers: ["Content-Type": "application/rss+xml"]
            )
        }
        let success = await fetcher.fetchPodcastOutcome(url: "https://feeds.example.test/show.xml")
        if case .success(let data) = success {
            #expect(data.subscription.title == "Show")
        } else {
            Issue.record("expected success, got \(success)")
        }
    }

    @Test("Mislabeled valid RSS XML succeeds even when its text looks like a 403 page")
    func mislabeledValidRSSXMLParsesFirst() async {
        let fetcher = RSSFetcher(
            client: HTTPClient(protocolClasses: [FeedPoolWire.self]),
            userAgent: "test"
        )
        let xml = FeedPoolTestSupport.rssXML(
            title: "403 Forbidden",
            episodes: [("Access denied episode", "https://cdn.example/ep.mp3")]
        )
        FeedPoolWire.reset { _ in
            .response(
                status: 200,
                body: xml,
                headers: ["Content-Type": "text/html"]
            )
        }
        let outcome = await fetcher.fetchPodcastOutcome(url: "https://feeds.example.test/show.xml")
        if case .success(let data) = outcome {
            #expect(data.subscription.title == "403 Forbidden")
            #expect(data.feedEpisodes.count == 1)
        } else {
            Issue.record("mislabeled valid RSS XML must parse, got \(outcome)")
        }
        // A real HTML block page with 403 markers still maps to restricted.
        FeedPoolWire.reset { _ in
            .response(
                status: 200,
                body: Data("<html><head><title>403 Forbidden</title></head><body>access denied</body></html>".utf8),
                headers: ["Content-Type": "text/html"]
            )
        }
        #expect(await fetcher.fetchPodcastOutcome(url: "https://feeds.example.test/show.xml") == .accessRestricted)
    }

    @Test("Blocked pool preview reports restricted access without any public RSS fallback")
    func blockedPreviewNeverFallsBackDirect() async throws {
        let box = try await FeedPoolTestSupport.makeContext(signedIn: false)
        defer { box.close() }
        defer { FeedPoolWire.reset { _ in .text(404, "missing") } }
        let url = FeedPoolTestSupport.rssURL

        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewAnswer(url: url, status: "blocked"),
                ]))
            }
            if record.path == "/show.xml" {
                Issue.record("blocked public preview must never fall back to direct RSS")
            }
            return .text(404, "missing")
        }
        let direct = RSSFetcher(
            client: HTTPClient(protocolClasses: [FeedPoolWire.self]),
            userAgent: "test"
        )
        let pool = FeedPoolFetcher(api: box.context.api, auth: box.context.auth, fallbackFetcher: direct)
        let outcome = await pool.fetchPodcastOutcome(url: url)
        #expect(outcome == .accessRestricted)
        let records = FeedPoolWire.records()
        #expect(records.map(\.path) == ["/api/v2/feeds/preview"])
        #expect(records.first?.token == nil)
        #expect(records.first?.headers["Authorization"] == nil)

        // A non-ok public answer without a restricted host fails without fetching RSS.
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewAnswer(url: url, status: "unreachable"),
                ]))
            }
            Issue.record("failed public preview must never fall back to direct RSS")
            return .text(404, "missing")
        }
        let failed = await pool.fetchPodcastOutcome(url: url)
        #expect(failed == .failed)
        #expect(FeedPoolWire.records().map(\.path) == ["/api/v2/feeds/preview"])
    }

    @Test("Channel shows restricted-host copy while preserving healthy alternatives")
    func channelRestrictedUX() async throws {
        let box = try await FeedPoolTestSupport.makeContext(signedIn: true)
        defer { box.close() }
        let altFeed = "https://alt.example/healthy.xml"
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewAnswer(url: FeedPoolTestSupport.rssURL, status: "blocked"),
                ]))
            }
            if record.path == "/api/v2/discovery/podcasts/alternatives" {
                let channels: [[String: Any]] = [[
                    "feed_url": altFeed,
                    "title": "Healthy Alt",
                    "description": "Alt description",
                    "image_url": "https://cdn.example/alt.jpg",
                    "link": "https://alt.example/",
                    "categories": ["Tech"],
                    "author": "Alt Author",
                    "apple_id": NSNull(),
                    "podcast_guid": NSNull(),
                    "episode_count": NSNull(),
                    "latest_episode_at": NSNull(),
                    "health": "healthy",
                ]]
                let body = try! JSONSerialization.data(withJSONObject: [
                    "status": "ok", "channels": channels, "next_cursor": NSNull(),
                ])
                return .response(body: body)
            }
            if record.path == "/show.xml" {
                Issue.record("blocked preview must not fetch public RSS directly")
            }
            return .text(404, "missing")
        }
        let controller = ChannelViewController(
            context: box.context,
            rssFeedURL: FeedPoolTestSupport.rssURL,
            seed: SubscriptionRow(
                rssFeedUrl: FeedPoolTestSupport.rssURL,
                title: "Restricted Show",
                author: "Host Author"
            )
        )
        controller.prefetchesShortShareURL = false
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.loadViewIfNeeded()

        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            let labels = Self.labels(in: controller.view)
            if labels.contains(ChannelStateCell.accessRestrictedMessage)
                && labels.contains("Other sources for this show") { break }
            try? await Task.sleep(for: .milliseconds(20))
        }
        let labels = Self.labels(in: controller.view)
        #expect(ChannelStateCell.accessRestrictedMessage ==
            "This podcast's host restricts external apps from loading its feed.")
        #expect(labels.contains(ChannelStateCell.accessRestrictedMessage))
        #expect(labels.contains("Healthy Alt"))
        #expect(Self.button("channel-retry", in: controller.view) != nil)
        #expect(FeedPoolWire.records().filter { !$0.path.hasPrefix("/api/v2/") }.isEmpty)
        window.isHidden = true
    }

    private static func labels(in view: UIView) -> [String] {
        var result: [String] = []
        if let label = view as? UILabel, let text = label.text { result.append(text) }
        for subview in view.subviews { result.append(contentsOf: labels(in: subview)) }
        return result
    }

    private static func button(_ identifier: String, in view: UIView) -> UIButton? {
        if let button = view as? UIButton, button.accessibilityIdentifier == identifier { return button }
        for subview in view.subviews {
            if let found = button(identifier, in: subview) { return found }
        }
        return nil
    }
}

@Suite(.serialized)
@MainActor
struct ShareDeepLinkChannelModelTests {

    private struct Harness {
        let database: AppDatabase
        let dbURL: URL
        let auth: AuthController
        let api: APIClient
        let rss: RSSFetcher
    }

    private func makeHarness(signedIn: Bool) async throws -> Harness {
        let (database, dbURL) = try await FeedPoolTestSupport.makeDatabase()
        let auth = AuthController()
        if signedIn { auth.setCurrentUID("uid-a") }
        let api = FeedPoolTestSupport.makeAPI(auth: auth)
        let rss = RSSFetcher(
            client: HTTPClient(protocolClasses: [FeedPoolWire.self]),
            userAgent: "test"
        )
        return Harness(database: database, dbURL: dbURL, auth: auth, api: api, rss: rss)
    }

    private func cleanup(_ harness: Harness) {
        try? harness.database.queue.close()
        try? FileManager.default.removeItem(at: harness.dbURL)
    }

    private func model(
        _ harness: Harness,
        signedIn: Bool,
        rssFeedURL: String = FeedPoolTestSupport.rssURL
    ) -> ChannelViewModel {
        ChannelViewModel(
            rssFeedURL: rssFeedURL,
            seed: SubscriptionRow(rssFeedUrl: rssFeedURL, title: "Show"),
            fetcher: harness.rss,
            subscriptions: harness.database.subscriptionRepository(),
            feeds: harness.database.feedRepository(),
            api: harness.api,
            auth: signedIn ? harness.auth : nil
        )
    }

    @Test("Player link resolves an episode from a paginated pool feed")
    func resolvesPaginatedEpisode() async throws {
        let harness = try await makeHarness(signedIn: true)
        defer { cleanup(harness) }
        let ep1 = "https://cdn.example/ep1.mp3"
        let ep2 = "https://cdn.example/ep2.mp3"
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(
                        url: FeedPoolTestSupport.rssURL,
                        newest: FeedPoolTestSupport.episode(
                            guid: "g1", enclosureUrl: ep1, title: "Ep 1"
                        ),
                        historyComplete: true
                    ),
                ]))
            }
            if record.path == "/api/v2/feeds/\(FeedPoolTestSupport.feedID)/episodes" {
                let cursor = record.queryItems.first { $0.name == "cursor" }?.value
                if cursor == nil {
                    return .response(body: FeedPoolTestSupport.episodesResponse(
                        [FeedPoolTestSupport.episode(guid: "g1", enclosureUrl: ep1, title: "Ep 1")],
                        nextCursor: "page-2",
                        historyComplete: true
                    ))
                }
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    [FeedPoolTestSupport.episode(guid: "g2", enclosureUrl: ep2, title: "Ep 2")],
                    nextCursor: nil,
                    historyComplete: true
                ))
            }
            return .text(404, "missing")
        }
        let model = model(harness, signedIn: true)
        await model.prepare()
        #expect(model.episodes.map(\.title) == ["Ep 1"])
        let found = await model.resolveEpisodeForDeepLink(enclosureURL: ep2)
        #expect(found?.title == "Ep 2")
        #expect(found?.enclosureUrl == ep2)
        #expect(!model.searchResultsActive, "search-only state is released after resolution")
        let missing = await model.resolveEpisodeForDeepLink(enclosureURL: "https://cdn.example/missing.mp3")
        #expect(missing == nil)
    }

    @Test("Signed-out player link resolves an episode through anonymous pool pages with no RSS")
    func signedOutPlayerResolvesAnonymousPool() async throws {
        let harness = try await makeHarness(signedIn: false)
        defer { cleanup(harness) }
        let ep1 = "https://cdn.example/ep1.mp3"
        let ep2 = "https://cdn.example/ep2.mp3"
        FeedPoolWire.reset { record in
            #expect(record.headers["Authorization"] == nil)
            #expect(record.token == nil)
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(
                        url: FeedPoolTestSupport.rssURL,
                        newest: FeedPoolTestSupport.episode(
                            guid: "g1", enclosureUrl: ep1, title: "Ep 1"
                        ),
                        historyComplete: true
                    ),
                ]))
            }
            if record.path == "/api/v2/feeds/\(FeedPoolTestSupport.feedID)/episodes" {
                let cursor = record.queryItems.first { $0.name == "cursor" }?.value
                if cursor == nil {
                    return .response(body: FeedPoolTestSupport.episodesResponse(
                        [FeedPoolTestSupport.episode(guid: "g1", enclosureUrl: ep1, title: "Ep 1")],
                        nextCursor: "page-2",
                        historyComplete: true
                    ))
                }
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    [FeedPoolTestSupport.episode(guid: "g2", enclosureUrl: ep2, title: "Ep 2")],
                    nextCursor: nil,
                    historyComplete: true
                ))
            }
            Issue.record("signed-out share player resolution must not fetch RSS: \(record.path)")
            return .text(404, "missing")
        }
        let model = model(harness, signedIn: false)
        await model.prepare()
        let found = await model.resolveEpisodeForDeepLink(enclosureURL: ep2)
        #expect(found?.title == "Ep 2")
        #expect(found?.enclosureUrl == ep2)
        let records = FeedPoolWire.records()
        #expect(records.allSatisfy {
            $0.path.hasPrefix("/api/v2/feeds/") && $0.token == nil && $0.headers["Authorization"] == nil
        })
        #expect(records.contains { $0.path == "/api/v2/feeds/\(FeedPoolTestSupport.feedID)/episodes" })
    }

    @Test("Player link resolves a local-boundary RSS episode and returns nil when missing")
    func resolvesDirectEpisode() async throws {
        let harness = try await makeHarness(signedIn: false)
        defer { cleanup(harness) }
        let localURL = "http://localhost:8080/show.xml"
        let ep2 = "https://cdn.example/ep2.mp3"
        FeedPoolWire.reset { record in
            if record.path == "/show.xml" {
                return .response(
                    status: 200,
                    body: FeedPoolTestSupport.rssXML(title: "Show", episodes: [
                        ("Ep 1", "https://cdn.example/ep1.mp3"),
                        ("Ep 2", ep2),
                    ]),
                    headers: ["Content-Type": "application/rss+xml"]
                )
            }
            return .text(404, "missing")
        }
        let model = model(harness, signedIn: false, rssFeedURL: localURL)
        await model.prepare()
        let found = await model.resolveEpisodeForDeepLink(enclosureURL: ep2)
        #expect(found?.title == "Ep 2")
        let missing = await model.resolveEpisodeForDeepLink(enclosureURL: "https://cdn.example/none.mp3")
        #expect(missing == nil)
        #expect(FeedPoolWire.apiRecords().isEmpty)
    }

    @Test("Cancelling a player-link resolution returns nil without poisoning the shared model")
    func cancelledResolutionLeavesModelLoaded() async throws {
        let harness = try await makeHarness(signedIn: false)
        defer { cleanup(harness) }
        let localURL = "http://localhost:8080/show.xml"
        let ep1 = "https://cdn.example/ep1.mp3"
        let gate = DispatchSemaphore(value: 0)
        FeedPoolWire.reset { record in
            if record.path == "/show.xml" {
                return .response(
                    status: 200,
                    body: FeedPoolTestSupport.rssXML(title: "Show", episodes: [("Ep 1", ep1)]),
                    headers: ["Content-Type": "application/rss+xml"]
                ).gated(gate)
            }
            return .text(404, "missing")
        }
        let model = model(harness, signedIn: false, rssFeedURL: localURL)
        let task = Task {
            await model.resolveEpisodeForDeepLink(enclosureURL: ep1)
        }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()
        gate.signal()
        let result = await task.value
        #expect(result == nil)
        #expect(!model.isLoading)
        #expect(model.episodes.map(\.title) == ["Ep 1"])
    }

    @Test("A blocked pool preview reports restricted access without any RSS fallback")
    func blockedPreviewReportsRestrictedWithoutDirect() async throws {
        let harness = try await makeHarness(signedIn: true)
        defer { cleanup(harness) }
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewAnswer(
                        url: FeedPoolTestSupport.rssURL, status: "blocked"
                    ),
                ]))
            }
            if record.path == "/api/v2/discovery/podcasts/alternatives" {
                return .text(404, "missing")
            }
            if record.path == "/show.xml" {
                return .text(404, "missing")
            }
            return .text(500, "unexpected")
        }
        let model = model(harness, signedIn: true)
        await model.prepare()
        await Self.waitUntil { !model.isLoading }
        #expect(model.fetchFailed)
        #expect(model.accessRestricted)
        #expect(model.episodes.isEmpty)
        #expect(FeedPoolWire.records().filter { !$0.path.hasPrefix("/api/v2/") }.isEmpty)
    }

    @Test("Cancelling before loadViewIfNeeded latches and prevents all fetches and playback mutations")
    func cancelledBeforeLoadDoesNothing() async throws {
        let box = try await FeedPoolTestSupport.makeContext(signedIn: false)
        defer { box.close() }
        defer { FeedPoolWire.reset { _ in .text(404, "missing") } }
        let requests = FeedPoolLocked<[String]>([])
        FeedPoolWire.reset { record in
            requests.update { $0 + [record.path] }
            return .text(404, "missing")
        }
        let ep1 = "https://cdn.example/ep1.mp3"
        let controller = ChannelViewController(
            context: box.context,
            rssFeedURL: FeedPoolTestSupport.rssURL,
            seed: SubscriptionRow(rssFeedUrl: FeedPoolTestSupport.rssURL, title: "Show"),
            autoPlayEnclosureURL: ep1,
            startSeconds: 30
        )
        controller.opensPlayerPageForDeepLink = false
        controller.prefetchesShortShareURL = false
        // Cancel before the view (and its channel/deep-link work) loads.
        controller.cancelDeepLinkLookup()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.loadViewIfNeeded()
        try? await Task.sleep(for: .milliseconds(200))
        #expect(requests.get().isEmpty, "pre-load cancellation must prevent every feed request")
        #expect(box.context.playback.currentEpisode == nil)
        let stored = try? await box.context.database.playlistRepository().episode(byEnclosureURL: ep1)
        #expect(stored == nil, "pre-load cancellation must not mutate the playlist")
        window.isHidden = true
    }

    @Test("Cancelling a share controller's in-flight deep link prevents playback")
    func cancelledControllerDeepLinkDoesNotPlay() async throws {
        let box = try await FeedPoolTestSupport.makeContext(signedIn: false)
        defer { box.close() }
        defer { FeedPoolWire.reset { _ in .text(404, "missing") } }
        let localURL = "http://localhost:8080/show.xml"
        let ep1 = "https://cdn.example/ep1.mp3"
        let gate = DispatchSemaphore(value: 0)
        let requested = FeedPoolLocked(false)
        FeedPoolWire.reset { record in
            if record.path == "/show.xml" {
                requested.update { _ in true }
                return .response(
                    status: 200,
                    body: FeedPoolTestSupport.rssXML(title: "Show", episodes: [("Ep 1", ep1)]),
                    headers: ["Content-Type": "application/rss+xml"]
                ).gated(gate)
            }
            return .text(404, "missing")
        }
        let controller = ChannelViewController(
            context: box.context,
            rssFeedURL: localURL,
            seed: SubscriptionRow(rssFeedUrl: localURL, title: "Show"),
            autoPlayEnclosureURL: ep1,
            startSeconds: 30
        )
        controller.opensPlayerPageForDeepLink = false
        controller.prefetchesShortShareURL = false
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 393, height: 852))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.loadViewIfNeeded()
        let deadline = Date().addingTimeInterval(2)
        while !requested.get() && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(requested.get())
        controller.cancelDeepLinkLookup()
        gate.signal()
        try? await Task.sleep(for: .milliseconds(120))
        #expect(box.context.playback.currentEpisode == nil)
        #expect(controller.presentedViewController == nil)
        window.isHidden = true
    }

    @Test("A newer episode lookup supersedes slower paging and releases search state")
    func newerLookupSupersedesSlowPaging() async throws {
        let harness = try await makeHarness(signedIn: true)
        defer { cleanup(harness) }
        let ep1 = "https://cdn.example/ep1.mp3"
        let ep2 = "https://cdn.example/ep2.mp3"
        let gate = DispatchSemaphore(value: 0)
        let page2Requested = FeedPoolLocked(false)
        FeedPoolWire.reset { record in
            if record.path == "/api/v2/feeds/preview" {
                return .response(body: FeedPoolTestSupport.previewResponse([
                    FeedPoolTestSupport.previewOK(
                        url: FeedPoolTestSupport.rssURL,
                        newest: FeedPoolTestSupport.episode(
                            guid: "g1", enclosureUrl: ep1, title: "Ep 1"
                        ),
                        historyComplete: true
                    ),
                ]))
            }
            if record.path == "/api/v2/feeds/\(FeedPoolTestSupport.feedID)/episodes" {
                let cursor = record.queryItems.first { $0.name == "cursor" }?.value
                if cursor == nil {
                    return .response(body: FeedPoolTestSupport.episodesResponse(
                        [FeedPoolTestSupport.episode(guid: "g1", enclosureUrl: ep1, title: "Ep 1")],
                        nextCursor: "page-2",
                        historyComplete: true
                    ))
                }
                page2Requested.update { _ in true }
                return .response(body: FeedPoolTestSupport.episodesResponse(
                    [FeedPoolTestSupport.episode(guid: "g2", enclosureUrl: ep2, title: "Ep 2")],
                    nextCursor: nil,
                    historyComplete: true
                )).gated(gate)
            }
            return .text(404, "missing")
        }
        let model = model(harness, signedIn: true)
        await model.prepare()
        #expect(model.episodes.map(\.title) == ["Ep 1"])

        let slowTask = Task {
            await model.resolveEpisodeForDeepLink(enclosureURL: ep2)
        }
        let deadline = Date().addingTimeInterval(2)
        while !page2Requested.get() && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(page2Requested.get(), "slow lookup should be paging page 2")
        let fast = await model.resolveEpisodeForDeepLink(enclosureURL: ep1)
        #expect(fast?.title == "Ep 1")
        gate.signal()
        let slow = await slowTask.value
        #expect(slow == nil, "superseded lookup must not resolve")
        #expect(!model.searchResultsActive, "superseded search-only state is released")
        #expect(model.isLoading == false)
    }

    private static func waitUntil(
        timeout: TimeInterval = 2,
        _ condition: @MainActor () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}
