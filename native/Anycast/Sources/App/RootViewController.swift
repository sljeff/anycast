import UIKit
import AnycastKit

/// The scene's root: owns URL routing and installs the tab shell once the
/// startup DAG hands over the `UIContext` (semantic base until then — the first
/// frame never waits for the chain, docs/migration/08 §2.3).
final class RootViewController: UIViewController {

    typealias ShortLinkResolver = @Sendable (URL) async -> URL?

    private let router: URLRouter
    private let shortLinkResolver: ShortLinkResolver
    private var context: UIContext?
    private var tabShell: MainTabBarController?

    /// Monotonic share-link intent generation. Only share destinations
    /// (Channel/Player/short link) advance or read it; ShareMedia handoff is
    /// independent. A newer share link supersedes any in-flight short-link
    /// resolution and cancels the previous share controller's deep-link task.
    private var shareDeepLinkGeneration: UInt64 = 0
    private var activeShortLinkResolution: Task<Void, Never>?
    private var activeShareController: ChannelViewController?
    private var sharePresentationInFlight = false
    private struct PendingSharePresentation {
        let destination: URLRouter.Destination
        let url: URL
        let context: UIContext
        let generation: UInt64
    }
    private var pendingSharePresentation: PendingSharePresentation?

    /// Deep links (share handoff, Channel/Player share links, short links)
    /// that arrived before the shell (cold start can precede startup-ready);
    /// flushed once `install(_:)` provides the context.
    private var pendingURLs: [URL] = []
    #if DEBUG
    /// Hidden accessibility probe carrying isolated-run proof for UI tests.
    private var isolationProbe: UIView?
    #endif

    /// Test seam: lets routing tests observe the validated destination instead
    /// of presenting a real sheet. Production leaves this nil.
    var deepLinkHandler: ((URLRouter.Destination, UIContext) -> Void)?

    /// Test seam: overrides waiting on an in-flight transition coordinator
    /// before dismissing the prior share chain. Production leaves this nil.
    var scheduleTransitionWait: ((@escaping () -> Void) -> Bool)?

    init(
        router: URLRouter = URLRouter(),
        shortLinkResolver: @escaping ShortLinkResolver = URLRouter.resolveShortLink
    ) {
        self.router = router
        self.shortLinkResolver = shortLinkResolver
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        Theme.installPageBase(on: view)
    }

    #if DEBUG
    private func installIsolationProbeIfNeeded(uid: String?) {
        guard let value = E2ELaunch.isolationProbeValue(uid: uid) else { return }
        let probe = UILabel()
        probe.text = ""
        probe.isUserInteractionEnabled = false
        probe.backgroundColor = .clear
        probe.isAccessibilityElement = true
        probe.accessibilityTraits = .staticText
        probe.accessibilityIdentifier = "e2e-isolation-probe"
        probe.accessibilityLabel = "e2e-isolation-probe"
        probe.accessibilityValue = value
        probe.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(probe)
        NSLayoutConstraint.activate([
            probe.widthAnchor.constraint(equalToConstant: 44),
            probe.heightAnchor.constraint(equalToConstant: 44),
            probe.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            probe.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
        ])
        isolationProbe = probe
    }
    #endif

    /// Composition-root callback target (AppEnvironment.onShellReady).
    func install(_ context: UIContext) {
        guard tabShell == nil else { return }

        let shell = MainTabBarController(context: context)
        tabShell = shell
        self.context = context
        #if DEBUG
        installIsolationProbeIfNeeded(uid: context.auth.currentUID)
        if E2ELaunch.isIsolated {
            // XCTest waits for app idle and treats system repeat-forever
            // animations (refresh control, caret, shimmer) as busy. Isolated
            // acceptance runs strip those animations; normal debug and release
            // keep them.
            Timer.scheduledTimer(withTimeInterval: 0.02, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let window = self?.view.window else { return }
                    func strip(_ layer: CALayer) {
                        if let keys = layer.animationKeys() {
                            for key in keys {
                                if let anim = layer.animation(forKey: key), anim.repeatCount > 100 {
                                    layer.removeAnimation(forKey: key)
                                }
                            }
                        }
                        for sub in layer.sublayers ?? [] { strip(sub) }
                    }
                    strip(window.layer)
                }
            }
        }
        #endif

        // Late-bound wiring (weak, UI-side objects die with the scene).
        context.tabs.tabBarController = shell
        context.loginPrompt.presentingAnchor = self
        context.flyInEndpointProvider.tabBarProvider = { [weak shell] in shell?.tabBar }
        context.flyInEndpointProvider.playlistTabProvider = { [weak shell] in shell?.playlistTab }

