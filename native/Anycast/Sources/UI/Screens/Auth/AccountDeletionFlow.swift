import UIKit
import AnycastKit

/// The permanent account-deletion flow (login.dart:735-789) shared by the
/// Login sheet and the Membership page: confirmation alert → full-screen
/// spinner → UID-pinned DELETE /api/v2/me → durable local purge → guarded
/// sign-out. Errors surface as alerts, including transport failures.
@MainActor
enum AccountDeletionFlow {

    static let transportFailureMessage = "Could not delete account. Please try again."

    enum Outcome: Equatable {
        case deleted
        case error(V2Error)
        case transportError
        case storageFailure
        case cleanupFailure
        case signOutFailure
        case staleSession
    }

    /// Asks for confirmation over `presenter`, capturing the account UID and
    /// auth generation before the alert is shown. `onDeleted` runs only after
    /// a confirmed deletion completed local cleanup and signed out that exact
    /// still-active session.
    static func present(
        from presenter: UIViewController,
        context: UIContext,
        onDeleted: @escaping () -> Void
    ) {
        guard let capturedUID = context.auth.currentUID, !capturedUID.isEmpty else {
            presentAlert(title: "Error", message: transportFailureMessage, from: presenter)
            return
        }
        let capturedGeneration = context.auth.authGeneration
        let alert = UIAlertController(
            title: LoginPageModel.deleteAlertTitle,
            message: LoginPageModel.deleteAlertBody,
            preferredStyle: .alert
        )
        alert.addAction(UIAlertAction(title: LoginPageModel.cancelTitle, style: .default))
        alert.addAction(
            UIAlertAction(title: LoginPageModel.deleteConfirmTitle, style: .destructive) { [weak presenter] _ in
                guard let presenter else { return }
                // The Dart stacked a spinner over the dialog before the
                // DELETE (login.dart:749-764); presenting before this alert
                // finishes dismissing is swallowed, so run the flow from the
                // dismissal completion instead of a timed delay.
                presenter.dismiss(animated: true) {
                    guard context.auth.currentUID == capturedUID,
                          context.auth.authGeneration == capturedGeneration
                    else {
                        presentAlert(
                            title: "Error",
                            message: transportFailureMessage,
                            from: presenter
                        )
                        return
                    }
                    performDelete(
                        from: presenter,
                        context: context,
                        capturedUID: capturedUID,
                        capturedGeneration: capturedGeneration,
                        onDeleted: onDeleted
                    )
                }
            }
        )
        presenter.present(alert, animated: true)
    }

    private static func performDelete(
        from presenter: UIViewController,
        context: UIContext,
        capturedUID: String,
        capturedGeneration: UInt64,
        onDeleted: @escaping () -> Void
    ) {
        guard presenter.presentedViewController == nil else { return }
        let spinner = FullScreenSpinnerViewController.present(over: presenter)
        Task { @MainActor [weak presenter] in
            let outcome = await deleteAccount(
                context: context,
                capturedUID: capturedUID,
                capturedGeneration: capturedGeneration
            )
            spinner.dismissSpinner {
                switch outcome {
                case .deleted:
                    onDeleted()
                case .error(let v2Error):
                    if let presenter {
                        if context.auth.currentUID == capturedUID,
                           context.auth.authGeneration == capturedGeneration {
                            presentErrorSignal(v2Error.toErrorSignal(), from: presenter, context: context)
                        } else {
                            presentAlert(
                                title: "Error",
                                message: transportFailureMessage,
                                from: presenter
                            )
                        }
                    }
                case .transportError, .storageFailure, .cleanupFailure, .signOutFailure, .staleSession:
                    if let presenter {
                        presentAlert(
                            title: "Error",
                            message: transportFailureMessage,
                            from: presenter
                        )
                    }
                }
            }
        }
    }

    /// Core deletion transaction used by the UI flow and tests. Only positive
    /// server confirmation transitions the durable phase and purges local
    /// data; failures leave the `pending_request` marker intact for retry.
    static func deleteAccount(context: UIContext) async -> Outcome {
        guard let uid = context.auth.currentUID, !uid.isEmpty else {
            return .staleSession
        }
        return await deleteAccount(
            context: context,
            capturedUID: uid,
            capturedGeneration: context.auth.authGeneration
        )
    }

