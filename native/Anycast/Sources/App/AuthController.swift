import Foundation
import AnycastKit
import FirebaseAuth
import FirebaseCore
import GoogleSignIn
import AuthenticationServices

/// Thread-safe UID/generation snapshot for async UID-pinned work.
nonisolated final class AuthSessionSnapshot: @unchecked Sendable {
    private let lock = NSLock()
    private var uid: String?
    private var generation: UInt64 = 0

    func update(uid: String?, generation: UInt64) {
        lock.lock()
        self.uid = uid
        self.generation = generation
        lock.unlock()
    }

    func current() -> (uid: String?, generation: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        return (uid, generation)
    }
}

/// Firebase Auth wrapper. Behavior contract (docs/migration/02 §2):
/// - Google: GIDSignIn with the Firebase `CLIENT_ID` (the Flutter app never
///   set `GIDClientID` in Info.plist; the plugin fell back to
///   `FirebaseApp.options.clientID` — the native port makes that explicit).
///   Only the idToken is used to build the credential, never an accessToken
///   (test/google_sign_in_credential_test.dart pins this).
/// - Apple: ASAuthorizationController → OAuthProvider("apple.com") credential.
/// - Email: signInWithEmailAndPassword (registration stays disabled).
/// - No anonymous auth. `token()` returns nil when signed out, and callers
///   translate that into the synthetic 401 without emitting a request.
@MainActor
final class AuthController {

    private(set) var currentUID: String?

    /// Monotonically increases whenever the active UID changes. Async work
    /// captures it before a request and refuses to commit results observed
    /// under a stale account.
    private(set) var authGeneration: UInt64 = 0

    /// Thread-safe mirror used by async UID-pinned claim/credential providers.
    let requestSnapshot = AuthSessionSnapshot()

    /// Keeps the sheet's delegate alive for the duration of one sign-in.
    private var appleCoordinator: AppleAuthorizationCoordinator?

    /// Multi-observer fan-out for UID changes (RevenueCat binding, Moments
    /// sync, and any other observer register independently).
    private var uidObservers: [UUID: @MainActor (String?) -> Void] = [:]
    private var legacyUIDObserverToken: UUID?
    private var firebaseStateListenerRegistered = false

    /// M3 global 401 signal (docs/migration/03 §10.1): any API consumer
    /// that receives `.loginRequired` (401, or 403 with code==2) calls
    /// `notifyAuthRequired()`; the composition root routes it to the login
    /// prompt coordinator. Background pollers use the same funnel.
    var onAuthRequired: (@MainActor () -> Void)?

    func notifyAuthRequired() {
        onAuthRequired?()
    }

    /// True once Firebase is configured. `Auth.auth()` raises an
    /// NSException when called unconfigured, so every access is gated — a
    /// bare clone without the gitignored `GoogleService-Info.plist` degrades
    /// like the missing-`Secrets.plist` path instead of crashing at launch.
    private(set) var isFirebaseConfigured = false

    func configureFirebase() {
        guard !E2ELaunch.isIsolated else {
            if E2ELaunch.requiresSignedOut { setCurrentUID(nil) }
            return
        }
        guard !isFirebaseConfigured else { return }
        if FirebaseApp.app() == nil {
            guard Bundle.main.url(forResource: "GoogleService-Info", withExtension: "plist") != nil else {
                return
            }
            FirebaseApp.configure()
        }
        isFirebaseConfigured = true
        Self.markConfiguredForTokenRequests()
        setCurrentUID(Auth.auth().currentUser?.uid)
        ensureFirebaseStateListener()
    }

    // Thread-safe mirror of `isFirebaseConfigured` for @Sendable call
    // sites (the APIClient tokenProvider): the Firebase Auth APIs are
    // themselves thread-safe; `Auth.auth()` raises if unconfigured, so the
    // flag gates first. Written once at startup, read from any task.
    nonisolated(unsafe) private static var configuredForTokenRequests = false
    nonisolated static func markConfiguredForTokenRequests() {
        configuredForTokenRequests = true
    }


