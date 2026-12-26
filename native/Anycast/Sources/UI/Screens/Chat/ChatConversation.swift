import Foundation
import AnycastKit

/// Local sentinel persisted in `finishReason` for an assistant row whose
/// process died while `finish` was still NULL. The machine `finish` itself is
/// always `"error"`; this marker only distinguishes a process interruption
/// from an in-process transport error so the interrupted copy/Retry survives
/// repeated relaunches.
nonisolated enum ChatInterruption {
    static let finish = "error"
    static let finishReason = "interrupted"
    static let note = "Answer interrupted."
}

/// One text message in the conversation: id, author ('human'/'ai'), creation
/// time, text, delivery state, machine finish state, and streaming status.
struct ChatMessage: Equatable, Sendable {
    enum Author: String, Sendable {
        case human
        case ai
    }

    /// Only human messages ever fail; AI messages are always `.sent`.
    enum DeliveryState: String, Sendable {
        case sent
        case failed
    }

    /// Lifecycle of an assistant message during/after SSE streaming.
    enum StreamState: Equatable, Sendable {
        case complete
        case streaming
        case truncated(reason: String)
        /// Assistant row recovered after process loss with `finish == nil`.
        case interrupted
    }

    let id: UUID
    let author: Author
    let createdAt: Date
    var text: String
    var deliveryState: DeliveryState = .sent
    /// Raw machine `finish` (`stop`/`length`/`idle_timeout`/`total_deadline`/
    /// `aborted`/`error`, or the server's finish kind); nil while generating.
    var finish: String? = nil
    /// Optional upstream `finish_reason`, or the local `interrupted` marker.
    var finishReason: String? = nil
    var streamState: StreamState = .complete
}

/// Terminal reason reported by `/api/v2/subtitles/chat` SSE `finish` frame
/// (or local cancellation).
nonisolated enum ChatFinishReason: Equatable, Sendable {
    case stop
    case length
    case contentFilter
    case idleTimeout
    case totalTimeout
    case aborted
    case error
    case other(String)

    init(serverKind: String, finishReason: String? = nil) {
        if serverKind == "content_filter" || finishReason == "content_filter" {
            self = .contentFilter
            return
        }
        switch serverKind {
        case "stop": self = .stop
        case "length": self = .length
        case "idle_timeout": self = .idleTimeout
        case "total_deadline", "total_timeout": self = .totalTimeout
        case "aborted": self = .aborted
        case "error": self = .error
        default: self = .other(serverKind)
        }
    }

    /// Canonical machine finish used when the transport did not provide a
    /// raw server kind (for example scripted tests or local cancellation).
    var finishCode: String {
        switch self {
        case .stop: return "stop"
        case .length: return "length"
        case .contentFilter: return "content_filter"
        case .idleTimeout: return "idle_timeout"
        case .totalTimeout: return "total_deadline"
        case .aborted: return "aborted"
        case .error: return "error"
        case .other(let kind): return kind
        }
    }

    /// Honest footer note displayed beneath a partial reply when streaming did
    /// not finish with `"stop"`.
    var truncatedNote: String? {
        switch self {
        case .stop: return nil
        case .length: return "Response reached length limit"
        case .contentFilter: return "Response filtered"
        case .idleTimeout, .totalTimeout: return "Response timed out"
        case .aborted: return "Stopped"
        case .error, .other: return "Response interrupted"
        }
    }
}

/// How a failed request must surface (K8: an error is NEVER inserted as an
/// AI message).
enum ChatErrorPresentation: Equatable, Sendable {
    case loginRequired                              // 401 → login sheet
    case errorMessage(String)                       // structured V2 / 403 / 429 message
    case errorBody(status: Int, body: String)       // any other non-2xx
    case networkFailure                             // transport-level error
}

/// Outcome of one streaming chat request, transport errors already folded in.
enum ChatTransportOutcome: Sendable {
    case reply(
        String,
        finish: ChatFinishReason = .stop,
        finishReason: String? = nil,
        rawFinish: String? = nil
    )
    case failure(ChatErrorPresentation)
}

extension ChatTransportOutcome: Equatable {
    static func == (lhs: ChatTransportOutcome, rhs: ChatTransportOutcome) -> Bool {
        switch (lhs, rhs) {
        case let (.reply(lhsText, lhsFinish, _, _), .reply(rhsText, rhsFinish, _, _)):
            return lhsText == rhsText && lhsFinish == rhsFinish
        case let (.failure(lhsError), .failure(rhsError)):
            return lhsError == rhsError
        default:
            return false
        }
    }
}