    static func deleteAccount(
        context: UIContext,
        capturedUID: String,
        capturedGeneration: UInt64
    ) async -> Outcome {
        guard !capturedUID.isEmpty else { return .staleSession }
        func sessionMatches() -> Bool {
            context.auth.currentUID == capturedUID
                && context.auth.authGeneration == capturedGeneration
        }
        guard sessionMatches() else { return .staleSession }

        let sync = syncController(for: context)
        let begin: MomentsSyncController.DeletionBeginResult
        do {
            begin = try await sync.beginAccountDeletion(uid: capturedUID)
        } catch {
            return .storageFailure
        }
        await context.listeningSync?.stopForAccountDeletion(
            uid: capturedUID, generation: capturedGeneration
        )
        // Account switched while the durable marker write was queued and this
        // call created a brand-new pending marker: no DELETE was ever
        // dispatched, so clear it rather than leaving a permanently gated
        // account behind. A pre-existing pending marker may belong to an
        // ambiguous dispatched request and must stay.
        func cancelNewlyCreatedPendingIfUnsent() async -> Outcome? {
            guard begin.createdPendingRequest, begin.phase == .pendingRequest else { return nil }
            do {
                _ = try await sync.cancelUnsentAccountDeletion(uid: capturedUID)
            } catch {
                return .storageFailure
            }
            return .staleSession
        }
        guard sessionMatches() else {
            if let outcome = await cancelNewlyCreatedPendingIfUnsent() { return outcome }
            return .staleSession
        }
        let phase = begin.phase

        if phase == .confirmedPurging || phase == .confirmedCleanup {
            do {
                try await sync.confirmAndPurgeAccountDeletion(
                    uid: capturedUID,
                    generation: capturedGeneration
                )
            } catch {
                return .cleanupFailure
            }
            do {
                _ = try await signOutIfMatching(
                    context: context, uid: capturedUID, generation: capturedGeneration
                )
            } catch {
                return .signOutFailure
            }
            return .deleted
        }

        guard sessionMatches() else {
            if let outcome = await cancelNewlyCreatedPendingIfUnsent() { return outcome }
            return .staleSession
        }
        do {
            let result = try await context.api.deleteMeV2(
                expectedUID: capturedUID,
                expectedGeneration: capturedGeneration
            )
            switch result {
            case .deleted:
                do {
                    try await sync.confirmAndPurgeAccountDeletion(
                        uid: capturedUID,
                        generation: capturedGeneration
                    )
                } catch {
                    return .cleanupFailure
                }
                do {
                    _ = try await signOutIfMatching(
                        context: context, uid: capturedUID, generation: capturedGeneration
                    )
                } catch {
                    return .signOutFailure
                }
                return .deleted
            case .error(let v2Error):
                if v2Error.code == "ACCOUNT_DELETING" {
                    do {
                        try await sync.confirmAndPurgeAccountDeletion(
                            uid: capturedUID,
                            generation: capturedGeneration
                        )
                    } catch {
                        return .cleanupFailure
                    }
                    do {
                        _ = try await signOutIfMatching(
                            context: context, uid: capturedUID, generation: capturedGeneration
                        )
                    } catch {
                        return .signOutFailure
                    }
                    return .deleted
                }
                // No positive confirmation: retain pending_request uncertainty
                // without purging or signing out.
                return .error(v2Error)
            }
        } catch let error as APIClient.APIError where error == .uidMismatch {
            return .staleSession
        } catch {
            // Transport failure: the server outcome is unknown. Retain the
            // pending_request marker; never purge or sign out early.
            return .transportError
        }
    }

    private static func signOutIfMatching(
        context: UIContext,
        uid: String,
        generation: UInt64
    ) async throws -> Bool {
        guard context.auth.currentUID == uid,
              context.auth.authGeneration == generation
        else { return false }
        return try await context.auth.signOut(
            purchases: context.purchases,
            ifSessionMatches: uid,
            generation: generation
        )
    }

    private static func syncController(for context: UIContext) -> MomentsSyncController {
        let controller: MomentsSyncController
        if let existing = context.momentsSync {
            controller = existing
        } else {
            controller = MomentsSyncController(
                database: context.database,
                api: context.api,
                auth: context.auth,
                momentsDirectory: context.paths.momentsDirectoryURL,
                importGate: context.momentsImportGate
            )
        }
        installDefaultCleanupHookIfNeeded(on: controller, context: context)
        return controller
    }

    /// Every deletion path persists `confirmed_purging` first and then invokes
    /// this single hook once. Production controllers already have the hook
    /// wired by StartupSequence; a fallback controller (or a test-supplied
    /// controller without one) gets the same unified cleanup entry here so
    /// listening and chat local stores are covered exactly once.
    private static func installDefaultCleanupHookIfNeeded(
        on controller: MomentsSyncController,
        context: UIContext
    ) {
        guard controller.onConfirmedAccountDeletion == nil else { return }
        let database = context.database
        let chatThreads = context.chatThreads
        let listeningSync = context.listeningSync
        controller.onConfirmedAccountDeletion = { uid in
            try await AccountDeletionLocalCleanup.purgeForConfirmedDeletion(
                uid: uid,
                database: database,
                listeningSync: listeningSync,
                chatThreads: chatThreads
            )
        }
    }

    private static func presentErrorSignal(
        _ signal: APIClient.ErrorSignal,
        from presenter: UIViewController,
        context: UIContext
    ) {
        switch signal {
        case .loginRequired:
            context.presentLogin()
        case .errorMessage(let text):
            presentAlert(title: "Error", message: text, from: presenter)
        case .errorBody(let status, let body):
            presentAlert(title: "Error \(status)", message: body, from: presenter)
        }
    }

    private static func presentAlert(title: String, message: String, from presenter: UIViewController) {
        let alert = UIAlertController(title: title, message: message, preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: "OK", style: .default))
        presenter.present(alert, animated: true)
    }
}