    /// Token for @Sendable contexts — captures nothing, hops nothing: safe
    /// to reference directly from any closure.
    nonisolated static func currentToken(forcingRefresh: Bool = false) async throws -> String? {
        // Bool set-once at startup; the only possible race reads `false`
        // early, which degrades to the signed-out synthetic 401 — never a
        // crash, never a wrong token.
        guard configuredForTokenRequests else { return nil }
        guard let user = Auth.auth().currentUser else { return nil }
        return try await user.getIDToken(forcingRefresh: forcingRefresh)
    }

    /// One captured Firebase Auth user: the exact object whose token is
    /// fetched, plus its fixed uid and identity for post-await validation.
    nonisolated struct PinnedRequestUser: @unchecked Sendable {
        let uid: String
        let identity: AnyObject
        let token: @Sendable (Bool) async throws -> String
    }

    /// Builds a UID-pinned credential provider. Each call captures the active
    /// user object, verifies its uid, fetches the token from that exact user,
    /// and re-verifies both the session snapshot/generation and the still-active
    /// user identity after the await (even when token fetch throws).
    nonisolated static func makePinnedTokenProvider(
        snapshot: AuthSessionSnapshot,
        currentUser: @escaping @Sendable () -> PinnedRequestUser?
    ) -> APIClient.PinnedTokenProvider {
        { expectedUID, expectedGeneration, forceRefresh in
            guard !expectedUID.isEmpty else { throw APIClient.APIError.uidMismatch }
            let before = snapshot.current()
            guard before.uid == expectedUID,
                  before.generation == expectedGeneration,
                  let user = currentUser(),
                  user.uid == expectedUID
            else { throw APIClient.APIError.uidMismatch }

            func verifyStillCurrent() throws {
                let after = snapshot.current()
                guard after.uid == expectedUID,
                      after.generation == expectedGeneration,
                      let active = currentUser(),
                      active.uid == expectedUID,
                      active.identity === user.identity
                else { throw APIClient.APIError.uidMismatch }
            }

            let token: String
            do {
                token = try await user.token(forceRefresh)
            } catch {
                try verifyStillCurrent()
                throw error
            }
            try verifyStillCurrent()
            return token
        }
    }

    /// Production provider capturing the live Firebase `User` object and
    /// fetching its ID token (forcing refresh only on the 401 retry).
    nonisolated static func makeLivePinnedTokenProvider(
        snapshot: AuthSessionSnapshot
    ) -> APIClient.PinnedTokenProvider {
        makePinnedTokenProvider(snapshot: snapshot) {
            guard configuredForTokenRequests else { return nil }
            guard let user = Auth.auth().currentUser else { return nil }
            let box = FirebaseUserBox(user: user)
            return PinnedRequestUser(uid: user.uid, identity: user) { forceRefresh in
                try await box.user.getIDToken(forcingRefresh: forceRefresh)
            }
        }
    }

    func makePinnedTokenProvider() -> APIClient.PinnedTokenProvider {
        Self.makeLivePinnedTokenProvider(snapshot: requestSnapshot)
    }

    /// The Flutter line's `authStateChanges` equivalent (lib/states/user.dart):
    /// fires again on every UID change. Multiple independent observers can
    /// register; each receives its own token so it can be removed.
    @discardableResult
    func addUIDObserver(_ handler: @escaping @MainActor (String?) -> Void) -> UUID {
        let token = UUID()
        uidObservers[token] = handler
        ensureFirebaseStateListener()
        return token
    }

    func removeUIDObserver(_ token: UUID) {
        uidObservers.removeValue(forKey: token)
    }

    /// Compatibility single-slot registration used by existing callers.
    func setUIDObserver(_ handler: @escaping @MainActor (String?) -> Void) {
        if let legacyUIDObserverToken {
            removeUIDObserver(legacyUIDObserverToken)
        }
        legacyUIDObserverToken = addUIDObserver(handler)
        if isFirebaseConfigured, currentUID != nil {
            handler(currentUID)
        }
    }