        addChild(shell)
        view.addSubview(shell.view)
        shell.view.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            shell.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            shell.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            shell.view.topAnchor.constraint(equalTo: view.topAnchor),
            shell.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        shell.didMove(toParent: self)

        let pending = pendingURLs
        pendingURLs.removeAll()
        for url in pending {
            let destination = router.classify(url)
            if Self.isShareDeepLink(destination) {
                dispatchShare(destination, url: url, context: context)
            } else {
                dispatch(destination, url: url, context: context)
            }
        }
    }

    // MARK: - URL routing (all arrival paths end here, SceneDelegate)

    /// Google sign-in return, `ShareMedia-<bundleid>` handoff, and Channel /
    /// Player / short share links from custom schemes and Universal Links.
    func handleOpenURL(_ url: URL) {
        let destination = router.classify(url)
        switch destination {
        case .googleSignIn:
            _ = URLRouter.handleGoogleSignIn(url: url)
        case .unhandled:
            break
        case .shareHandoff:
            if let context {
                dispatch(destination, url: url, context: context)
            } else {
                pendingURLs.append(url)
            }
        case .channel, .player, .shortLink:
            if let context {
                dispatchShare(destination, url: url, context: context)
            } else {
                enqueuePendingShare(url)
            }
        }
    }

    private static func isShareDeepLink(_ destination: URLRouter.Destination) -> Bool {
        switch destination {
        case .channel, .player, .shortLink: return true
        case .shareHandoff, .googleSignIn, .unhandled: return false
        }
    }

    /// Cold-start share links replace any earlier queued share link so only
    /// the newest intent executes after the shell installs.
    private func enqueuePendingShare(_ url: URL) {
        pendingURLs.removeAll { Self.isShareDeepLink(router.classify($0)) }
        pendingURLs.append(url)
        shareDeepLinkGeneration &+= 1
        activeShortLinkResolution?.cancel()
        activeShortLinkResolution = nil
        activeShareController?.cancelDeepLinkLookup()
    }

    private func dispatch(
        _ destination: URLRouter.Destination,
        url: URL,
        context: UIContext
    ) {
        if let deepLinkHandler {
            deepLinkHandler(destination, context)
            return
        }
        switch destination {
        case .shareHandoff:
            deliverShareHandoff(url)
        default:
            break
        }
    }

    /// Starts a new share intent: supersedes prior short-link resolution and
    /// cancels any previous share controller's episode lookup.
    private func beginShareIntent() -> UInt64 {
        shareDeepLinkGeneration &+= 1
        let generation = shareDeepLinkGeneration
        activeShortLinkResolution?.cancel()
        activeShortLinkResolution = nil
        activeShareController?.cancelDeepLinkLookup()
        return generation
    }

    private func dispatchShare(
        _ destination: URLRouter.Destination,
        url: URL,
        context: UIContext
    ) {
        let generation = beginShareIntent()
        switch destination {
        case .shortLink(let key):
            guard let shortURL = URL(string: "https://\(URLRouter.shortLinkHost)/\(key)") else {
                return
            }
            let resolver = shortLinkResolver
            let router = self.router
            activeShortLinkResolution = Task { [weak self] in
                guard let target = await resolver(shortURL) else { return }
                guard !Task.isCancelled, let self, self.context === context,
                      self.shareDeepLinkGeneration == generation,
                      let redirect = router.validatedShareRedirect(target)
                else { return }
                self.presentShareDestination(
                    redirect,
                    url: target,
                    context: context,
                    generation: generation
                )
            }
        case .channel, .player:
            presentShareDestination(
                destination,
                url: url,
                context: context,
                generation: generation
            )
        case .shareHandoff, .googleSignIn, .unhandled:
            break
        }
    }

    private func presentShareDestination(
        _ destination: URLRouter.Destination,
        url: URL,
        context: UIContext,
        generation: UInt64
    ) {
        guard generation == shareDeepLinkGeneration else { return }
        if let deepLinkHandler {
            deepLinkHandler(destination, context)
            return
        }
        switch destination {
        case .shareHandoff:
            deliverShareHandoff(url)
            return
        case .shortLink, .googleSignIn, .unhandled:
            return
        case .channel, .player:
            break
        }
        let pending = PendingSharePresentation(
            destination: destination,
            url: url,
            context: context,
            generation: generation
        )
        if sharePresentationInFlight {
            pendingSharePresentation = pending
            return
        }
        dismissPriorShareAndPresent(pending)
    }

    /// Dismiss any previous active share sheet before presenting the new
    /// intent, and serialize overlapping presentations through a single
    /// pending slot so newer links replace older queued ones cleanly.
    private func dismissPriorShareAndPresent(_ pending: PendingSharePresentation) {
        guard pending.generation == shareDeepLinkGeneration else { return }
        if let prior = activeShareController {
            activeShareController = nil
            prior.cancelDeepLinkLookup()
            if let presenter = prior.presentingViewController {
                pendingSharePresentation = pending
                sharePresentationInFlight = true
                dismissEntireShareChain(
                    prior: prior,
                    presenter: presenter
                ) { [weak self] in
                    self?.finishPriorShareDismissal()
                }
                return
            }
        }
        presentShareDestinationNow(pending)
    }

    /// Dismiss the root presenter's presented chain (the prior Channel sheet
    /// plus any player modal it presented) atomically, after any in-flight
    /// transition completes. The completion is once-only and rechecks that
    /// `presenter` still owns `prior`, so a late transition callback cannot
    /// dismiss an unrelated sheet that replaced it.
    private func dismissEntireShareChain(
        prior: ChannelViewController,
        presenter: UIViewController,
        completion: @escaping () -> Void
    ) {
        var didFinish = false
        let finishOnce: () -> Void = {
            guard !didFinish else { return }
            didFinish = true
            if presenter.presentedViewController === prior {
                presenter.dismiss(animated: false, completion: completion)
            } else {
                completion()
            }
        }

        if let scheduleTransitionWait {
            let accepted = scheduleTransitionWait(finishOnce)
            if !accepted { finishOnce() }
            return
        }
        if let coordinator = prior.transitionCoordinator
            ?? prior.presentedViewController?.transitionCoordinator
            ?? presenter.transitionCoordinator
        {
            let accepted = coordinator.animate(alongsideTransition: nil) { _ in
                finishOnce()
            }
            if !accepted { finishOnce() }
        } else {
            finishOnce()
        }
    }

    private func finishPriorShareDismissal() {
        sharePresentationInFlight = false
        guard let pending = pendingSharePresentation else { return }
        pendingSharePresentation = nil
        guard pending.generation == shareDeepLinkGeneration else { return }
        dismissPriorShareAndPresent(pending)
    }

    private func presentShareDestinationNow(_ pending: PendingSharePresentation) {
        guard pending.generation == shareDeepLinkGeneration else { return }
        activeShortLinkResolution = nil
        sharePresentationInFlight = true
        let generation = pending.generation
        let context = pending.context
        let completion: () -> Void = { [weak self] in
            guard let self else { return }
            self.sharePresentationInFlight = false
            guard let next = self.pendingSharePresentation else { return }
            self.pendingSharePresentation = nil
            guard next.generation == self.shareDeepLinkGeneration else { return }
            self.presentShareDestination(
                next.destination,
                url: next.url,
                context: next.context,
                generation: next.generation
            )
        }
        let validity: () -> Bool = { [weak self] in
            guard let self else { return false }
            return self.shareDeepLinkGeneration == generation && self.context === context
        }
        switch pending.destination {
        case .channel(let rssFeedURL):
            activeShareController = ChannelViewController.present(
                from: topMostPresented(),
                context: context,
                rssFeedURL: rssFeedURL,
                seed: nil,
                isDeepLinkIntentValid: validity,
                presentationCompletion: completion
            )
        case .player(let rssFeedURL, let enclosureURL, let startSeconds):
            activeShareController = ChannelViewController.present(
                from: topMostPresented(),
                context: context,
                rssFeedURL: rssFeedURL,
                seed: nil,
                autoPlayEnclosureURL: enclosureURL,
                startSeconds: startSeconds,
                isDeepLinkIntentValid: validity,
                presentationCompletion: completion
            )
        case .shareHandoff, .shortLink, .googleSignIn, .unhandled:
            sharePresentationInFlight = false
            break
        }
    }

    private func deliverShareHandoff(_ url: URL) {
        guard let context else { return }
        if let presenter = context.shareHandoffPresenter {
            presenter.presentShareHandoff(for: url)
        } else {
            // T9 registers the ShareDialog implementation on
            // UIContext.shareHandoffPresenter; until then log-and-drop
            // (development trace only — keep it out of release builds).
            #if DEBUG
            print("[share-handoff] no presenter registered for \(url.absoluteString)")
            #endif
        }
    }
}