/// Injected chat API so the conversation state machine (and its tests)
/// never touches the network.
@MainActor
protocol ChatTransport: AnyObject {
    func streamChat(
        enclosureURL: String,
        messages: [V2ChatMessage],
        onDelta: @escaping @MainActor (String) -> Void
    ) async -> ChatTransportOutcome
}

/// Production transport: forwards to `APIClient.streamChatV2` (SSE) and folds
/// V2 errors and transport errors into `ChatTransportOutcome`.
@MainActor
final class APIClientChatTransport: ChatTransport {

    private let api: APIClient

    init(api: APIClient) {
        self.api = api
    }

    func streamChat(
        enclosureURL: String,
        messages: [V2ChatMessage],
        onDelta: @escaping @MainActor (String) -> Void
    ) async -> ChatTransportOutcome {
        nonisolated final class StreamCollector: @unchecked Sendable {
            private let lock = NSLock()
            private var text = ""
            private var finish: ChatFinishReason = .stop
            private var rawFinish: String?
            private var finishReason: String?

            nonisolated init() {}

            nonisolated func append(_ chunk: String) {
                lock.lock()
                text += chunk
                lock.unlock()
            }

            nonisolated func setFinish(kind: String, reason: String?) {
                lock.lock()
                finish = ChatFinishReason(serverKind: kind, finishReason: reason)
                rawFinish = kind
                finishReason = reason
                lock.unlock()
            }

            nonisolated func snapshot() -> (
                text: String, finish: ChatFinishReason, finishReason: String?, rawFinish: String?
            ) {
                lock.lock()
                defer { lock.unlock() }
                return (text, finish, finishReason, rawFinish)
            }
        }

        let collector = StreamCollector()
        do {
            try await api.streamChatV2(
                enclosureURL: enclosureURL,
                messages: messages
            ) { event in
                switch event {
                case .delta(let chunk):
                    collector.append(chunk)
                    await MainActor.run { onDelta(chunk) }
                case .finish(let kind, let reason):
                    collector.setFinish(kind: kind, reason: reason)
                }
            }
            let result = collector.snapshot()
            return .reply(
                result.text,
                finish: result.finish,
                finishReason: result.finishReason,
                rawFinish: result.rawFinish
            )
        } catch let error as V2Error {
            return .failure(Self.presentation(for: error))
        } catch HTTPClient.ClientError.cancelled {
            let result = collector.snapshot()
            return .reply(
                result.text,
                finish: .aborted,
                finishReason: result.finishReason,
                rawFinish: "aborted"
            )
        } catch is CancellationError {
            let result = collector.snapshot()
            return .reply(
                result.text,
                finish: .aborted,
                finishReason: result.finishReason,
                rawFinish: "aborted"
            )
        } catch {
            let result = collector.snapshot()
            if !result.text.isEmpty {
                return .reply(
                    result.text,
                    finish: .error,
                    finishReason: result.finishReason,
                    rawFinish: "error"
                )
            }
            return .failure(.networkFailure)
        }
    }

    private static func presentation(for error: V2Error) -> ChatErrorPresentation {
        if error.isUnauthorized {
            return .loginRequired
        }
        if !error.message.isEmpty {
            return .errorMessage(error.message)
        }
        return .errorBody(status: error.status, body: error.code)
    }
}

/// Carries the result of one awaited ordered writer operation back to its
/// caller on the main actor.
@MainActor
private final class ChatWriteOutcome {
    var error: Error?
}

/// The message-list state machine for Ask AI over V2 SSE streaming:
/// send → append user message → build chronological V2 `messages[]` (up to 30
/// turns / 16k chars) → append `"..."` streaming placeholder → stream SSE
/// deltas in place → finalize the same message in place with honest finish
/// indicator (or remove placeholder and mark the user message failed on
/// pre-stream errors, K8).
///
/// When a `ChatRepository` is attached, messages/events are persisted through
/// one ordered writer per conversation. Hydration is single-flight; sending,
/// example prompts, and resend stay gated until it succeeds.
@MainActor
final class ChatConversation {

    /// Limits enforced by `POST /api/v2/subtitles/chat`.
    static let maxV2Messages = 30
    static let maxV2MessageChars = 4_000
    static let maxV2TotalChars = 16_000

    enum PersistenceError: Error, Equatable, Sendable {
        case invalidStoredRow
    }

    enum HydrationState: Equatable, Sendable {
        case idle
        case loading
        case loaded
        case failed
    }

