import Foundation
import Sentry
import AnycastKit

/// sentry-cocoa bootstrap, config transplanted 1:1 from the Flutter line
/// (lib/main.dart:54-66: full traces + profiles sampling, no manual captures
/// anywhere in the app code).
@MainActor
final class SentryService {

    private var started = false

    func start() {
        guard !E2ELaunch.isIsolated, !started else { return }
        started = true
        SentrySDK.start { options in
            options.dsn = AppConfiguration.sentryDSN
            options.tracesSampleRate = NSNumber(value: AppConfiguration.sentryTracesSampleRate)
            options.profilesSampleRate = NSNumber(value: AppConfiguration.sentryProfilesSampleRate)
        }
    }

    /// K25 quarantine reporting and any other non-fatal startup failure land
    /// here. The old app had zero manual captures; the migration only adds
    /// what its own decisions require (K25 fallback reporting, migration
/// counters).
    func capture(_ error: Error, context: String) {
        guard !E2ELaunch.isIsolated else { return }
        SentrySDK.capture(error: error) { scope in
            scope.setTag(value: context, key: "migration.context")
        }
    }

    func captureMessage(_ message: String, context: String) {
        guard !E2ELaunch.isIsolated else { return }
        SentrySDK.capture(message: message) { scope in
            scope.setTag(value: context, key: "migration.context")
        }
    }
}
