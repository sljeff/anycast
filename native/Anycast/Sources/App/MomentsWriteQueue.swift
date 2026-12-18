import Foundation
import AnycastKit

/// The `(ownerScope, authGeneration)` a screen/sheet was opened under. Every
/// UI submission carries its opening session so a stale sheet can never write
/// into a newer account or signed-out scope.
struct MomentsWriteSession: Equatable, Sendable {
    let ownerScope: String
    let generation: UInt64
}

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

    /// The session current at this instant; screens capture this when they
    /// open a composer, share sheet, or export presentation.
    func currentSession() -> MomentsWriteSession {
        let current = snapshot.current()
        return MomentsWriteSession(
            ownerScope: current.uid ?? "",
            generation: current.generation
        )
    }

    func isCurrent(_ session: MomentsWriteSession) -> Bool {
        currentSession() == session
    }

    /// Resolves a read repository and write queue that always reference the
    /// same database. An injected queue wins; custom repositories/databases
    /// without a queue get one paired to that database (or reuse the app queue
    /// when they point at the app database).
    static func paired(
        context: UIContext,
        repository: MomentRepository? = nil,
        queue: MomentsWriteQueue? = nil,
        database: AppDatabase? = nil
    ) -> (repository: MomentRepository, queue: MomentsWriteQueue) {
        if let queue {
            if let repository, repository.database === queue.repository.database {
                return (repository, queue)
            }
            return (queue.repository, queue)
        }
        if let repository {
            if repository.database === context.momentRepository.database {
                return (repository, context.momentsWriteQueue)
            }
            return (
                repository,
                MomentsWriteQueue(
                    repository: repository,
                    auth: context.auth,
                    importGate: context.momentsImportGate
                )
            )
        }
        if let database {
            let repository = database.momentRepository()
            if database === context.database {
                return (repository, context.momentsWriteQueue)
            }
            return (
                repository,
                MomentsWriteQueue(
                    repository: repository,
                    auth: context.auth,
                    importGate: context.momentsImportGate
                )
            )
        }
        return (context.momentRepository, context.momentsWriteQueue)
    }

    private static func rejectedTask<Value: Sendable>(
        _ error: Error = MomentRepositoryError.staleAuthGeneration
    ) -> Task<Result<Value, any Error>, Never> {
        Task { .failure(error) }
    }

    func add(
        _ moment: Moment,
        session: MomentsWriteSession
    ) -> Task<Result<MomentAddResult, any Error>, Never> {
        guard isCurrent(session) else {
            return Self.rejectedTask()
        }
        return enqueue(ownerScope: session.ownerScope) { repo, scope in
            try await repo.add(moment, ownerScope: scope)
        }
    }

    func add(_ moment: Moment) -> Task<Result<MomentAddResult, any Error>, Never> {
        add(moment, session: currentSession())
    }

    func updateNote(
        id: UUID,
        note: String?,
        session: MomentsWriteSession
    ) -> Task<Result<Bool, any Error>, Never> {
        guard isCurrent(session) else {
            return Self.rejectedTask()
        }
        return enqueue(ownerScope: session.ownerScope) { repo, scope in
            try await repo.updateNote(ownerScope: scope, id: id, note: note) != nil
        }
    }

    func updateNote(id: UUID, note: String?) -> Task<Result<Bool, any Error>, Never> {
        updateNote(id: id, note: note, session: currentSession())
    }

    /// Alias for note editing call sites that name the mutation by id.
    func update(id: UUID, note: String?) -> Task<Result<Bool, any Error>, Never> {
        updateNote(id: id, note: note)
    }

    func remove(
        id: UUID,
        session: MomentsWriteSession
    ) -> Task<Result<Bool, any Error>, Never> {
        guard isCurrent(session) else {
            return Self.rejectedTask()
        }
        return enqueue(ownerScope: session.ownerScope) { repo, scope in
            try await repo.remove(id: id, ownerScope: scope)
        }
    }

    func remove(id: UUID) -> Task<Result<Bool, any Error>, Never> {
        remove(id: id, session: currentSession())
    }

    /// Resolves the active Moment that would make `moment` a duplicate in the
    /// session's scope.
    func findDuplicate(
        of moment: Moment,
        session: MomentsWriteSession
    ) -> Task<Result<Moment?, any Error>, Never> {
        guard isCurrent(session) else {
            return Self.rejectedTask()
        }
        return enqueue(ownerScope: session.ownerScope) { repo, scope in
            try await repo.findDuplicate(of: moment, ownerScope: scope)?.moment
        }
    }

    /// Explicitly re-queues rejected rows for the session's owner scope.
    func requeueRejected(
        session: MomentsWriteSession
    ) -> Task<Result<Int, any Error>, Never> {
        guard isCurrent(session) else {
            return Self.rejectedTask()
        }
        return enqueue(ownerScope: session.ownerScope) { repo, scope in
            try await repo.requeueRejected(ownerScope: scope)
        }
    }

    func requeueRejected() -> Task<Result<Int, any Error>, Never> {
        requeueRejected(session: currentSession())
    }
}