    /// Granular change events the collection view animates on.
    enum MessagesChange: Equatable {
        case appended(count: Int)
        case updatedStreaming(index: Int)
        case replaced(index: Int)
        case removed(index: Int)
        case cleared
    }

    /// resolveUser parity (lib/pages/chat.dart): 'human' → "You",
    /// anything else → "AI".
    static func displayName(for author: ChatMessage.Author) -> String {
        author == .human ? "You" : "AI"
    }

    /// Clips `text` on `Character` boundaries so its UTF-16 code-unit count
    /// never exceeds `maxUnits` (matching JS `String.prototype.length` on the
    /// backend without splitting surrogate pairs or grapheme clusters).
    static func clipUTF16(_ text: String, maxUnits: Int) -> String {
        guard text.utf16.count > maxUnits else { return text }
        var result = ""
        result.reserveCapacity(min(text.utf8.count, maxUnits * 2))
        var units = 0
        for character in text {
            let charUnits = character.utf16.count
            if units + charUnits > maxUnits { break }
            result.append(character)
            units += charUnits
        }
        return result
    }

    /// Builds standard chronological `{role, content}` turns for V2 chat:
    /// - excludes failed human messages and empty placeholders;
    /// - caps each turn to 4,000 UTF-16 code units;
    /// - keeps the newest turns fitting within 30 turns and 16,000 total UTF-16
    ///   code units (always retaining the final user question).
    static func buildV2Messages(from messages: [ChatMessage]) -> [V2ChatMessage] {
        let eligible: [V2ChatMessage] = messages.compactMap { message in
            guard message.deliveryState == .sent else { return nil }
            guard message.streamState != .streaming else { return nil }
            let clipped = Self.clipUTF16(message.text, maxUnits: maxV2MessageChars)
            guard !clipped.isEmpty else { return nil }
            let role: V2ChatMessage.Role = message.author == .human ? .user : .assistant
            return V2ChatMessage(role: role, content: clipped)
        }
        guard !eligible.isEmpty else { return [] }

        var selected: [V2ChatMessage] = []
        var totalUTF16Units = 0
        for turn in eligible.reversed() {
            guard selected.count < maxV2Messages else { break }
            let turnUnits = turn.content.utf16.count
            if !selected.isEmpty && (totalUTF16Units + turnUnits) > maxV2TotalChars {
                break
            }
            selected.append(turn)
            totalUTF16Units += turnUnits
        }
        selected.reverse()
        // Backend requires the payload to end with a user turn.
        while selected.last?.role == .assistant {
            selected.removeLast()
        }
        return selected
    }

    private(set) var messages: [ChatMessage] = []
    private(set) var isLoading = false {
        didSet {
            if isLoading != oldValue { onLoadingChanged?(isLoading) }
        }
    }
    private(set) var hydrationState: HydrationState

    private let transport: ChatTransport
    private let repository: ChatRepository?
    private let threadEnclosureURL: String?

    /// The streaming AI message currently being populated.
    private var currentAiMessageID: UUID?

    /// Active streaming task so `stopStreaming()` / `clear()` cancels the
    /// underlying HTTP stream immediately.
    private var activeStreamTask: Task<ChatTransportOutcome, Never>?

    /// Bumped by `clear()` or account deletion; a response landing after a
    /// clear is dropped and can never write rows back.
    private var generation = 0

    /// Stable thread order assignment (zero-based, contiguous for new rows).
    private var positions: [UUID: Int] = [:]
    private var nextPosition = 0

    /// Serialized database writer; every mutation is chained off the previous
    /// write so UI-event order is preserved and terminal states follow deltas.
    private var writeTail: Task<Void, Never>?
    private var writeRevision = 0

    /// Per-assistant-message coalescing state: at most one scheduled flush per
    /// streaming message. A flush clears only its own id before writing the
    /// newest in-memory text for that message; terminal/clear invalidation
    /// removes the id as well.
    private var streamingFlushesPending = Set<UUID>()
    private var hydrationTask: Task<Void, Never>?

    private(set) var persistenceError: Error?
    /// Set once account-deletion invalidation reaches this conversation; the
    /// old reference can never hydrate a new thread or write again.
    private(set) var isAccountDeletionBlocked = false
    /// Non-nil after a New chat DELETE failed; messages are restored from the
    /// last known snapshot and further sends/resends are blocked until a
    /// retried `clear()` succeeds.
    private(set) var clearFailure: Error?
    private(set) var isClearingThread = false

    private var canMutateWithoutHydration: Bool {
        !isAccountDeletionBlocked && clearFailure == nil && !isClearingThread
    }

