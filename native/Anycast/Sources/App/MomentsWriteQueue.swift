import Foundation
import AnycastKit

/// App-owned serialized Moments mutation queue. UI write operations are
/// enqueued here without capturing the view controller, so a dismissed screen
/// cannot drop a committed mutation. Claims, deletion markers, and purges
/// share the same serial tail, preserving submission order across sign-in and
/// account deletion, and the repository gates writes for unresolved deletion
/// scopes.
@MainActor
final class MomentsWriteQueue {
    let repository: MomentRepository
    private let snapshot: AuthSessionSnapshot
    private let importGate: MomentsImportGate
    private var tail: Task<Void, Never>?

    init(repository: MomentRepository, auth: AuthController, importGate: MomentsImportGate) {
        self.repository = repository
        self.snapshot = auth.requestSnapshot
        self.importGate = importGate
    }

    func enqueue<Value: Sendable>(
        ownerScope: String? = nil,
        operation: @escaping @Sendable (MomentRepository, String) async throws -> Value
    ) -> Task<Result<Value, any Error>, Never> {
        let scope = ownerScope ?? snapshot.current().uid ?? ""
        let previous = tail
        let repo = repository
        let gate = importGate
        let task = Task<Result<Value, any Error>, Never> { @MainActor in
            if let previous {
                await previous.value
            }
            do {
                if !gate.isResolved {
                    _ = try await gate.ensureResolved()
                }
                let value = try await operation(repo, scope)
                return .success(value)
            } catch {
                return .failure(error)
            }
        }
        tail = Task { _ = await task.value }
        return task
    }

    func enqueueBarrier<Value: Sendable>(
        _ operation: @escaping @Sendable (MomentRepository) async throws -> Value
    ) async throws -> Value {
        let task = enqueue(ownerScope: "") { repo, _ in
            try await operation(repo)
        }
        switch await task.value {
        case .success(let value):
            return value
        case .failure(let error):
            throw error
        }
    }

    func add(_ moment: Moment) -> Task<Result<MomentAddResult, any Error>, Never> {
        enqueue { repo, scope in
            try await repo.add(moment, ownerScope: scope)
        }
    }

    func remove(id: UUID) -> Task<Result<Bool, any Error>, Never> {
        enqueue { repo, scope in
            try await repo.remove(id: id, ownerScope: scope)
        }
    }

    func remove(episode enclosureURL: String, startMilliseconds: Int) -> Task<Result<Bool, any Error>, Never> {
        enqueue { repo, scope in
            try await repo.remove(
                episode: enclosureURL,
                startMilliseconds: startMilliseconds,
                ownerScope: scope
            )
        }
    }
}
