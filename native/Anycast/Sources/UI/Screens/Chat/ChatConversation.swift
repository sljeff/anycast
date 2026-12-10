import Foundation
import AnycastKit

/// One text message in the conversation: id, author ('human'/'ai'), creation
/// time, text, delivery state, and streaming status.
struct ChatMessage: Equatable, Sendable {
    enum Author: String, Sendable {
        case human
        case ai
    }

    /// Only human messages ever fail; AI messages are always `.sent`.
    enum DeliveryState: Equatable, Sendable {
        case sent
        case failed
    }

    /// Lifecycle of an assistant message during/after SSE streaming.
    enum StreamState: Equatable, Sendable {
        case complete
        case streaming
        case truncated(reason: String)
    }

    let id: UUID
    let author: Author
    let createdAt: Date
    var text: String
    var deliveryState: DeliveryState = .sent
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
enum ChatTransportOutcome: Equatable, Sendable {
    case reply(String, finish: ChatFinishReason = .stop)
    case failure(ChatErrorPresentation)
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

            nonisolated init() {}

            nonisolated func append(_ chunk: String) {
                lock.lock()
                text += chunk
                lock.unlock()
            }

            nonisolated func setFinish(_ reason: ChatFinishReason) {
                lock.lock()
                finish = reason
                lock.unlock()
            }

            nonisolated func snapshot() -> (text: String, finish: ChatFinishReason) {
                lock.lock()
                defer { lock.unlock() }
                return (text, finish)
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
                    collector.setFinish(ChatFinishReason(serverKind: kind, finishReason: reason))
                }
            }
            let result = collector.snapshot()
            return .reply(result.text, finish: result.finish)
        } catch let error as V2Error {
            return .failure(Self.presentation(for: error))
        } catch HTTPClient.ClientError.cancelled {
            let result = collector.snapshot()
            return .reply(result.text, finish: .aborted)
        } catch is CancellationError {
            let result = collector.snapshot()
            return .reply(result.text, finish: .aborted)
        } catch {
            let result = collector.snapshot()
            if !result.text.isEmpty {
                return .reply(result.text, finish: .error)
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

/// The message-list state machine for Ask AI over V2 SSE streaming:
/// send → append user message → build chronological V2 `messages[]` (up to 30
/// turns / 16k chars) → append `"..."` streaming placeholder → stream SSE
/// deltas in place → finalize with honest finish indicator (or remove
/// placeholder and mark the user message failed on pre-stream errors, K8).
@MainActor
final class ChatConversation {

    /// Limits enforced by `POST /api/v2/subtitles/chat`.
    static let maxV2Messages = 30
    static let maxV2MessageChars = 4_000
    static let maxV2TotalChars = 16_000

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

    /// The streaming AI message currently being populated.
    private var currentAiMessageID: UUID?

    /// Active streaming task so `stopStreaming()` / `clear()` cancels the
    /// underlying HTTP stream immediately.
    private var activeStreamTask: Task<ChatTransportOutcome, Never>?

    /// Bumped by `clear()`; a response landing after a clear is dropped.
    private var generation = 0

    private let transport: ChatTransport

    /// K8 error surface: fires only when the placeholder has been removed;
    /// never carries message content.
    var onError: ((ChatErrorPresentation) -> Void)?
    var onMessagesChanged: ((MessagesChange) -> Void)?
    var onLoadingChanged: ((Bool) -> Void)?

    /// The newest message that failed to send, if any.
    var lastFailedMessage: ChatMessage? {
        messages.last { $0.author == .human && $0.deliveryState == .failed }
    }

    init(transport: ChatTransport) {
        self.transport = transport
    }

    /// Sends a user question and streams the assistant reply via V2 SSE.
    func send(_ text: String, enclosureURL: String) async {
        guard !isLoading else { return }
        isLoading = true

        let humanID = UUID()
        messages.append(
            ChatMessage(id: humanID, author: .human, createdAt: .now, text: text)
        )
        let v2Messages = Self.buildV2Messages(from: messages)

        let placeholderID = UUID()
        currentAiMessageID = placeholderID
        messages.append(
            ChatMessage(
                id: placeholderID,
                author: .ai,
                createdAt: .now,
                text: "...",
                deliveryState: .sent,
                streamState: .streaming
            )
        )
        onMessagesChanged?(.appended(count: 2))

        let generationAtSend = generation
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
            }
        }
        activeStreamTask = task
        let outcome = await task.value

        // Cleared mid-flight (New chat): the conversation is gone; drop it.
        guard generation == generationAtSend else { return }
        activeStreamTask = nil
        defer { isLoading = false }

        switch outcome {
        case .reply(let reply, let finish):
            guard let index = messages.firstIndex(where: { $0.id == placeholderID })
            else { return }
            if reply.isEmpty && finish == .aborted {
                // User stopped before first token arrived: remove empty placeholder.
                messages.remove(at: index)
                currentAiMessageID = nil
                onMessagesChanged?(.removed(index: index))
                return
            }
            if reply.isEmpty && finish != .stop {
                messages.remove(at: index)
                currentAiMessageID = nil
                onMessagesChanged?(.removed(index: index))
                if let humanIndex = messages.firstIndex(where: { $0.id == humanID }) {
                    messages[humanIndex].deliveryState = .failed
                    onMessagesChanged?(.replaced(index: humanIndex))
                }
                onError?(.networkFailure)
                return
            }
            let finalState: ChatMessage.StreamState
            if let note = finish.truncatedNote {
                finalState = .truncated(reason: note)
            } else {
                finalState = .complete
            }
            messages[index] = ChatMessage(
                id: UUID(),
                author: .ai,
                createdAt: .now,
                text: reply,
                deliveryState: .sent,
                streamState: finalState
            )
            currentAiMessageID = nil
            onMessagesChanged?(.replaced(index: index))

        case .failure(let presentation):
            guard let index = messages.firstIndex(where: { $0.id == placeholderID })
            else { return }
            messages.remove(at: index)
            currentAiMessageID = nil
            onMessagesChanged?(.removed(index: index))
            // The question stays visible, marked failed, so it can be resent.
            if let humanIndex = messages.firstIndex(where: { $0.id == humanID }) {
                messages[humanIndex].deliveryState = .failed
                onMessagesChanged?(.replaced(index: humanIndex))
            }
            onError?(presentation)
        }
    }

    /// Cancels an active SSE stream. Any tokens already received stay on screen
    /// marked "Stopped".
    func stopStreaming() {
        activeStreamTask?.cancel()
    }

    /// Resends a failed message: the failed entry is replaced (removed, then
    /// sent again as the newest question), never duplicated.
    func resend(messageID: UUID, enclosureURL: String) async {
        guard !isLoading,
              let index = messages.firstIndex(where: {
                  $0.id == messageID && $0.deliveryState == .failed
              })
        else { return }
        let text = messages[index].text
        messages.remove(at: index)
        onMessagesChanged?(.removed(index: index))
        await send(text, enclosureURL: enclosureURL)
    }

    /// "New chat": cancels any in-flight stream and wipes the conversation.
    func clear() {
        generation += 1
        activeStreamTask?.cancel()
        activeStreamTask = nil
        currentAiMessageID = nil
        isLoading = false
        guard !messages.isEmpty else { return }
        messages.removeAll()
        onMessagesChanged?(.cleared)
    }
}
