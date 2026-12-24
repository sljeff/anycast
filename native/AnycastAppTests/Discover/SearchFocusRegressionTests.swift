import UIKit
import Testing
import AnycastKit
@testable import Anycast

/// Regression guards for Search submit focus handling: one resign of the
/// active search field (iOS 18 standalone field or iOS 26 system search bar),
/// never repeated window/navigation endEditing that steals later input.
@MainActor
@Suite(.serialized)
struct SearchFocusRegressionTests {
    private struct Fixture {
        let context: UIContext
        let directory: URL
        func cleanUp() { try? FileManager.default.removeItem(at: directory) }
    }

    private static func makeFixture() async throws -> Fixture {
        let memoryURL = try #require(URL(string: "file::memory:"))
        #expect(memoryURL.path == ":memory:")
        let database = try await AppDatabase.openAt(memoryURL, localeIdentifier: "en_US")
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("search-focus-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let paths = ApplicationPaths(
            documents: directory, applicationSupport: directory,
            temporary: directory, caches: directory
        )
        let settings = AppSettings.defaults(localeIdentifier: "en_US")
        let api = APIClient(client: HTTPClient(), tokenProvider: { nil })
        let cache = EpisodeCacheStore(
            meta: CacheMetaDatabase(queue: nil), directory: directory, maxObjects: { 10 }
        )
        let playback = PlaybackService(
            engine: AVPlayerEngine(), cache: cache,
            store: DatabasePlaybackStore(database: database),
            settings: settings, session: AudioSessionController(),
            nowPlaying: NowPlayingController(artworkProvider: NowPlayingArtworkProvider(
                coverMeta: CacheMetaDatabase(queue: nil), coverDirectory: directory,
                fetchImage: { _ in nil }
            ))
        )
        let subtitles = SubtitlePollController(api: api, subtitles: database.subtitleRepository())
        let context = UIContext(
            database: database, api: api, paths: paths, playback: playback,
            cacheStore: cache, sleepTimer: SleepTimerController(), subtitles: subtitles,
            translations: TranslationPollController(
                api: api, translations: database.translationRepository(),
                subtitles: database.subtitleRepository(),
                targetLanguage: { "en" }, subtitleStatuses: { [:] }
            ),
            settingsBox: SettingsBox(settings), auth: AuthController(),
            purchases: RevenueCatController()
        )
        return Fixture(context: context, directory: directory)
    }

    private static func makeStore() -> RecentSearchStore {
        let defaults = UserDefaults(suiteName: "SearchFocusRegressionTests-\(UUID().uuidString)")!
        return RecentSearchStore(defaults: defaults)
    }

    private static func wrap(_ page: SearchPageViewController) -> UIViewController {
        guard #available(iOS 26.0, *) else { return page }
        let navigation = UINavigationController(rootViewController: page)
        navigation.setNavigationBarHidden(true, animated: false)
        return navigation
    }

    private static func makeWindow(root: UIViewController) -> UIWindow {
        let frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
            window.frame = frame
        } else {
            window = UIWindow(frame: frame)
        }
        window.rootViewController = root
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        return window
    }

    @Test("Submit resigns the active search field once and allows immediate re-edit and later input")
    func submitAllowsImmediateReeditAndLaterInput() async throws {
        let fixture = try await Self.makeFixture()
        defer { fixture.cleanUp() }
        let page = SearchPageViewController(
            context: fixture.context, recentStore: Self.makeStore(), loadCategories: { [] }
        )
        page.setSearchTransport(
            channels: { @Sendable _ in
                [SubscriptionRow(rssFeedUrl: "https://example.invalid/feed.xml", title: "Show")]
            },
            episodes: { @Sendable _ in [] }
        )
        let host = Self.wrap(page)
        let previous = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0.isKeyWindow }
        let window = Self.makeWindow(root: host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
        page.loadViewIfNeeded()
        window.layoutIfNeeded()

        let field = page.searchFieldForTests
        #expect(field.window != nil, "active search field is not hosted in the window")
        #expect(field.becomeFirstResponder())
        try? await Task.sleep(for: .milliseconds(100))
        #expect(field.isFirstResponder)

        page.search("first")
        #expect(!field.isFirstResponder, "submit did not resign the active search field")

        // Immediate re-edit must not be stolen by a post-submit cleanup loop.
        #expect(field.becomeFirstResponder())
        try? await Task.sleep(for: .milliseconds(500))
        #expect(field.isFirstResponder, "immediate re-edit lost focus after submit")
        field.text = "edited"
        #expect(field.text == "edited")
        field.resignFirstResponder()

        // Input on another screen in the same window must not be resigned by
        // a lingering window/navigation endEditing loop.
        let other = UITextField(frame: CGRect(x: 20, y: 120, width: 220, height: 40))
        host.view.addSubview(other)
        host.view.bringSubviewToFront(other)
        window.layoutIfNeeded()
        #expect(other.becomeFirstResponder())
        try? await Task.sleep(for: .milliseconds(500))
        #expect(other.isFirstResponder, "new input after leaving search lost focus")
    }

    @Test("Feed-address submit also resigns the active field once and allows re-edit")
    func feedAddressSubmitAllowsReedit() async throws {
        let fixture = try await Self.makeFixture()
        defer { fixture.cleanUp() }
        let feedPage = SearchFeedAddressViewController(
            context: fixture.context,
            fetch: { _ in nil },
            followed: { [] },
            subscribe: { _ in true },
            resolve: { _, _ in nil }
        )
        let page = SearchPageViewController(
            context: fixture.context,
            recentStore: Self.makeStore(),
            loadCategories: { [] },
            feedAddressPage: feedPage
        )
        let host = Self.wrap(page)
        let previous = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0.isKeyWindow }
        let window = Self.makeWindow(root: host)
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previous?.makeKeyAndVisible()
        }
        page.loadViewIfNeeded()
        window.layoutIfNeeded()

        let field = page.searchFieldForTests
        #expect(field.window != nil)
        #expect(field.becomeFirstResponder())
        try? await Task.sleep(for: .milliseconds(100))
        #expect(field.isFirstResponder)

        page.search("https://example.invalid/feed.xml")
        #expect(!field.isFirstResponder, "feed-address submit did not resign the active field")
        #expect(field.becomeFirstResponder())
        try? await Task.sleep(for: .milliseconds(500))
        #expect(field.isFirstResponder, "immediate re-edit lost focus after feed-address submit")
    }
}
