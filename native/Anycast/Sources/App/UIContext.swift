import UIKit
import AnycastKit

/// The share-handoff entry point (docs/migration/08 §12.2): URLs arriving
/// on the `ShareMedia-<bundleid>` scheme carry media shared from the
/// extension. T9 registers its implementation on `UIContext.shareHandoffPresenter`;
/// until then the router queues the URL and logs.
@MainActor
protocol ShareHandoffPresenting: AnyObject {
    func presentShareHandoff(for url: URL)
}

/// Programmatic tab navigation for screens plus the tab-0 re-tap
/// registration point. Constructed in the composition root together with
/// `UIContext`; the shell attaches itself once installed (weak — UI objects
/// die with the scene, the context does not own them).
@MainActor
final class TabNavigation {

    /// The v2 pill shell (a plain container since the V2 flip, not a
    /// UITabBarController).
    weak var tabBarController: MainTabBarController?

    /// The Feeds screen registers itself so the tab-0 re-tap rule
    /// (03 §1.1) can reach the Inbox list.
    weak var tabZeroTopRefresh: TabZeroTopRefresh?

    var selectedIndex: Int { tabBarController?.selectedIndex ?? 0 }

    func select(_ index: Int) {
        tabBarController?.selectTab(index)
    }

    /// Fires the re-tap behavior (the shell calls this on an
    /// already-selected tab-0 tap). Extracted so the quirk stays testable:
    /// the target is the Inbox list even when another tab is visible — no
    /// inner-tab condition (03 §1.1).
    func handleTabZeroReTap() {
        tabZeroTopRefresh?.tabZeroReTapped()
    }
}

/// Everything a screen needs, constructed ONCE in the composition root
/// (AppEnvironment) when the startup DAG is ready, then constructor-injected
/// into every view controller (docs/migration/08 §2.2). No service locator:
/// the only late-bound fields are the explicitly documented weak
/// registration points (`tabs`, `shareHandoffPresenter`, `loginPrompt`).
@MainActor
final class UIContext {

    // Repositories — async; screens never touch SQLite on the main actor.
    let database: AppDatabase
    let momentRepository: MomentRepository
    /// App-owned serialized queue shared by UI writes, claim, and deletion.
    let momentsWriteQueue: MomentsWriteQueue
    /// Gate that blocks Moments access/claim until the legacy import resolves.
    let momentsImportGate: MomentsImportGate

    /// The anycast.website API client with the auth token provider wired.
    let api: APIClient

    let paths: ApplicationPaths
    let wordStore: TranscriptWordStore
    /// File-backed cache for V2 episode summaries (per episode + language).
    let summaryStore: EpisodeSummaryStore

    // The M2 audio stack (PlaybackStack members, flattened for screens).
    let playback: PlaybackService
    let cacheStore: EpisodeCacheStore
    let sleepTimer: SleepTimerController
    let subtitles: SubtitlePollController
    let translations: TranslationPollController
    let settingsBox: SettingsBox

    /// Settings writes: repository + settingsBox + change notifications.
    let settingsCoordinator: SettingsCoordinator

    let auth: AuthController
    let purchases: RevenueCatController
    let palette: PaletteService
    /// App-level Moments sync coordinator, when the composition root built it.
    let momentsSync: MomentsSyncController?
    /// App-level listening session collector/sync coordinator.
    let listeningSync: ListeningSyncController?
    /// Shared Inbox feed-sync client.
    let feedSync: FeedSyncClient
    /// Per-episode Ask AI thread store (shared by default so sheet lifetime
    /// never owns chat persistence).
    let chatThreads: ChatThreadStore

    // Navigation.
    let tabs: TabNavigation
    let loginPrompt: LoginPromptCoordinator
    let flyInAnimator: PlaylistFlyInAnimator
    /// Endpoint provider the animator reads; the shell attaches itself.
    let flyInEndpointProvider: TabBarFlyInEndpointProvider

    /// T9 registration point for `ShareMedia-<bundleid>` URLs.
    weak var shareHandoffPresenter: ShareHandoffPresenting?