    /// Unified UID transition: updates the active UID, bumps `authGeneration`
    /// only when the UID actually changes, and notifies every observer.
    func setCurrentUID(_ uid: String?) {
        let previous = currentUID
        let changed = uid != previous
        if changed {
            currentUID = uid
            authGeneration &+= 1
        }
        requestSnapshot.update(uid: currentUID, generation: authGeneration)
        guard changed else { return }
        let observers = Array(uidObservers.values)
        for observer in observers {
            observer(uid)
        }
    }

    private func ensureFirebaseStateListener() {
        guard isFirebaseConfigured, !firebaseStateListenerRegistered else { return }
        firebaseStateListenerRegistered = true
        Auth.auth().addStateDidChangeListener { [weak self] _, user in
            let uid = user?.uid
            Task { @MainActor [weak self] in
                self?.setCurrentUID(uid)
            }
        }
    }

    func restoreUser() {
        if E2ELaunch.requiresSignedOut {
            setCurrentUID(nil)
            return
        }
        guard isFirebaseConfigured else { return }
        setCurrentUID(Auth.auth().currentUser?.uid)
    }

    func token() async throws -> String? {
        // Firebase SDK caches + silently refreshes; no client-side refresh
        // retry on 401 (contract red line #2, docs/migration/02 §6).
        try await Self.currentToken()
    }

    // MARK: - Sign in

    func signInWithGoogle(presenting: UIViewController) async throws {
        guard let clientID = FirebaseApp.app()?.options.clientID else {
            throw AuthError.missingFirebaseClientID
        }
        GIDSignIn.sharedInstance.configuration = GIDConfiguration(clientID: clientID)

        let result = try await GIDSignIn.sharedInstance.signIn(withPresenting: presenting)
        guard let idToken = result.user.idToken?.tokenString else {
            throw AuthError.googleMissingIDToken
        }
        // The wire contract is idToken-first: the Flutter credential carried
        // only the idToken (lib/states/user.dart:16). FirebaseAuth-iOS
        // REQUIRES an accessToken argument; the token supplied here is
        // transmitted to verifyAssertion (as provider access_token) but the
        // idToken takes precedence — harmless on the server, noted for
        // byte-level awareness.
        let credential = GoogleAuthProvider.credential(
            withIDToken: idToken,
            accessToken: result.user.accessToken.tokenString
        )
        _ = try await Auth.auth().signIn(with: credential)
        setCurrentUID(Auth.auth().currentUser?.uid)
        LastSignInProviderStore.standard.record(.google)
    }

    func signInWithEmail(email: String, password: String) async throws {
        guard isFirebaseConfigured else { throw AuthError.firebaseNotConfigured }
        _ = try await Auth.auth().signIn(withEmail: email, password: password)
        setCurrentUID(Auth.auth().currentUser?.uid)
        LastSignInProviderStore.standard.record(.email)
    }

    /// Emails a password-reset link ("Forgot?" on the email sign-in form).
    func sendPasswordReset(email: String) async throws {
        guard isFirebaseConfigured else { throw AuthError.firebaseNotConfigured }
        try await Auth.auth().sendPasswordReset(withEmail: email)
    }

    /// Apple sign-in, two halves: system sheet presentation (M3 supplies the
    /// presenting context) then the Firebase credential exchange.
    func signInWithApple(presenting: UIViewController) async throws {
        guard isFirebaseConfigured else { throw AuthError.firebaseNotConfigured }
        // The coordinator holds the presenting VC; it must not outlive the
        // flow (08 §2.2: page state dies with the page).
        defer { appleCoordinator = nil }
        let appleIDProvider = ASAuthorizationAppleIDProvider()
        let request = appleIDProvider.createRequest()
        request.requestedScopes = [.fullName, .email]

        let authorization = try await withCheckedThrowingContinuation { continuation in
            let coordinator = AppleAuthorizationCoordinator(request: request, presenting: presenting) { result in
                continuation.resume(with: result)
            }
            appleCoordinator = coordinator
            coordinator.start()
        }

        guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
              let tokenData = credential.identityToken,
              let idToken = String(data: tokenData, encoding: .utf8)
        else { throw AuthError.appleMissingCredential }

        let oauthCredential = OAuthProvider.appleCredential(
            withIDToken: idToken, rawNonce: nil, fullName: credential.fullName
        )
        _ = try await Auth.auth().signIn(with: oauthCredential)
        setCurrentUID(Auth.auth().currentUser?.uid)
        LastSignInProviderStore.standard.record(.apple)
    }

