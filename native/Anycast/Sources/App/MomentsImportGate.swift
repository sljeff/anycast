import Foundation
import AnycastKit

/// Serializes the one-time receipt-guarded legacy import and blocks Moments
/// access/claim until it resolves. Preserved invalid inputs surface their
/// recovery state without failing the rest of the app.
@MainActor
final class MomentsImportGate {
    private let migrator: LegacyMomentsMigrator?
    private(set) var isResolved: Bool
    private(set) var lastError: String?
    private(set) var recovery: LegacyMomentsRecovery?
    private var inFlight: Task<LegacyMomentsMigrationOutcome, Error>?

    init(migrator: LegacyMomentsMigrator? = nil) {
        self.migrator = migrator
        self.isResolved = migrator == nil
    }

    static func resolved() -> MomentsImportGate { MomentsImportGate(migrator: nil) }

    /// Resolves the import at most once; failed retryable reads/transactions
    /// leave the gate unresolved so the next trigger retries and Moments
    /// access/claim stays blocked in the meantime.
    @discardableResult
    func ensureResolved() async throws -> LegacyMomentsMigrationOutcome? {
        guard !isResolved else { return nil }
        guard let migrator else {
            isResolved = true
            return nil
        }
        if let inFlight {
            let outcome = try await inFlight.value
            isResolved = true
            recovery = outcome.recovery
            lastError = nil
            return outcome
        }
        let task = Task { try await migrator.migrate() }
        inFlight = task
        defer { inFlight = nil }
        do {
            let outcome = try await task.value
            isResolved = true
            recovery = outcome.recovery
            lastError = nil
            NotificationCenter.default.post(
                name: MomentRepository.didChangeNotification, object: nil
            )
            return outcome
        } catch {
            lastError = error.localizedDescription
            throw error
        }
    }
}