    /// Whether user mutations (send, resend, retry) are currently allowed.
    var canInteract: Bool {
        hydrationState == .loaded
            && !isAccountDeletionBlocked
            && clearFailure == nil
            && !isClearingThread
    }

    /// Test seams that pause hydration recovery around the ordered writer so
    /// tests can interleave account-deletion purge deterministically.
    var hydrationRecoveryPauseBeforeEnqueueForTesting: (@MainActor () async -> Void)?
    var hydrationRecoveryPauseBeforeApplyForTesting: (@MainActor () async -> Void)?
    /// Invoked by the ordered writer before each operation so tests can hold
    /// the queue and interleave streaming deltas with pending flushes.
    var writePauseBeforeOperationForTesting: (@MainActor () async -> Void)?

    /// K8 error surface: fires only when the placeholder has been removed;
    /// never carries message content.
    var onError: ((ChatErrorPresentation) -> Void)?
    var onMessagesChanged: ((MessagesChange) -> Void)?
    var onLoadingChanged: ((Bool) -> Void)?
    var onHydrationChanged: ((HydrationState) -> Void)?
    var onPersistenceError: ((Error) -> Void)?

    /// The newest message that failed to send, if any.
    var lastFailedMessage: ChatMessage? {
        messages.last { $0.author == .human && $0.deliveryState == .failed }
    }

    init(
        transport: ChatTransport,
        repository: ChatRepository? = nil,
        enclosureURL: String? = nil
    ) {
        self.transport = transport
        self.repository = repository
        self.threadEnclosureURL = enclosureURL
        self.hydrationState = (repository != nil && enclosureURL != nil) ? .idle : .loaded
    }

    // MARK: - Hydration

    /// Starts the single shared load for this thread. Safe to call repeatedly.
    func startHydration() {
        guard !isAccountDeletionBlocked else { return }
        guard let repository, let enclosureURL = threadEnclosureURL else {
            hydrationState = .loaded
            return
        }
        guard hydrationTask == nil, hydrationState == .idle else { return }
        hydrationState = .loading
        onHydrationChanged?(.loading)
        let generationAtStart = generation
        hydrationTask = Task { @MainActor [weak self] in
            await self?.performHydration(
                repository: repository,
                enclosureURL: enclosureURL,
                generationAtStart: generationAtStart
            )
        }
    }

    /// Waits for hydration to finish. Returns false when loading failed (the
    /// thread must not be treated as an empty, writable conversation).
    @discardableResult
    func waitForHydration() async -> Bool {
        if isAccountDeletionBlocked { return false }
        if hydrationState == .loaded { return true }
        if hydrationState == .failed { return false }
        if hydrationTask == nil { startHydration() }
        await hydrationTask?.value
        return hydrationState == .loaded
    }

    /// Single terminal-state mapping used by both live finalization and
    /// restored history so `stop + content_filter` (and every other finish
    /// combination) presents identically after relaunch.
    static func terminalStreamState(
        finish: String,
        finishReason: String?
    ) -> ChatMessage.StreamState {
        if finish == ChatInterruption.finish,
           finishReason == ChatInterruption.finishReason {
            return .interrupted
        }
        let reason = ChatFinishReason(serverKind: finish, finishReason: finishReason)
        if let note = reason.truncatedNote {
            return .truncated(reason: note)
        }
        return .complete
    }

    private func finishHydrationWithoutApplying() {
        hydrationState = .loaded
        hydrationTask = nil
        onHydrationChanged?(.loaded)
    }