    // MARK: - Sign out (docs/migration/02 §2.5)

    /// Order mirrors AuthController.signOut: RC logOut (offline-tolerant) →
    /// Firebase signOut → Google signOut. Local data is never touched.
    func signOut(purchases: RevenueCatController) async {
        TranscriptAllowanceCache.shared.invalidate()
        await purchases.logOut()
        if isFirebaseConfigured {
            try? Auth.auth().signOut()
        }
        GIDSignIn.sharedInstance.signOut()
        setCurrentUID(nil)
    }

    /// Guarded sign-out used after confirmed account deletion: never signs
    /// out a different UID or a newer session that replaced the captured one
    /// while the deletion/cleanup was in flight. Local sign-out failures are
    /// propagated so callers do not report deletion success early.
    @discardableResult
    func signOut(
        purchases: RevenueCatController,
        ifSessionMatches expectedUID: String,
        generation expectedGeneration: UInt64
    ) async throws -> Bool {
        guard currentUID == expectedUID, authGeneration == expectedGeneration else {
            return false
        }
        if isFirebaseConfigured, Auth.auth().currentUser?.uid != expectedUID {
            return false
        }
        TranscriptAllowanceCache.shared.invalidate()
        await purchases.logOut()
        guard currentUID == expectedUID, authGeneration == expectedGeneration else {
            return false
        }
        if isFirebaseConfigured {
            guard Auth.auth().currentUser?.uid == expectedUID else {
                return false
            }
            try Auth.auth().signOut()
        }
        GIDSignIn.sharedInstance.signOut()
        setCurrentUID(nil)
        return true
    }

    enum AuthError: Error, LocalizedError {
        case missingFirebaseClientID
        case googleMissingIDToken
        case appleMissingCredential
        case firebaseNotConfigured

        var errorDescription: String? {
            switch self {
            case .missingFirebaseClientID: "Firebase CLIENT_ID unavailable"
            case .googleMissingIDToken: "Google sign-in returned no idToken"
            case .appleMissingCredential: "Apple authorization missing identity token"
            case .firebaseNotConfigured: "Firebase is not configured"
            }
        }
    }
}

nonisolated private final class FirebaseUserBox: @unchecked Sendable {
    let user: FirebaseAuth.User
    init(user: FirebaseAuth.User) { self.user = user }
}

/// Bridges the imperative ASAuthorizationController delegate into async.
@MainActor
private final class AppleAuthorizationCoordinator: NSObject, ASAuthorizationControllerDelegate, ASAuthorizationControllerPresentationContextProviding {

    private let completion: @MainActor (Result<ASAuthorization, Error>) -> Void
    private let request: ASAuthorizationAppleIDRequest
    private let presenting: UIViewController

    init(request: ASAuthorizationAppleIDRequest,
         presenting: UIViewController,
         completion: @escaping @MainActor (Result<ASAuthorization, Error>) -> Void) {
        self.request = request
        self.presenting = presenting
        self.completion = completion
        super.init()
    }

    func start() {
        let controller = ASAuthorizationController(authorizationRequests: [request])
        controller.delegate = self
        controller.presentationContextProvider = self
        controller.performRequests()
    }

    func presentationAnchor(for controller: ASAuthorizationController) -> ASPresentationAnchor {
        presenting.view.window ?? ASPresentationAnchor()
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithAuthorization authorization: ASAuthorization) {
        completion(.success(authorization))
    }

    func authorizationController(controller: ASAuthorizationController, didCompleteWithError error: Error) {
        completion(.failure(error))
    }
}