    init(
        database: AppDatabase,
        api: APIClient,
        paths: ApplicationPaths,
        playback: PlaybackService,
        cacheStore: EpisodeCacheStore,
        sleepTimer: SleepTimerController,
        subtitles: SubtitlePollController,
        translations: TranslationPollController,
        settingsBox: SettingsBox,
        auth: AuthController,
        purchases: RevenueCatController,
        momentsSync: MomentsSyncController? = nil,
        momentsImportGate: MomentsImportGate? = nil,
        listeningSync: ListeningSyncController? = nil,
        feedSync: FeedSyncClient? = nil,
        chatThreads: ChatThreadStore? = nil
    ) {
        self.database = database
        let repository = database.momentRepository()
        self.momentRepository = repository
        let resolvedGate = momentsImportGate ?? momentsSync?.importGate ?? MomentsImportGate.resolved()
        self.momentsImportGate = resolvedGate
        if let momentsSync {
            self.momentsWriteQueue = momentsSync.writeQueue
        } else {
            self.momentsWriteQueue = MomentsWriteQueue(
                repository: repository, auth: auth, importGate: resolvedGate
            )
        }
        self.api = api
        self.paths = paths
        self.wordStore = TranscriptWordStore(directory: paths.transcriptWordDirectory)
        self.summaryStore = EpisodeSummaryStore(directory: paths.summaryDirectory)
        self.playback = playback
        self.cacheStore = cacheStore
        self.sleepTimer = sleepTimer
        self.subtitles = subtitles
        self.translations = translations
        self.settingsBox = settingsBox
        self.settingsCoordinator = SettingsCoordinator(
            repository: database.settingsRepository(),
            settingsBox: settingsBox
        )
        self.auth = auth
        self.purchases = purchases
        self.momentsSync = momentsSync
        self.listeningSync = listeningSync
        self.feedSync = feedSync ?? FeedSyncClient(
            database: database,
            api: api,
            auth: auth,
            fetcher: RSSFetcher(client: HTTPClient(), userAgent: AppConfiguration.rssUserAgent)
        )
        self.chatThreads = chatThreads ?? .shared
        self.palette = PaletteService.shared
        self.tabs = TabNavigation()
        self.loginPrompt = LoginPromptCoordinator()
        self.flyInEndpointProvider = TabBarFlyInEndpointProvider()
        self.flyInAnimator = PlaylistFlyInAnimator(endpointProvider: flyInEndpointProvider)

        // The 401 signal chain (03 §10.1): any loginRequired error reaching
        // AuthController pops the login sheet through the coordinator.
        auth.onAuthRequired = { [weak loginPrompt = self.loginPrompt] in
            loginPrompt?.presentLogin()
        }
    }

    // MARK: - Presentation entry points (screens call these; no hand-rolled
    // sheet plumbing in screen tasks)

    /// The global 401/403-code=2 path (03 §10.1): presents the login sheet
    /// from the top-most view controller.
    func presentLogin() {
        loginPrompt.presentLogin()
    }

    /// Presents the full-screen player sheet (mini player tap, 03 §1.3 #1).
    func openPlayerPage(from presenter: UIViewController) {
        PlayerPageContainer.present(from: presenter, context: self)
    }

    /// Builds a mini player bar bound to the playback service; opening the
    /// full-screen player is pre-wired through the responder chain, so
    /// hosts only position the bar (tab accessory, or floating above a
    /// screen's bottom content). Sheet bottom bars pass `.capsule` (the v2
    /// floating capsule); the shell's iOS 26+ tab accessory passes
    /// `.systemAccessory` so the system glass capsule is the only chrome.
    func makePlayerBar(style: PlayerBarView.HostingStyle) -> PlayerBarView {
        let bar = PlayerBarView(playback: playback, style: style)
        bar.onOpenPlayer = { [weak bar, weak self] in
            guard let bar, let self else { return }
            // Present from whatever screen currently hosts the bar
            // (Channel/SearchPage bottom bars, 03 §2.7).
            let presenter = bar.containingViewController ?? self.topPresenter()
            guard let presenter else { return }
            self.openPlayerPage(from: presenter)
        }
        bar.onVerticalPan = { [weak bar, weak self] gesture in
            guard let bar, let self else { return }
            let presenter = bar.containingViewController ?? self.topPresenter()
            guard let presenter else { return }
            PlayerInteractiveOpen.shared.handle(gesture, from: presenter, context: self)
        }
        return bar
    }

    /// The current top-most view controller over the shell's root — the
    /// anchor for globally triggered sheets (login on 401).
    func topPresenter() -> UIViewController? {
        loginPrompt.presentingAnchor?.topMostPresented()
    }
}