    private func performHydration(
        repository: ChatRepository,
        enclosureURL: String,
        generationAtStart: Int
    ) async {
        do {
            let rows = try await repository.loadMessages(enclosureURL: enclosureURL)
            guard self.generation == generationAtStart else {
                // New chat/account purge happened while loading; never
                // resurrect the old rows in memory.
                self.finishHydrationWithoutApplying()
                return
            }

            var loadedMessages: [ChatMessage] = []
            var loadedPositions: [UUID: Int] = [:]
            var maxPosition = -1
            var reconciledRows: [ChatMessageRow] = []

            for row in rows {
                guard let id = UUID(uuidString: row.id),
                      let author = ChatMessage.Author(rawValue: row.author),
                      let delivery = ChatMessage.DeliveryState(rawValue: row.deliveryState)
                else {
                    throw PersistenceError.invalidStoredRow
                }
                let createdAt = Date(timeIntervalSince1970: Double(row.createdAt) / 1_000)
                var finish = row.finish
                var finishReason = row.finishReason
                var streamState: ChatMessage.StreamState = .complete

                if author == .ai {
                    if finish == nil {
                        finish = ChatInterruption.finish
                        finishReason = ChatInterruption.finishReason
                        var reconciled = row
                        reconciled.finish = finish
                        reconciled.finishReason = finishReason
                        reconciledRows.append(reconciled)
                        streamState = .interrupted
                    } else {
                        streamState = Self.terminalStreamState(
                            finish: finish ?? "error",
                            finishReason: finishReason
                        )
                    }
                }

                loadedMessages.append(
                    ChatMessage(
                        id: id,
                        author: author,
                        createdAt: createdAt,
                        text: row.text,
                        deliveryState: delivery,
                        finish: finish,
                        finishReason: finishReason,
                        streamState: streamState
                    )
                )
                loadedPositions[id] = row.position
                maxPosition = max(maxPosition, row.position)
            }

            if !reconciledRows.isEmpty {
                if let pause = hydrationRecoveryPauseBeforeEnqueueForTesting {
                    await pause()
                }
                guard self.generation == generationAtStart else {
                    self.finishHydrationWithoutApplying()
                    return
                }
                // Recovery must use the same ordered writer/generation guard
                // as every other mutation; a purge waits for this writer tail
                // before clearing the table, so nothing can leak after it.
                try await enqueueWriteAndWait(generation: generationAtStart) { [weak self] in
                    guard let self, self.generation == generationAtStart else { return }
                    if let pause = self.hydrationRecoveryPauseBeforeApplyForTesting {
                        await pause()
                    }
                    try await repository.apply(upserting: reconciledRows)
                }
            }

            guard self.generation == generationAtStart else {
                self.finishHydrationWithoutApplying()
                return
            }

            messages = loadedMessages
            positions = loadedPositions
            nextPosition = maxPosition + 1
            hydrationState = .loaded
            hydrationTask = nil
            onHydrationChanged?(.loaded)
            onMessagesChanged?(.cleared)
        } catch {
            guard self.generation == generationAtStart else {
                self.finishHydrationWithoutApplying()
                return
            }
            hydrationState = .failed
            hydrationTask = nil
            persistenceError = error
            onHydrationChanged?(.failed)
            onPersistenceError?(error)
        }
    }

    // MARK: - Persistence helpers

    private func allocatePosition(for id: UUID) -> Int {
        let position = nextPosition
        positions[id] = position
        nextPosition += 1
        return position
    }

    private func row(for message: ChatMessage) -> ChatMessageRow? {
        guard let enclosureURL = threadEnclosureURL,
              let position = positions[message.id]
        else { return nil }
        return ChatMessageRow(
            id: message.id.uuidString.lowercased(),
            enclosureUrl: enclosureURL,
            position: position,
            author: message.author.rawValue,
            createdAt: Int64((message.createdAt.timeIntervalSince1970 * 1_000).rounded()),
            text: message.text,
            deliveryState: message.deliveryState.rawValue,
            finish: message.finish,
            finishReason: message.finishReason
        )
    }

