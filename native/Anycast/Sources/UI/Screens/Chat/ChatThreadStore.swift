import Foundation
import AnycastKit

/// Per-episode Ask AI threads, keyed by enclosure URL. Closing the sheet does
/// not clear a thread, and an in-flight request lands in it even while no
/// sheet is showing. Threads live for the app's lifetime; when constructed
/// with a `ChatRepository` each thread hydrates once from SQLite and persists
/// every UI event through its ordered writer.
@MainActor
final class ChatThreadStore {

    static let shared = ChatThreadStore()

    private var threads: [String: ChatConversation] = [:]
    private var isPurging = false
    /// Stays true after a failed purge so no thread can be created or used
    /// until a retried purge succeeds.
    private var purgeBlocked = false

    /// Test seam invoked after invalidation and before waiting on hydration/
    /// writers, allowing the interleaving to be paused deterministically.
    var purgeSuspensionForTesting: (@MainActor () async -> Void)?

    var isPurgeBlockedForTesting: Bool { isPurging || purgeBlocked }

    /// Internal so tests can use an isolated store.
    init() {}

    /// The thread for `enclosureURL`, created with `makeTransport` on first
    /// use. The first creation starts the single shared hydration when a
    /// repository is supplied; later lookups return the same conversation.
    func conversation(
        for enclosureURL: String,
        repository: ChatRepository? = nil,
        makeTransport: () -> ChatTransport
    ) -> ChatConversation {
        if isPurging || purgeBlocked {
            // Purge in progress or awaiting retry: return an unusable,
            // unregistered conversation so no new hydration or write can
            // start into the table being cleared.
            let blocked = ChatConversation(
                transport: makeTransport(),
                repository: repository,
                enclosureURL: enclosureURL
            )
            blocked.markBlockedForAccountDeletion()
            return blocked
        }
        if let existing = threads[enclosureURL] { return existing }
        let conversation = ChatConversation(
            transport: makeTransport(),
            repository: repository,
            enclosureURL: enclosureURL
        )
        threads[enclosureURL] = conversation
        if repository != nil {
            conversation.startHydration()
        }
        return conversation
    }

    /// Unified permanent-account-deletion cleanup entry: blocks new threads
    /// and sends, invalidates every active chat generation, waits for both
    /// hydration (including its ordered recovery write) and all write queues
    /// to drain, then clears the entire `chatMessage` table (including rows
    /// for episodes never loaded in this process). A failure keeps the store
    /// blocked and leaves the caller's deletion marker retryable.
    func purgeAllForAccountDeletion(database: AppDatabase) async throws {
        isPurging = true
        purgeBlocked = true
        let existing = Array(threads.values)
        for conversation in existing {
            conversation.invalidateForAccountDeletion()
        }
        if let pause = purgeSuspensionForTesting {
            await pause()
        }
        for conversation in existing {
            await conversation.waitForHydrationAndPersistence()
        }
        do {
            try await database.chatRepository().deleteAll()
        } catch {
            isPurging = false
            throw error
        }
        for conversation in existing {
            conversation.clearAfterAccountDeletion()
        }
        threads.removeAll()
        isPurging = false
        purgeBlocked = false
    }
}

/// The three fixed example questions shown on an empty thread.
enum ChatExamplePrompts {

    static let summarize = "Summarize this episode"
    static let takeaways = "What are the key takeaways?"
    static let explainNow = "Explain what I'm hearing now"

    static let all = [summarize, takeaways, explainNow]

    /// The question sent for `prompt`. "Explain what I'm hearing now" carries
    /// the current transcript line when there is one.
    static func question(for prompt: String, currentLine: String?) -> String {
        guard prompt == explainNow else { return prompt }
        let line = currentLine?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return line.isEmpty ? prompt : "Explain this part: \"\(line)\""
    }
}


/// Unified local cleanup for a server-confirmed permanent account deletion.
/// Used by the live `AccountDeletionFlow` and by `StartupSequence`'s restart
/// reconciliation hook so both paths invalidate active chat generations and
/// purge every local chat row before the deletion marker can be cleared.
@MainActor
enum AccountDeletionLocalCleanup {

    static func purgeForConfirmedDeletion(
        uid: String,
        generation: UInt64? = nil,
        database: AppDatabase,
        listeningSync: ListeningSyncController?,
        chatThreads: ChatThreadStore
    ) async throws {
        try await listeningSync?.purgeForConfirmedAccountDeletion(
            uid: uid,
            generation: generation
        )
        try await chatThreads.purgeAllForAccountDeletion(database: database)
    }
}
