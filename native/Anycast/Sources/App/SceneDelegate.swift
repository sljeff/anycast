import UIKit

/// UIScene lifecycle is mandatory on iOS 27 and has been the template default
/// for years; the migration adopted it from day one (docs/migration/00 M1).
/// Callback entry points that moved with scenes (openURLContexts,
/// connectionOptions) are implemented where the old AppDelegate handled
/// openURL — see `scene(_:openURLContexts:)` below.
final class SceneDelegate: UIResponder, UIWindowSceneDelegate {

    var window: UIWindow?

    private var rootController: RootViewController?

    func scene(
        _ scene: UIScene,
        willConnectTo session: UISceneSession,
        options connectionOptions: UIScene.ConnectionOptions
    ) {
        guard let windowScene = scene as? UIWindowScene else { return }

        let root = RootViewController()
        rootController = root

        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = root
        window.makeKeyAndVisible()
        self.window = window

        // The tab shell installs as soon as the startup DAG is ready
        // (dark base before that); URL routing works from the first turn.
        if let environment = (UIApplication.shared.delegate as? AppDelegate)?.environment {
            environment.onShellReady = { [weak root] context in
                root?.install(context)
            }
        }

        // Every URL arrival path: cold start custom schemes via
        // connectionOptions.urlContexts, cold start Universal Links via
        // connectionOptions.userActivities, warm custom schemes via
        // openURLContexts, warm Universal Links via continue userActivity.
        for context in connectionOptions.urlContexts {
            root.handleOpenURL(context.url)
        }
        for activity in connectionOptions.userActivities
        where activity.activityType == NSUserActivityTypeBrowsingWeb {
            if let url = activity.webpageURL { root.handleOpenURL(url) }
        }
    }

    func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
        for context in URLContexts {
            rootController?.handleOpenURL(context.url)
        }
    }

    func scene(_ scene: UIScene, continue userActivity: NSUserActivity) {
        guard userActivity.activityType == NSUserActivityTypeBrowsingWeb,
              let url = userActivity.webpageURL
        else { return }
        rootController?.handleOpenURL(url)
    }

    // MARK: - Foreground / background (08 §4.1, K24)

    /// Background: suspend the pollers, save the playback progress once
    /// more. Timers die here; iOS would suspend them anyway, but explicit
    /// cancellation also stops the 15 s/10 s rounds racing app termination.
    func sceneDidEnterBackground(_ scene: UIScene) {
        (UIApplication.shared.delegate as? AppDelegate)?.environment.playback?.setSceneActive(false)
    }

    /// Foreground: resume the pollers with one immediate round — covering
    /// whatever the background window skipped (08 §4.1).
    func sceneDidBecomeActive(_ scene: UIScene) {
        let environment = (UIApplication.shared.delegate as? AppDelegate)?.environment
        environment?.playback?.setSceneActive(true)
        environment?.momentsSync?.applicationDidBecomeActive()
        environment?.listeningSync?.applicationDidBecomeActive()
    }
}