    /// Chains `operation` behind every previously queued mutation. Generation
    /// is checked on the main actor right before the database write, so a
    /// cleared/purged generation cannot recreate rows or overtake a terminal
    /// state.
    private func enqueueWrite(
        generation expectedGeneration: Int,
        _ operation: @escaping @MainActor () async throws -> Void
    ) {
        let previous = writeTail
        writeRevision += 1
        writeTail = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, self.generation == expectedGeneration else { return }
            if let pause = self.writePauseBeforeOperationForTesting {
                await pause()
                guard self.generation == expectedGeneration else { return }
            }
            do {
                try await operation()
            } catch {
                self.persistenceError = error
                self.onPersistenceError?(error)
            }
        }
    }

    /// Awaited ordered write used by hydration recovery. Propagates operation
    /// failure; a stale generation is reported as cancellation after the
    /// operation is skipped/dropped.
    private func enqueueWriteAndWait(
        generation expectedGeneration: Int,
        _ operation: @escaping @MainActor () async throws -> Void
    ) async throws {
        let previous = writeTail
        writeRevision += 1
        let outcome = ChatWriteOutcome()
        let task = Task { @MainActor [weak self] in
            await previous?.value
            guard let self, self.generation == expectedGeneration else { return }
            do {
                try await operation()
            } catch {
                outcome.error = error
            }
        }
        writeTail = task
        await task.value
        if let error = outcome.error { throw error }
        guard self.generation == expectedGeneration else { throw CancellationError() }
    }

    /// Waits for the single-flight hydration (and any recovery write it
    /// queued) plus every ordered persistence write to finish.
    func waitForHydrationAndPersistence() async {
        if let task = hydrationTask { await task.value }
        await waitForPersistence()
    }

    /// Waits for every queued write (including writes enqueued while waiting)
    /// to finish. Used by lifecycle transitions and tests.
    func waitForPersistence() async {
        while true {
            let revision = writeRevision
            let tail = writeTail
            await tail?.value
            if writeRevision == revision { return }
        }
    }

    private func scheduleStreamingFlush(id: UUID, expectedGeneration: Int) {
        guard repository != nil, !streamingFlushesPending.contains(id) else { return }
        streamingFlushesPending.insert(id)
        enqueueWrite(generation: expectedGeneration) { [weak self] in
            guard let self else { return }
            self.streamingFlushesPending.remove(id)
            guard self.generation == expectedGeneration,
                  let message = self.messages.first(where: { $0.id == id }),
                  let row = self.row(for: message)
            else { return }
            try await self.repository?.upsert(row)
        }
    }

    // MARK: - Send

    /// Sends a user question and streams the assistant reply via V2 SSE.
    func send(_ text: String, enclosureURL: String) async {
        guard canMutateWithoutHydration else { return }
        guard await waitForHydration() else { return }
        guard canMutateWithoutHydration else { return }
        guard !isLoading else { return }
        await performSend(
            text,
            enclosureURL: enclosureURL,
            deletingIDs: []
        )
    }

    private func performSend(
        _ text: String,
        enclosureURL: String,
        deletingIDs: [String]
    ) async {
        isLoading = true
        let generationAtSend = generation

        let now = Date.now
        let humanID = UUID()
        let human = ChatMessage(
            id: humanID,
            author: .human,
            createdAt: now,
            text: text
        )
        _ = allocatePosition(for: humanID)
        messages.append(human)

        let placeholderID = UUID()
        currentAiMessageID = placeholderID
        // The persisted/in-memory model stays empty until the first token;
        // the view layer owns the visual "..." placeholder.
        let placeholder = ChatMessage(
            id: placeholderID,
            author: .ai,
            createdAt: now,
            text: "",
            deliveryState: .sent,
            finish: nil,
            finishReason: nil,
            streamState: .streaming
        )
        _ = allocatePosition(for: placeholderID)
        messages.append(placeholder)
        onMessagesChanged?(.appended(count: 2))

        if let humanRow = row(for: human), let placeholderRow = row(for: placeholder) {
            enqueueWrite(generation: generationAtSend) { [weak self] in
                try await self?.repository?.apply(
                    upserting: [humanRow, placeholderRow],
                    deletingIDs: deletingIDs
                )
            }
        } else if !deletingIDs.isEmpty {
            enqueueWrite(generation: generationAtSend) { [weak self] in
                try await self?.repository?.apply(upserting: [], deletingIDs: deletingIDs)
            }
        }

        let v2Messages = Self.buildV2Messages(from: messages)

        var receivedAnyDelta = false
        let task = Task { @MainActor [weak self, transport] in
            await transport.streamChat(
                enclosureURL: enclosureURL,
                messages: v2Messages
            ) { [weak self] chunk in
                guard let self,
                      self.generation == generationAtSend,
                      let index = self.messages.firstIndex(where: { $0.id == placeholderID }),
                      !chunk.isEmpty
                else { return }
                if !receivedAnyDelta {
                    receivedAnyDelta = true
                    self.messages[index].text = chunk
                } else {
                    self.messages[index].text += chunk
                }
                self.onMessagesChanged?(.updatedStreaming(index: index))
                self.scheduleStreamingFlush(id: placeholderID, expectedGeneration: generationAtSend)
            }
        }
        activeStreamTask = task
        let outcome = await task.value

        // Cleared/purged mid-flight (New chat / account deletion): drop it.
        guard generation == generationAtSend else { return }
        activeStreamTask = nil
        defer { isLoading = false }

        switch outcome {
        case .reply(let reply, let finish, let finishReason, let rawFinish):
            guard let index = messages.firstIndex(where: { $0.id == placeholderID })
            else { return }
            if reply.isEmpty && finish == .aborted {
                // User stopped before first token arrived: remove empty placeholder.
                messages.remove(at: index)
                positions.removeValue(forKey: placeholderID)
                streamingFlushesPending.remove(placeholderID)
                currentAiMessageID = nil
                onMessagesChanged?(.removed(index: index))
                enqueueWrite(generation: generationAtSend) { [weak self] in
                    try await self?.repository?.apply(
                        upserting: [],
                        deletingIDs: [placeholderID.uuidString.lowercased()]
                    )
                }
                return
            }
            if reply.isEmpty && finish != .stop {
                messages.remove(at: index)
                positions.removeValue(forKey: placeholderID)
                streamingFlushesPending.remove(placeholderID)
                currentAiMessageID = nil
                onMessagesChanged?(.removed(index: index))
                var updatedHuman: ChatMessage?
                if let humanIndex = messages.firstIndex(where: { $0.id == humanID }) {
                    messages[humanIndex].deliveryState = .failed
                    updatedHuman = messages[humanIndex]
                    onMessagesChanged?(.replaced(index: humanIndex))
                }
                let humanRow = updatedHuman.flatMap { row(for: $0) }
                enqueueWrite(generation: generationAtSend) { [weak self] in
                    try await self?.repository?.apply(
                        upserting: humanRow.map { [$0] } ?? [],
                        deletingIDs: [placeholderID.uuidString.lowercased()]
                    )
                }
                onError?(.networkFailure)
                return
            }

            let machineFinish = rawFinish ?? finish.finishCode
            let finalState = Self.terminalStreamState(
                finish: machineFinish,
                finishReason: finishReason
            )
            // Finalize the same placeholder in place: stable UUID, createdAt,
            // and position. Only the content/state fields change.
            messages[index].text = reply
            messages[index].deliveryState = .sent
            messages[index].finish = machineFinish
            messages[index].finishReason = finishReason
            messages[index].streamState = finalState
            streamingFlushesPending.remove(placeholderID)
            currentAiMessageID = nil
            onMessagesChanged?(.replaced(index: index))
            if let finalRow = row(for: messages[index]) {
                enqueueWrite(generation: generationAtSend) { [weak self] in
                    try await self?.repository?.upsert(finalRow)
                }
            }

        case .failure(let presentation):
            guard let index = messages.firstIndex(where: { $0.id == placeholderID })
            else { return }
            messages.remove(at: index)
            positions.removeValue(forKey: placeholderID)
            streamingFlushesPending.remove(placeholderID)
            currentAiMessageID = nil
            onMessagesChanged?(.removed(index: index))
            // The question stays visible, marked failed, so it can be resent.
            var updatedHuman: ChatMessage?
            if let humanIndex = messages.firstIndex(where: { $0.id == humanID }) {
                messages[humanIndex].deliveryState = .failed
                updatedHuman = messages[humanIndex]
                onMessagesChanged?(.replaced(index: humanIndex))
            }
            let humanRow = updatedHuman.flatMap { row(for: $0) }
            enqueueWrite(generation: generationAtSend) { [weak self] in
                try await self?.repository?.apply(
                    upserting: humanRow.map { [$0] } ?? [],
                    deletingIDs: [placeholderID.uuidString.lowercased()]
                )
            }
            onError?(presentation)
        }
    }

    /// Cancels an active SSE stream. Any tokens already received stay on screen
    /// marked "Stopped".
    func stopStreaming() {
        if let id = currentAiMessageID {
            streamingFlushesPending.remove(id)
        }
        activeStreamTask?.cancel()
    }

    /// Resends a failed message: the failed entry is replaced (removed, then
    /// sent again as the newest question), never duplicated. Deleting the old
    /// row and inserting the new pair happen in one database transaction.
    func resend(messageID: UUID, enclosureURL: String) async {
        guard canMutateWithoutHydration else { return }
        guard await waitForHydration() else { return }
        guard canMutateWithoutHydration else { return }
        guard !isLoading,
              let index = messages.firstIndex(where: {
                  $0.id == messageID && $0.deliveryState == .failed
              })
        else { return }
        let text = messages[index].text
        messages.remove(at: index)
        positions.removeValue(forKey: messageID)
        streamingFlushesPending.remove(messageID)
        onMessagesChanged?(.removed(index: index))
        await performSend(
            text,
            enclosureURL: enclosureURL,
            deletingIDs: [messageID.uuidString.lowercased()]
        )
    }

    /// Retries an assistant row recovered as interrupted after process loss:
    /// removes that reply and its preceding user question, then sends the
    /// question again as the newest turn in one ordered transaction.
    func retryInterrupted(messageID: UUID, enclosureURL: String) async {
        guard canMutateWithoutHydration else { return }
        guard await waitForHydration() else { return }
        guard canMutateWithoutHydration else { return }
        guard !isLoading,
              let assistantIndex = messages.firstIndex(where: {
                  $0.id == messageID && $0.author == .ai && $0.streamState == .interrupted
              }),
              let humanIndex = messages[..<assistantIndex].lastIndex(where: {
                  $0.author == .human && $0.deliveryState == .sent
              })
        else { return }
        let question = messages[humanIndex].text
        let humanID = messages[humanIndex].id
        var deletingIDs: [String] = [
            messageID.uuidString.lowercased(),
            humanID.uuidString.lowercased(),
        ]
        messages.remove(at: assistantIndex)
        positions.removeValue(forKey: messageID)
        streamingFlushesPending.remove(messageID)
        onMessagesChanged?(.removed(index: assistantIndex))
        messages.remove(at: humanIndex)
        positions.removeValue(forKey: humanID)
        streamingFlushesPending.remove(humanID)
        onMessagesChanged?(.removed(index: humanIndex))
        // Keep stable removals even if a prior placeholder row somehow exists.
        deletingIDs = Array(Set(deletingIDs)).sorted()
        await performSend(
            question,
            enclosureURL: enclosureURL,
            deletingIDs: deletingIDs
        )
    }

    /// "New chat": invalidates the current generation, cancels any in-flight
    /// stream, wipes in-memory messages, then serializes a per-episode delete
    /// behind every prior write. Other episode threads are never touched.
    /// A failed DELETE restores the old messages, surfaces the error, and
    /// blocks sends until a retried `clear()` succeeds.
    func clear() {
        guard !isAccountDeletionBlocked, !isClearingThread else { return }
        generation += 1
        let clearedGeneration = generation
        activeStreamTask?.cancel()
        activeStreamTask = nil
        currentAiMessageID = nil
        isLoading = false
        streamingFlushesPending.removeAll()
        persistenceError = nil
        clearFailure = nil
        let snapshotMessages = messages
        let snapshotPositions = positions
        let snapshotNextPosition = nextPosition
        let hadMessages = !messages.isEmpty
        let willPersist = repository != nil && threadEnclosureURL != nil
        isClearingThread = willPersist
        messages.removeAll()
        positions.removeAll()
        if hadMessages {
            onMessagesChanged?(.cleared)
        }
        guard let repository, let enclosureURL = threadEnclosureURL else {
            isClearingThread = false
            return
        }
        let previous = writeTail
        writeRevision += 1
        writeTail = Task { @MainActor [weak self] in
            await previous?.value
            guard let self else { return }
            guard self.generation == clearedGeneration else { return }
            do {
                try await repository.deleteMessages(enclosureURL: enclosureURL)
                guard self.generation == clearedGeneration else { return }
                self.isClearingThread = false
                self.clearFailure = nil
                self.persistenceError = nil
                self.onMessagesChanged?(.cleared)
            } catch {
                guard self.generation == clearedGeneration else { return }
                self.isClearingThread = false
                self.clearFailure = error
                self.persistenceError = error
                // Restore the pre-clear thread as it still exists in SQLite;
                // sends stay blocked until a successful retry clears it.
                self.messages = snapshotMessages
                self.positions = snapshotPositions
                self.nextPosition = max(self.nextPosition, snapshotNextPosition)
                self.onMessagesChanged?(.cleared)
                self.onPersistenceError?(error)
            }
        }
    }

    /// Invalidates all active work before permanent account deletion. Late
    /// stream deltas/outcomes from the previous generation are dropped and
    /// cannot recreate rows after the table is cleared. The old object stays
    /// blocked forever (new conversations must come from the store).
    func invalidateForAccountDeletion() {
        isAccountDeletionBlocked = true
        generation += 1
        activeStreamTask?.cancel()
        activeStreamTask = nil
        currentAiMessageID = nil
        isLoading = false
        streamingFlushesPending.removeAll()
        isClearingThread = false
    }

    /// Marks a conversation returned while a purge is in progress as unusable.
    func markBlockedForAccountDeletion() {
        isAccountDeletionBlocked = true
        activeStreamTask?.cancel()
        activeStreamTask = nil
        currentAiMessageID = nil
        isLoading = false
        streamingFlushesPending.removeAll()
    }

    /// Clears in-memory state after the shared table deletion commits.
    func clearAfterAccountDeletion() {
        let hadMessages = !messages.isEmpty
        messages.removeAll()
        positions.removeAll()
        streamingFlushesPending.removeAll()
        clearFailure = nil
        persistenceError = nil
        isClearingThread = false
        if hadMessages {
            onMessagesChanged?(.cleared)
        }
    }
}
