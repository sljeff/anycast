import Foundation
import Testing
import UIKit
import AnycastKit
@testable import Anycast

/// Schema v10 Ask AI persistence: ordered repository writes, single-flight
/// hydration, stable streaming identity, process-interruption recovery,
/// New chat isolation/generation races, resend transaction cleanup, and the
/// unified account-deletion purge entry.
@MainActor
@Suite(.serialized)
struct ChatPersistenceTests {

    // MARK: - Scripted transport

    final class ScriptedChatTransport: ChatTransport {
        struct Request: Equatable {
            var enclosureURL: String
            var messages: [V2ChatMessage]
        }

        private struct Parked {
            var onDelta: @MainActor (String) -> Void
            var continuation: CheckedContinuation<ChatTransportOutcome, Never>
        }

        private(set) var requests: [Request] = []
        private var pending: [Parked] = []
        var autoDeltas: [String] = []
        var autoOutcome: ChatTransportOutcome?

        func streamChat(
            enclosureURL: String,
            messages: [V2ChatMessage],
            onDelta: @escaping @MainActor (String) -> Void
        ) async -> ChatTransportOutcome {
            requests.append(Request(enclosureURL: enclosureURL, messages: messages))
            if let autoOutcome {
                for chunk in autoDeltas { onDelta(chunk) }
                return autoOutcome
            }
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    pending.append(Parked(onDelta: onDelta, continuation: continuation))
                }
            } onCancel: {
                // Tests explicitly resolve parked requests after simulating a
                // late event; cancellation must not resume twice.
            }
        }

        var parkedRequests: Int { pending.count }

        func emitDelta(_ chunk: String) {
            pending.first?.onDelta(chunk)
        }

        func resolve(_ outcome: ChatTransportOutcome) {
            pending.removeFirst().continuation.resume(returning: outcome)
        }

        func waitUntilParked() async {
            for _ in 0..<10_000 where pending.isEmpty {
                await Task.yield()
            }
            #expect(!pending.isEmpty, "transport request never parked")
        }
    }

    // MARK: - Helpers

    private func makeDatabase() async throws -> (AppDatabase, URL, ChatRepository) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("chat-persistence-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try await AppDatabase.openAt(
            directory.appendingPathComponent("anycast.db"), localeIdentifier: "en_US"
        )
        return (database, directory, database.chatRepository())
    }

    private func cleanup(_ database: AppDatabase, _ directory: URL) {
        try? database.queue.close()
        try? FileManager.default.removeItem(at: directory)
    }

    private func row(
        id: UUID = UUID(),
        enclosureURL: String,
        position: Int,
        author: String = "human",
        createdAt: Int64 = 1_700_000_000_000,
        text: String,
        deliveryState: String = "sent",
        finish: String? = nil,
        finishReason: String? = nil
    ) -> ChatMessageRow {
        ChatMessageRow(
            id: id.uuidString.lowercased(),
            enclosureUrl: enclosureURL,
            position: position,
            author: author,
            createdAt: createdAt,
            text: text,
            deliveryState: deliveryState,
            finish: finish,
            finishReason: finishReason
        )
    }

    private func waitUntil(
        timeout: Duration = .seconds(5),
        _ condition: @escaping () async throws -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Timed out waiting for condition")
    }

    private static func labels(in view: UIView) -> [UILabel] {
        view.subviews.flatMap { sub -> [UILabel] in
            (sub as? UILabel).map { [$0] } ?? labels(in: sub)
        }
    }

    private static func buttons(in view: UIView) -> [UIButton] {
        view.subviews.flatMap { sub -> [UIButton] in
            (sub as? UIButton).map { [$0] } ?? buttons(in: sub)
        }
    }

    private static func textViews(in view: UIView) -> [UITextView] {
        view.subviews.flatMap { sub -> [UITextView] in
            (sub as? UITextView).map { [$0] } ?? textViews(in: sub)
        }
    }

    // MARK: - In-place finalization + relaunch

    @Test("streaming finalization keeps placeholder id/createdAt/position and restores on relaunch")
    func persistsInPlaceAndRestoresOnRelaunch() async throws {
        let (database, directory, repository) = try await makeDatabase()
        defer { cleanup(database, directory) }
        let url = "https://chat.example/ep-inplace.mp3"
        let transport = ScriptedChatTransport()
        let conversation = ChatConversation(
            transport: transport, repository: repository, enclosureURL: url
        )
        #expect(await conversation.waitForHydration())
        #expect(conversation.messages.isEmpty)

        var changes: [ChatConversation.MessagesChange] = []
        conversation.onMessagesChanged = { changes.append($0) }

        let sendTask = Task { await conversation.send("why?", enclosureURL: url) }
        await transport.waitUntilParked()
        let placeholder = conversation.messages[1]
        #expect(placeholder.id != conversation.messages[0].id)
        #expect(placeholder.streamState == .streaming)
        #expect(placeholder.finish == nil)
        #expect(placeholder.text == "", "visual '...' placeholder must not live in the model")
        try await waitUntil { try await repository.count(enclosureURL: url) == 2 }
        let preTokenRows = try await repository.loadMessages(enclosureURL: url)
        #expect(preTokenRows[1].text == "", "pre-token row persists empty text, not '...'")
        #expect(preTokenRows[1].finish == nil)
        let streamingBubble = ChatBubbleView(frame: .zero)
        streamingBubble.configure(with: placeholder)
        #expect(Self.textViews(in: streamingBubble).first?.attributedText.string == "...",
                "'...' is rendered only by the view layer")

        transport.emitDelta("the ")
        transport.emitDelta("answer")
        transport.resolve(.reply("the answer", finish: .stop, finishReason: "stop", rawFinish: "stop"))
        _ = await sendTask.result
        await conversation.waitForPersistence()

        #expect(conversation.messages.count == 2)
        #expect(conversation.messages[1].id == placeholder.id, "final reply must not mint a new UUID")
        #expect(conversation.messages[1].createdAt == placeholder.createdAt, "createdAt stays stable")
        #expect(conversation.messages[1].text == "the answer")
        #expect(conversation.messages[1].finish == "stop")
        #expect(conversation.messages[1].finishReason == "stop")
        #expect(changes == [
            .appended(count: 2),
            .updatedStreaming(index: 1),
            .updatedStreaming(index: 1),
            .replaced(index: 1),
        ])

        let rows = try await repository.loadMessages(enclosureURL: url)
        #expect(rows.count == 2)
        #expect(rows[0].position == 0 && rows[1].position == 1)
        #expect(rows[0].author == "human" && rows[0].text == "why?")
        #expect(rows[0].finish == nil && rows[0].finishReason == nil)
        #expect(rows[1].id == placeholder.id.uuidString.lowercased())
        #expect(rows[1].createdAt == Int64((placeholder.createdAt.timeIntervalSince1970 * 1_000).rounded()))
        #expect(rows[1].finish == "stop" && rows[1].finishReason == "stop")

        // Simulate a fresh process: no in-memory thread, same SQLite database.
        let relaunchedTransport = ScriptedChatTransport()
        let restored = ChatConversation(
            transport: relaunchedTransport, repository: repository, enclosureURL: url
        )
        #expect(await restored.waitForHydration())
        #expect(restored.messages.count == 2)
        #expect(restored.messages.map(\.id) == conversation.messages.map(\.id))
        #expect(restored.messages.map(\.text) == ["why?", "the answer"])
        #expect(restored.messages.map(\.streamState) == [.complete, .complete])
        #expect(restored.messages[1].finish == "stop")
        #expect(restored.messages[1].finishReason == "stop")
        #expect(relaunchedTransport.requests.isEmpty, "hydration never auto-sends a request")
    }

    @Test("two delayed streaming flushes do not coalesce across turns and partial text survives reopen")
    func delayedStreamingFlushesStayPerMessageAndSurviveReopen() async throws {
        let (database, directory, repository) = try await makeDatabase()
        defer { cleanup(database, directory) }
        let url = "https://chat.example/ep-two-turn-flush.mp3"
        let transport = ScriptedChatTransport()
        let conversation = ChatConversation(
            transport: transport, repository: repository, enclosureURL: url
        )
        #expect(await conversation.waitForHydration())

        let writerPaused = AsyncGate()
        let releaseWriter = AsyncGate()
        var pausedFirstWrite = false
        conversation.writePauseBeforeOperationForTesting = {
            if !pausedFirstWrite {
                pausedFirstWrite = true
                writerPaused.open()
                await releaseWriter.wait()
            }
        }

        // Turn A: hold the first writer before it applies, queue an A delta
        // flush, then finalize A while that flush is still waiting in the queue.
        let sendA = Task { await conversation.send("question A", enclosureURL: url) }
        await transport.waitUntilParked()
        await writerPaused.wait()
        transport.emitDelta("A partial")
        #expect(conversation.messages[1].text == "A partial")
        transport.resolve(.reply("A final", finish: .stop, finishReason: "stop", rawFinish: "stop"))
        _ = await sendA.result
        #expect(conversation.messages[1].text == "A final")
        #expect(try await repository.count(enclosureURL: url) == 0)

        // Turn B starts while A's queued flush is still blocked behind the
        // paused initial write. B's first delta arrives before A's flush runs.
        let sendB = Task { await conversation.send("question B", enclosureURL: url) }
        await transport.waitUntilParked()
        transport.emitDelta("B partial")
        #expect(conversation.messages[3].text == "B partial")
        #expect(conversation.messages[3].streamState == .streaming)
        #expect(try await repository.count(enclosureURL: url) == 0)

        // Release the queue: B has no further tokens, so only its per-message
        // scheduled flush can persist the visible partial text.
        releaseWriter.open()
        await conversation.waitForPersistence()
        let stored = try await repository.loadMessages(enclosureURL: url)
        #expect(stored.map(\.text) == ["question A", "A final", "question B", "B partial"])
        #expect(stored[3].finish == nil && stored[3].finishReason == nil)

        let reopened = ChatConversation(
            transport: ScriptedChatTransport(), repository: repository, enclosureURL: url
        )
        #expect(await reopened.waitForHydration())
        #expect(reopened.messages.map(\.text) == ["question A", "A final", "question B", "B partial"])
        #expect(reopened.messages[3].streamState == .interrupted)
        #expect(reopened.messages[3].finish == "error")
        #expect(reopened.messages[3].finishReason == "interrupted")

        // Let the still-streaming original request settle cleanly.
        transport.resolve(.reply("B partial", finish: .stop, finishReason: "stop", rawFinish: "stop"))
        _ = await sendB.result
        await conversation.waitForPersistence()
    }

    @Test("machine finish and finishReason survive relaunch for non-stop replies")
    func preservesNonStopFinishAndReasonAcrossRelaunch() async throws {
        let (database, directory, repository) = try await makeDatabase()
        defer { cleanup(database, directory) }
        let url = "https://chat.example/ep-truncated.mp3"
        let transport = ScriptedChatTransport()
        transport.autoDeltas = ["Partial"]
        transport.autoOutcome = .reply(
            "Partial", finish: .length, finishReason: "length", rawFinish: "length"
        )
        let conversation = ChatConversation(
            transport: transport, repository: repository, enclosureURL: url
        )
        await conversation.send("tell me everything", enclosureURL: url)
        await conversation.waitForPersistence()
        #expect(conversation.messages[1].streamState == .truncated(reason: "Response reached length limit"))
        #expect(conversation.messages[1].finish == "length")
        #expect(conversation.messages[1].finishReason == "length")

        let rows = try await repository.loadMessages(enclosureURL: url)
        #expect(rows[1].finish == "length")
        #expect(rows[1].finishReason == "length")

        let restored = ChatConversation(
            transport: ScriptedChatTransport(), repository: repository, enclosureURL: url
        )
        #expect(await restored.waitForHydration())
        #expect(restored.messages[1].finish == "length")
        #expect(restored.messages[1].finishReason == "length")
        #expect(restored.messages[1].streamState == .truncated(reason: "Response reached length limit"))
    }

    // MARK: - Process interruption + Retry

    @Test("reopening a nil-finish assistant row persists error and shows Answer interrupted. + Retry without auto-send")
    func processInterruptionRecoveryAndRetry() async throws {
        let (database, directory, repository) = try await makeDatabase()
        defer { cleanup(database, directory) }
        let url = "https://chat.example/ep-interrupted.mp3"
        let humanID = UUID()
        let assistantID = UUID()
        try await repository.apply(upserting: [
            row(
                id: humanID, enclosureURL: url, position: 0,
                createdAt: 1_700_000_000_000, text: "Explain the ending"
            ),
            row(
                id: assistantID, enclosureURL: url, position: 1, author: "ai",
                createdAt: 1_700_000_000_000, text: "It ends with", finish: nil, finishReason: nil
            ),
        ])

        let transport = ScriptedChatTransport()
        let conversation = ChatConversation(
            transport: transport, repository: repository, enclosureURL: url
        )
        #expect(await conversation.waitForHydration())
        #expect(transport.requests.isEmpty, "recovery must not auto-retry")
        #expect(conversation.messages.count == 2)
        #expect(conversation.messages[1].id == assistantID)
        #expect(conversation.messages[1].streamState == .interrupted)
        #expect(conversation.messages[1].finish == "error")
        #expect(conversation.messages[1].finishReason == ChatInterruption.finishReason)

        let persisted = try await repository.loadMessages(enclosureURL: url)
        #expect(persisted[1].finish == "error")
        #expect(persisted[1].finishReason == ChatInterruption.finishReason)
        #expect(persisted[1].text == "It ends with")
        #expect(persisted[1].id == assistantID.uuidString.lowercased())
        #expect(persisted[1].position == 1)

        // The bubble renders the approved copy and an actionable Retry control.
        let bubble = ChatBubbleView(frame: .zero)
        var retried = false
        bubble.onRetry = { retried = true }
        bubble.configure(with: conversation.messages[1])
        #expect(Self.labels(in: bubble).contains { $0.text == "Answer interrupted." })
        let retryButton = try #require(Self.buttons(in: bubble).first)
        #expect(!retryButton.isHidden)
        #expect(retryButton.configuration?.attributedTitle.map { String($0.characters) } == "Retry")
        retryButton.sendActions(for: .touchUpInside)
        #expect(retried)

        // Repeated relaunch still presents interrupted (marker persisted).
        let secondLaunch = ChatConversation(
            transport: ScriptedChatTransport(), repository: repository, enclosureURL: url
        )
        #expect(await secondLaunch.waitForHydration())
        #expect(secondLaunch.messages[1].streamState == .interrupted)
        #expect(secondLaunch.messages[1].finishReason == ChatInterruption.finishReason)

        // User-initiated Retry re-sends the corresponding preceding question.
        transport.autoOutcome = .reply("It ends with a twist", finish: .stop, finishReason: "stop", rawFinish: "stop")
        await conversation.retryInterrupted(messageID: assistantID, enclosureURL: url)
        await conversation.waitForPersistence()
        #expect(transport.requests.count == 1)
        #expect(transport.requests[0].messages.last == V2ChatMessage(role: .user, content: "Explain the ending"))
        #expect(conversation.messages.map(\.text) == ["Explain the ending", "It ends with a twist"])
        #expect(conversation.messages.allSatisfy { $0.id != assistantID && $0.id != humanID })

        let afterRetry = try await repository.loadMessages(enclosureURL: url)
        #expect(afterRetry.count == 2)
        #expect(afterRetry.map(\.position) == [2, 3])
        #expect(!afterRetry.contains { $0.id == assistantID.uuidString.lowercased() })
        #expect(!afterRetry.contains { $0.id == humanID.uuidString.lowercased() })
        #expect(afterRetry[1].finish == "stop")
    }

    // MARK: - Resend transaction

    @Test("failed human resend deletes the old failed row and placeholder in one transaction without duplicates")
    func failedHumanResendIsAtomicAndDeduplicated() async throws {
        let (database, directory, repository) = try await makeDatabase()
        defer { cleanup(database, directory) }
        let url = "https://chat.example/ep-resend.mp3"
        let transport = ScriptedChatTransport()
        transport.autoOutcome = .failure(.networkFailure)
        let conversation = ChatConversation(
            transport: transport, repository: repository, enclosureURL: url
        )
        await conversation.send("lost question", enclosureURL: url)
        await conversation.waitForPersistence()
        let failedID = conversation.messages[0].id
        #expect(conversation.messages.map(\.deliveryState) == [.failed])
        let failedRows = try await repository.loadMessages(enclosureURL: url)
        #expect(failedRows.count == 1, "placeholder row must be removed with the failure")
        #expect(failedRows[0].id == failedID.uuidString.lowercased())
        #expect(failedRows[0].deliveryState == "failed")

        transport.autoOutcome = .reply("recovered", finish: .stop, finishReason: "stop", rawFinish: "stop")
        await conversation.resend(messageID: failedID, enclosureURL: url)
        await conversation.waitForPersistence()
        #expect(conversation.messages.map(\.text) == ["lost question", "recovered"])
        #expect(conversation.messages.map(\.deliveryState) == [.sent, .sent])
        #expect(conversation.messages[0].id != failedID)

        let rows = try await repository.loadMessages(enclosureURL: url)
        #expect(rows.count == 2)
        #expect(!rows.contains { $0.id == failedID.uuidString.lowercased() },
                "old failed row is deleted in the resend transaction")
        #expect(rows.map(\.text) == ["lost question", "recovered"])
        #expect(rows.map(\.position) == [2, 3])
    }

    // MARK: - New chat / generation race / multi-episode isolation

    @Test("New chat only deletes its episode and a late generation cannot recreate rows")
    func newChatIsolatesEpisodeAndDropsLateEvents() async throws {
        let (database, directory, repository) = try await makeDatabase()
        defer { cleanup(database, directory) }
        let urlA = "https://chat.example/ep-a.mp3"
        let urlB = "https://chat.example/ep-b.mp3"

        // Episode B has a completed thread.
        let transportB = ScriptedChatTransport()
        transportB.autoOutcome = .reply("B answer", finish: .stop, finishReason: "stop", rawFinish: "stop")
        let conversationB = ChatConversation(
            transport: transportB, repository: repository, enclosureURL: urlB
        )
        await conversationB.send("B question", enclosureURL: urlB)
        await conversationB.waitForPersistence()

        // Episode A is streaming; New chat happens mid-flight.
        let transportA = ScriptedChatTransport()
        let conversationA = ChatConversation(
            transport: transportA, repository: repository, enclosureURL: urlA
        )
        let sendTask = Task { await conversationA.send("A question", enclosureURL: urlA) }
        await transportA.waitUntilParked()
        try await waitUntil { try await repository.count(enclosureURL: urlA) == 2 }

        conversationA.clear()
        await conversationA.waitForPersistence()
        #expect(conversationA.messages.isEmpty)
        #expect(try await repository.count(enclosureURL: urlA) == 0)
        #expect(try await repository.count(enclosureURL: urlB) == 2, "other episode is untouched")

        // Late delta and terminal reply from the old generation are dropped.
        transportA.emitDelta("late delta")
        #expect(conversationA.messages.isEmpty)
        transportA.resolve(.reply("late answer", finish: .stop, finishReason: "stop", rawFinish: "stop"))
        _ = await sendTask.result
        await conversationA.waitForPersistence()
        #expect(conversationA.messages.isEmpty)
        #expect(try await repository.count(enclosureURL: urlA) == 0)

        // Relaunch: A is empty, B restores intact.
        let restoredA = ChatConversation(
            transport: ScriptedChatTransport(), repository: repository, enclosureURL: urlA
        )
        #expect(await restoredA.waitForHydration())
        #expect(restoredA.messages.isEmpty)
        let restoredB = ChatConversation(
            transport: ScriptedChatTransport(), repository: repository, enclosureURL: urlB
        )
        #expect(await restoredB.waitForHydration())
        #expect(restoredB.messages.map(\.text) == ["B question", "B answer"])
    }

    // MARK: - Hydration failure

    @Test("hydration failure is not an empty writable thread and blocks send/resend")
    func hydrationFailureBlocksMutations() async throws {
        let (database, directory, repository) = try await makeDatabase()
        defer { cleanup(database, directory) }
        let url = "https://chat.example/ep-load-failure.mp3"
        try await database.queue.write { db in
            try db.execute(sql: "DROP TABLE chatMessage")
        }
        let transport = ScriptedChatTransport()
        transport.autoOutcome = .reply("should not send")
        let conversation = ChatConversation(
            transport: transport, repository: repository, enclosureURL: url
        )
        #expect(await conversation.waitForHydration() == false)
        #expect(conversation.hydrationState == .failed)
        #expect(conversation.persistenceError != nil)

        await conversation.send("blocked", enclosureURL: url)
        await conversation.resend(messageID: UUID(), enclosureURL: url)
        #expect(transport.requests.isEmpty)
        #expect(conversation.messages.isEmpty)
        #expect(conversation.hydrationState == .failed, "must not fall back to an empty thread")
    }

    // MARK: - Thread store single-flight hydration

    @Test("thread store shares one hydrated conversation and persists across stores")
    func threadStoreSingleFlightHydration() async throws {
        let (database, directory, repository) = try await makeDatabase()
        defer { cleanup(database, directory) }
        let url = "https://chat.example/ep-store.mp3"
        try await repository.apply(upserting: [
            row(enclosureURL: url, position: 0, text: "old question"),
            row(enclosureURL: url, position: 1, author: "ai", text: "old answer", finish: "stop", finishReason: "stop"),
        ])

        let store = ChatThreadStore()
        let transport = ScriptedChatTransport()
        let first = store.conversation(for: url, repository: repository) { transport }
        let second = store.conversation(for: url, repository: repository) {
            Issue.record("must not rebuild conversation")
            return transport
        }
        #expect(first === second)

        // Sending immediately waits for hydration and includes restored history.
        let sendTask = Task { await first.send("new question", enclosureURL: url) }
        await transport.waitUntilParked()
        #expect(transport.requests.count == 1)
        #expect(transport.requests[0].messages == [
            V2ChatMessage(role: .user, content: "old question"),
            V2ChatMessage(role: .assistant, content: "old answer"),
            V2ChatMessage(role: .user, content: "new question"),
        ])
        transport.resolve(.reply("new answer", finish: .stop, finishReason: "stop", rawFinish: "stop"))
        _ = await sendTask.result
        await first.waitForPersistence()
        #expect(try await repository.count(enclosureURL: url) == 4)

        // A separate process-facing store only sees SQLite (no shared memory).
        let otherStore = ChatThreadStore()
        let otherTransport = ScriptedChatTransport()
        let other = otherStore.conversation(for: url, repository: repository) { otherTransport }
        #expect(await other.waitForHydration())
        #expect(other.messages.map(\.text) == ["old question", "old answer", "new question", "new answer"])
        #expect(otherTransport.requests.isEmpty)
    }

    // MARK: - Unified account-deletion purge

    @Test("unified deletion purge invalidates active generations and clears loaded and unloaded episodes")
    func purgeAllInvalidatesActiveGenerationAndUnloadedRows() async throws {
        let (database, directory, repository) = try await makeDatabase()
        defer { cleanup(database, directory) }
        let urlA = "https://chat.example/ep-purge-a.mp3"
        let urlB = "https://chat.example/ep-purge-b.mp3"

        // Episode B is never loaded into memory.
        try await repository.apply(upserting: [
            row(enclosureURL: urlB, position: 0, text: "unloaded question"),
            row(enclosureURL: urlB, position: 1, author: "ai", text: "unloaded answer", finish: "stop", finishReason: "stop"),
        ])

        let store = ChatThreadStore()
        let transportA = ScriptedChatTransport()
        let conversationA = store.conversation(for: urlA, repository: repository) { transportA }
        let sendTask = Task { await conversationA.send("active question", enclosureURL: urlA) }
        await transportA.waitUntilParked()
        try await waitUntil { try await repository.count(enclosureURL: urlA) == 2 }

        try await AccountDeletionLocalCleanup.purgeForConfirmedDeletion(
            uid: "uid-delete",
            database: database,
            listeningSync: nil,
            chatThreads: store
        )
        #expect(try await repository.count() == 0, "entire table cleared including unloaded episode")
        #expect(conversationA.messages.isEmpty)

        // Resolve the parked stream from the invalidated generation: it must
        // not recreate rows in memory or SQLite.
        transportA.emitDelta("late")
        transportA.resolve(.reply("late reply"))
        _ = await sendTask.result
        await conversationA.waitForPersistence()
        #expect(conversationA.messages.isEmpty)
        #expect(try await repository.count() == 0)

        let reopened = ChatConversation(
            transport: ScriptedChatTransport(), repository: repository, enclosureURL: urlB
        )
        #expect(await reopened.waitForHydration())
        #expect(reopened.messages.isEmpty)
    }

    // MARK: - Review fixes: terminal mapping, clear failure, purge isolation, timestamps

    @Test("terminal mapping is identical live and after relaunch, including stop + content_filter")
    func terminalMappingMatchesAcrossLiveAndRestored() async throws {
        let (database, directory, repository) = try await makeDatabase()
        defer { cleanup(database, directory) }
        let url = "https://chat.example/ep-filtered.mp3"
        let transport = ScriptedChatTransport()
        transport.autoOutcome = .reply(
            "Filtered partial", finish: .stop, finishReason: "content_filter", rawFinish: "stop"
        )
        let conversation = ChatConversation(
            transport: transport, repository: repository, enclosureURL: url
        )
        await conversation.send("question", enclosureURL: url)
        await conversation.waitForPersistence()

        #expect(conversation.messages[1].finish == "stop")
        #expect(conversation.messages[1].finishReason == "content_filter")
        #expect(conversation.messages[1].streamState == .truncated(reason: "Response filtered"))
        let stored = try await repository.loadMessages(enclosureURL: url)
        #expect(stored[1].finish == "stop")
        #expect(stored[1].finishReason == "content_filter")

        let restored = ChatConversation(
            transport: ScriptedChatTransport(), repository: repository, enclosureURL: url
        )
        #expect(await restored.waitForHydration())
        #expect(restored.messages[1].streamState == .truncated(reason: "Response filtered"))
    }

    @Test("pre-token process loss restores empty text and a follow-up never sends '...' to the model")
    func preTokenProcessLossFollowUpExcludesPlaceholder() async throws {
        let (database, directory, repository) = try await makeDatabase()
        defer { cleanup(database, directory) }
        let url = "https://chat.example/ep-pre-token.mp3"
        let humanID = UUID()
        let assistantID = UUID()
        try await repository.apply(upserting: [
            row(id: humanID, enclosureURL: url, position: 0, text: "First question"),
            row(
                id: assistantID, enclosureURL: url, position: 1, author: "ai",
                text: "", finish: nil, finishReason: nil
            ),
        ])
        let transport = ScriptedChatTransport()
        transport.autoOutcome = .reply("Follow-up answer", finish: .stop, finishReason: "stop", rawFinish: "stop")
        let conversation = ChatConversation(
            transport: transport, repository: repository, enclosureURL: url
        )
        #expect(await conversation.waitForHydration())
        #expect(transport.requests.isEmpty)
        #expect(conversation.messages[1].streamState == .interrupted)
        #expect(conversation.messages[1].text == "")

        await conversation.send("Follow-up question", enclosureURL: url)
        await conversation.waitForPersistence()
        #expect(transport.requests.count == 1)
        let sent = transport.requests[0].messages
        #expect(!sent.contains { $0.content == "..." }, "'...' must never be sent as history")
        #expect(sent.allSatisfy { !$0.content.isEmpty })
        #expect(sent.contains { $0.content == "First question" })
        #expect(sent.contains { $0.content == "Follow-up question" })

        let stored = try await repository.loadMessages(enclosureURL: url)
        #expect(stored.count == 4)
        #expect(stored[1].id == assistantID.uuidString.lowercased())
        #expect(stored[1].text == "")
        #expect(stored[1].finish == "error")
    }

    @Test("failed New chat DELETE restores history, blocks sends, and recovers on a successful retry")
    func clearDeleteFailureBlocksSendsAndRecovers() async throws {
        let (database, directory, repository) = try await makeDatabase()
        defer { cleanup(database, directory) }
        let url = "https://chat.example/ep-clear-failure.mp3"
        let transport = ScriptedChatTransport()
        transport.autoOutcome = .reply("old answer", finish: .stop, finishReason: "stop", rawFinish: "stop")
        let conversation = ChatConversation(
            transport: transport, repository: repository, enclosureURL: url
        )
        await conversation.send("old question", enclosureURL: url)
        await conversation.waitForPersistence()
        #expect(try await repository.count(enclosureURL: url) == 2)
        let requestsBefore = transport.requests.count

        try await database.queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_chat_clear_delete
                BEFORE DELETE ON chatMessage
                BEGIN
                  SELECT RAISE(ABORT, 'forced clear delete failure');
                END
                """)
        }
        conversation.clear()
        // Immediately try to send while the DELETE is pending; it must not
        // reach the transport or write into the un-cleared thread.
        await conversation.send("new question", enclosureURL: url)
        await conversation.waitForPersistence()

        #expect(conversation.clearFailure != nil)
        #expect(conversation.persistenceError != nil)
        #expect(conversation.canInteract == false)
        #expect(conversation.messages.map(\.text) == ["old question", "old answer"])
        #expect(transport.requests.count == requestsBefore, "send while clearing must be blocked")
        #expect(try await repository.count(enclosureURL: url) == 2)

        // Sending after the failure is still blocked.
        transport.autoOutcome = .reply("should not send", finish: .stop, finishReason: "stop", rawFinish: "stop")
        await conversation.send("blocked after failure", enclosureURL: url)
        #expect(transport.requests.count == requestsBefore)
        #expect(try await repository.count(enclosureURL: url) == 2)

        // Reopening before retry still shows only the original history.
        let reopenedBefore = ChatConversation(
            transport: ScriptedChatTransport(), repository: repository, enclosureURL: url
        )
        #expect(await reopenedBefore.waitForHydration())
        #expect(reopenedBefore.messages.map(\.text) == ["old question", "old answer"])

        // Remove the failure and retry New chat: the DELETE succeeds and the
        // thread becomes usable again.
        try await database.queue.write { db in
            try db.execute(sql: "DROP TRIGGER fail_chat_clear_delete")
        }
        conversation.clear()
        await conversation.waitForPersistence()
        #expect(conversation.clearFailure == nil)
        #expect(conversation.canInteract)
        #expect(conversation.messages.isEmpty)
        #expect(try await repository.count(enclosureURL: url) == 0)

        transport.autoOutcome = .reply("fresh answer", finish: .stop, finishReason: "stop", rawFinish: "stop")
        await conversation.send("fresh question", enclosureURL: url)
        await conversation.waitForPersistence()
        #expect(conversation.messages.map(\.text) == ["fresh question", "fresh answer"])
        #expect(try await repository.count(enclosureURL: url) == 2)

        let reopened = ChatConversation(
            transport: ScriptedChatTransport(), repository: repository, enclosureURL: url
        )
        #expect(await reopened.waitForHydration())
        #expect(reopened.messages.map(\.text) == ["fresh question", "fresh answer"])
    }

    @Test("purge waits for a paused hydration recovery write and leaves no residual rows")
    func purgeWaitsForPausedHydrationRecoveryAndLeavesNoResidual() async throws {
        let (database, directory, repository) = try await makeDatabase()
        defer { cleanup(database, directory) }
        let url = "https://chat.example/ep-interleaved.mp3"
        let humanID = UUID()
        let assistantID = UUID()
        try await repository.apply(upserting: [
            row(id: humanID, enclosureURL: url, position: 0, text: "Question"),
            row(
                id: assistantID, enclosureURL: url, position: 1, author: "ai",
                text: "Partial", finish: nil, finishReason: nil
            ),
        ])

        let store = ChatThreadStore()
        let transport = ScriptedChatTransport()
        let conversation = store.conversation(for: url, repository: repository) { transport }
        let reachedApply = AsyncGate()
        let releaseApply = AsyncGate()
        conversation.hydrationRecoveryPauseBeforeApplyForTesting = {
            reachedApply.open()
            await releaseApply.wait()
        }
        await reachedApply.wait()
        #expect(conversation.isAccountDeletionBlocked == false)

        let purgeTask = Task {
            try await store.purgeAllForAccountDeletion(database: database)
        }
        try await waitUntil {
            conversation.isAccountDeletionBlocked && store.isPurgeBlockedForTesting
        }
        // The recovery write is paused inside the ordered writer; purge must
        // still be waiting, so the rows have not been cleared yet.
        #expect(try await repository.count(enclosureURL: url) == 2)

        // Old references and new conversations are blocked while purging.
        transport.autoOutcome = .reply("blocked")
        await conversation.send("blocked old ref", enclosureURL: url)
        #expect(transport.requests.isEmpty)
        let blockedTransport = ScriptedChatTransport()
        blockedTransport.autoOutcome = .reply("blocked")
        let newURL = "https://chat.example/ep-new-during-purge.mp3"
        let blocked = store.conversation(for: newURL, repository: repository) { blockedTransport }
        #expect(blocked.isAccountDeletionBlocked)
        #expect(await blocked.waitForHydration() == false)
        await blocked.send("blocked new ref", enclosureURL: newURL)
        #expect(blockedTransport.requests.isEmpty)
        #expect(try await repository.count(enclosureURL: newURL) == 0)

        releaseApply.open()
        try await purgeTask.value
        #expect(try await repository.count() == 0, "recovery write must not survive purge")
        #expect(conversation.messages.isEmpty)
        #expect(blocked.messages.isEmpty)
        #expect(conversation.isAccountDeletionBlocked, "old reference stays unusable")
        #expect(!store.isPurgeBlockedForTesting)

        let reopened = store.conversation(for: url, repository: repository) {
            ScriptedChatTransport()
        }
        #expect(await reopened.waitForHydration())
        #expect(reopened.messages.isEmpty)
    }

    @Test("purge skips a hydration recovery write invalidated while paused before enqueue")
    func purgeSkipsInvalidatedHydrationRecoveryBeforeEnqueue() async throws {
        let (database, directory, repository) = try await makeDatabase()
        defer { cleanup(database, directory) }
        let url = "https://chat.example/ep-interleaved-before-enqueue.mp3"
        try await repository.apply(upserting: [
            row(enclosureURL: url, position: 0, text: "Question"),
            row(
                enclosureURL: url, position: 1, author: "ai",
                text: "Partial", finish: nil, finishReason: nil
            ),
        ])
        let store = ChatThreadStore()
        let conversation = store.conversation(for: url, repository: repository) {
            ScriptedChatTransport()
        }
        let reached = AsyncGate()
        let release = AsyncGate()
        conversation.hydrationRecoveryPauseBeforeEnqueueForTesting = {
            reached.open()
            await release.wait()
        }
        await reached.wait()

        let purgeTask = Task {
            try await store.purgeAllForAccountDeletion(database: database)
        }
        try await waitUntil {
            conversation.isAccountDeletionBlocked && store.isPurgeBlockedForTesting
        }
        release.open()
        try await purgeTask.value
        #expect(try await repository.count() == 0)
        #expect(conversation.messages.isEmpty)
    }

    @Test("restored assistant message keeps clickable inline timestamp links")
    func restoredTimestampLinksAreClickable() async throws {
        let (database, directory, repository) = try await makeDatabase()
        defer { cleanup(database, directory) }
        let url = "https://chat.example/ep-timestamp.mp3"
        try await repository.apply(upserting: [
            row(enclosureURL: url, position: 0, text: "When is the twist?"),
            row(
                enclosureURL: url, position: 1, author: "ai",
                text: "The twist lands at 08:15 in the episode.",
                finish: "stop", finishReason: "stop"
            ),
        ])
        let conversation = ChatConversation(
            transport: ScriptedChatTransport(), repository: repository, enclosureURL: url
        )
        #expect(await conversation.waitForHydration())
        #expect(conversation.messages.count == 2)

        let bubble = ChatBubbleView(frame: .zero)
        var jumpedTo: Int?
        bubble.onJump = { jumpedTo = $0 }
        bubble.configure(with: conversation.messages[1])
        let textView = try #require(Self.textViews(in: bubble).first)
        let attributed = textView.attributedText
        var timestampURL: URL?
        attributed?.enumerateAttribute(
            .link,
            in: NSRange(location: 0, length: attributed?.length ?? 0)
        ) { value, _, _ in
            if let url = value as? URL,
               EpisodeChapters.seekTarget(of: url) != nil {
                timestampURL = url
            }
        }
        let link = try #require(timestampURL, "restored reply must keep its timestamp link")
        #expect(bubble.handleLink(link))
        #expect(jumpedTo == 495_000, "tapping 08:15 seeks to 08:15")
    }

}


/// Main-actor gate for deterministic pause/resume ordering in persistence
/// interleaving tests.
@MainActor
private final class AsyncGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var opened = false

    func wait() async {
        if opened { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        guard !opened else { return }
        opened = true
        let pending = waiters
        waiters.removeAll()
        for continuation in pending {
            continuation.resume()
        }
    }
}
