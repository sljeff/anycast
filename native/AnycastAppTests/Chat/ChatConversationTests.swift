import Foundation
import Testing
import AnycastKit
@testable import Anycast

/// ChatConversation state machine (V2 SSE streaming):
/// - send → empty streaming placeholder ("..." is view-only) → live delta accumulation → final replace;
/// - chronological V2 `messages[]` construction (up to 30 turns, 4k/turn, 16k total,
///   no legacy G13 10-turn quirk);
/// - non-stop finish indicators (`length`, `idle_timeout`, `aborted`, `error`);
/// - `stopStreaming()` cancels in-flight streams and keeps partial tokens honestly;
/// - K8 (pre-stream errors never masquerade as AI replies);
/// - 401 → loginRequired; failed sends kept for resend; New chat (clear); thread store.
@MainActor
struct ChatConversationTests {

    // MARK: - Fakes

    /// Records every V2 streaming request; `autoDeltas` + `autoOutcome` reply
    /// immediately, otherwise the request parks until `emitDelta` / `resolve`.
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
                for chunk in autoDeltas {
                    onDelta(chunk)
                }
                return autoOutcome
            }
            return await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    pending.append(Parked(onDelta: onDelta, continuation: continuation))
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    guard let self, !self.pending.isEmpty else { return }
                    let first = self.pending.removeFirst()
                    first.continuation.resume(returning: .reply("", finish: .aborted))
                }
            }
        }

        var parkedRequests: Int { pending.count }

        func emitDelta(_ chunk: String) {
            pending.first?.onDelta(chunk)
        }

        func resolve(_ outcome: ChatTransportOutcome) {
            pending.removeFirst().continuation.resume(returning: outcome)
        }
    }

    private func parkUntilParked(_ transport: ScriptedChatTransport) async {
        for _ in 0..<10_000 where transport.parkedRequests == 0 {
            await Task.yield()
        }
        #expect(transport.parkedRequests == 1, "transport request never arrived")
    }

    // MARK: - Streaming send → deltas → finalize

    @Test("send streams deltas incrementally into the placeholder and finalizes on stop")
    func sendStreamsDeltasAndFinalizes() async {
        let transport = ScriptedChatTransport()
        let conversation = ChatConversation(transport: transport)
        var changes: [ChatConversation.MessagesChange] = []
        conversation.onMessagesChanged = { changes.append($0) }

        let sendTask = Task { await conversation.send("why", enclosureURL: "enc-1") }
        await parkUntilParked(transport)

        #expect(conversation.isLoading)
        #expect(conversation.messages.map(\.text) == ["why", ""])
        #expect(conversation.messages[1].streamState == .streaming)

        transport.emitDelta("the ")
        #expect(conversation.messages[1].text == "the ")
        transport.emitDelta("answer")
        #expect(conversation.messages[1].text == "the answer")

        transport.resolve(.reply("the answer", finish: .stop))
        _ = await sendTask.result

        #expect(!conversation.isLoading)
        #expect(conversation.messages.count == 2)
        #expect(conversation.messages[0].author == .human)
        #expect(conversation.messages[1].author == .ai)
        #expect(conversation.messages[1].text == "the answer")
        #expect(conversation.messages[1].streamState == .complete)
        #expect(changes == [
            .appended(count: 2),
            .updatedStreaming(index: 1),
            .updatedStreaming(index: 1),
            .replaced(index: 1),
        ])
        #expect(transport.requests.first?.enclosureURL == "enc-1")
        #expect(transport.requests.first?.messages == [V2ChatMessage(role: .user, content: "why")])
    }

    @Test("non-stop finish marks partial reply with an honest truncated indicator")
    func nonStopFinishShowsIndicator() async {
        let transport = ScriptedChatTransport()
        transport.autoDeltas = ["Partial"]
        transport.autoOutcome = .reply("Partial", finish: .length)
        let conversation = ChatConversation(transport: transport)

        await conversation.send("tell me everything", enclosureURL: "enc")

        #expect(conversation.messages.count == 2)
        #expect(conversation.messages[1].text == "Partial")
        #expect(conversation.messages[1].streamState == .truncated(reason: "Response reached length limit"))
    }

    @Test("stopStreaming cancels before first token and removes empty placeholder without error")
    func stopStreamingBeforeFirstToken() async {
        let transport = ScriptedChatTransport()
        let conversation = ChatConversation(transport: transport)
        var errors: [ChatErrorPresentation] = []
        conversation.onError = { errors.append($0) }

        let sendTask = Task { await conversation.send("hi", enclosureURL: "enc") }
        await parkUntilParked(transport)

        conversation.stopStreaming()
        _ = await sendTask.result

        #expect(!conversation.isLoading)
        #expect(conversation.messages.map(\.text) == ["hi"])
        #expect(conversation.messages[0].deliveryState == .sent)
        #expect(errors.isEmpty)
    }

    // MARK: - V2 messages[] construction

    @Test("V2 messages are chronological user/assistant turns without the old 10-turn truncation")
    func v2MessagesChronologicalBeyondTenTurns() async {
        let transport = ScriptedChatTransport()
        let conversation = ChatConversation(transport: transport)

        transport.autoOutcome = .reply("a")
        for round in 0..<6 {
            await conversation.send("q\(round)", enclosureURL: "enc")
        }
        // 6 completed rounds = 12 messages; send q6 → 13 messages total, all included chronologically.
        transport.autoOutcome = nil
        let sendTask = Task { await conversation.send("q6", enclosureURL: "enc") }
        await parkUntilParked(transport)

        let sent = transport.requests.last?.messages ?? []
        #expect(sent.count == 13)
        #expect(sent.first == V2ChatMessage(role: .user, content: "q0"))
        #expect(sent.last == V2ChatMessage(role: .user, content: "q6"))
        transport.resolve(.reply("a6"))
        _ = await sendTask.result
    }

    @Test("V2 messages builder caps at 30 turns and 16k total chars while preserving latest user turn")
    func v2MessagesRespectsBackendLimits() {
        var raw: [ChatMessage] = []
        for i in 0..<20 {
            raw.append(ChatMessage(id: UUID(), author: .human, createdAt: .now, text: "u\(i)"))
            raw.append(ChatMessage(id: UUID(), author: .ai, createdAt: .now, text: "a\(i)"))
        }
        raw.append(ChatMessage(id: UUID(), author: .human, createdAt: .now, text: "latest"))
        let built = ChatConversation.buildV2Messages(from: raw)
        #expect(built.count == 30)
        #expect(built.last == V2ChatMessage(role: .user, content: "latest"))
    }

    @Test("V2 messages builder clamps per-turn and total length in UTF-16 code units for emoji")
    func v2MessagesClampsUTF16Units() {
        // Each 👨‍👩‍👧‍👦 family ZWJ emoji is 1 Character but 11 UTF-16 code units.
        let emojiTurn = String(repeating: "👨‍👩‍👧‍👦", count: 500) // 500 chars, 5500 UTF-16 units
        #expect(emojiTurn.count < ChatConversation.maxV2MessageChars)
        #expect(emojiTurn.utf16.count > ChatConversation.maxV2MessageChars)

        let builtSingle = ChatConversation.buildV2Messages(from: [
            ChatMessage(id: UUID(), author: .human, createdAt: .now, text: emojiTurn)
        ])
        #expect(builtSingle.count == 1)
        #expect(builtSingle[0].content.utf16.count <= ChatConversation.maxV2MessageChars)
        #expect(builtSingle[0].content.utf16.count == 3_993) // 363 * 11, never splits grapheme

        // 5 turns × 3,993 UTF-16 units = 19,965 > 16,000 → keeps newest 4 turns fitting budget.
        let multi: [ChatMessage] = (0..<5).map { idx in
            ChatMessage(
                id: UUID(),
                author: idx % 2 == 0 ? .human : .ai,
                createdAt: .now,
                text: emojiTurn
            )
        }
        let builtMulti = ChatConversation.buildV2Messages(from: multi)
        let totalUnits = builtMulti.reduce(0) { $0 + $1.content.utf16.count }
        #expect(totalUnits <= ChatConversation.maxV2TotalChars)
        #expect(builtMulti.count == 4)
        #expect(builtMulti.last?.role == .user)
    }

    // MARK: - K8: errors are never AI messages

    @Test("pre-stream failure removes placeholder, marks question failed, and surfaces error")
    func errorRemovesPlaceholder() async {
        let transport = ScriptedChatTransport()
        let conversation = ChatConversation(transport: transport)
        var errors: [ChatErrorPresentation] = []
        conversation.onError = { errors.append($0) }

        let sendTask = Task { await conversation.send("hi", enclosureURL: "enc") }
        await parkUntilParked(transport)
        transport.resolve(.failure(.errorBody(status: 500, body: "boom")))
        _ = await sendTask.result

        #expect(conversation.messages.map(\.author) == [.human])
        #expect(conversation.messages.map(\.text) == ["hi"])
        #expect(conversation.messages[0].deliveryState == .failed)
        #expect(conversation.lastFailedMessage?.text == "hi")
        #expect(errors == [.errorBody(status: 500, body: "boom")])
        #expect(!conversation.isLoading)
    }

    @Test("429/403 structured error surfaces server message")
    func structuredErrorMessage() async {
        let transport = ScriptedChatTransport()
        let conversation = ChatConversation(transport: transport)
        var errors: [ChatErrorPresentation] = []
        conversation.onError = { errors.append($0) }

        transport.autoOutcome = .failure(.errorMessage("Too many requests"))
        await conversation.send("hi", enclosureURL: "enc")

        #expect(conversation.messages.map(\.text) == ["hi"])
        #expect(errors == [.errorMessage("Too many requests")])
    }

    @Test("transport-level failure removes placeholder and recovers isLoading")
    func networkFailureRecovers() async {
        let transport = ScriptedChatTransport()
        let conversation = ChatConversation(transport: transport)
        var errors: [ChatErrorPresentation] = []
        conversation.onError = { errors.append($0) }

        transport.autoOutcome = .failure(.networkFailure)
        await conversation.send("hi", enclosureURL: "enc")

        #expect(conversation.messages.map(\.text) == ["hi"])
        #expect(errors == [.networkFailure])
        #expect(!conversation.isLoading)
    }

    // MARK: - 401 → login

    @Test("401 failure routes to loginRequired")
    func loginRequiredRouting() async {
        let transport = ScriptedChatTransport()
        let conversation = ChatConversation(transport: transport)
        var errors: [ChatErrorPresentation] = []
        conversation.onError = { errors.append($0) }

        let sendTask = Task { await conversation.send("hi", enclosureURL: "enc") }
        await parkUntilParked(transport)
        transport.resolve(.failure(.loginRequired))
        _ = await sendTask.result

        #expect(errors == [.loginRequired])
        #expect(conversation.messages.map(\.text) == ["hi"])
        #expect(!conversation.isLoading)
    }

    // MARK: - Resend

    @Test("resend replaces the failed message and succeeds — no duplicate")
    func resendReplacesFailedMessage() async {
        let transport = ScriptedChatTransport()
        let conversation = ChatConversation(transport: transport)
        transport.autoOutcome = .failure(.networkFailure)
        await conversation.send("hi", enclosureURL: "enc")
        let failedID = conversation.messages[0].id
        #expect(conversation.messages.map(\.author) == [.human])

        transport.autoOutcome = .reply("hello")
        await conversation.resend(messageID: failedID, enclosureURL: "enc")

        #expect(conversation.messages.map(\.text) == ["hi", "hello"])
        #expect(conversation.messages.map(\.deliveryState) == [.sent, .sent])
        #expect(conversation.lastFailedMessage == nil)
        #expect(transport.requests.last?.messages == [V2ChatMessage(role: .user, content: "hi")])
    }

    @Test("a failed message is left out of the next request's messages")
    func failedMessageExcludedFromHistory() async {
        let transport = ScriptedChatTransport()
        let conversation = ChatConversation(transport: transport)
        transport.autoOutcome = .failure(.networkFailure)
        await conversation.send("lost", enclosureURL: "enc")

        transport.autoOutcome = .reply("ok")
        await conversation.send("next", enclosureURL: "enc")

        #expect(transport.requests.last?.messages == [V2ChatMessage(role: .user, content: "next")])
    }

    @Test("resend of a message that is not failed does nothing")
    func resendIgnoresSentMessage() async {
        let transport = ScriptedChatTransport()
        transport.autoOutcome = .reply("a")
        let conversation = ChatConversation(transport: transport)
        await conversation.send("q", enclosureURL: "enc")

        await conversation.resend(messageID: conversation.messages[0].id, enclosureURL: "enc")

        #expect(transport.requests.count == 1)
        #expect(conversation.messages.count == 2)
    }

    // MARK: - New chat (clear)

    @Test("clear wipes messages and cancels in-flight stream")
    func clearDuringFlight() async {
        let transport = ScriptedChatTransport()
        let conversation = ChatConversation(transport: transport)

        let sendTask = Task { await conversation.send("hi", enclosureURL: "enc") }
        await parkUntilParked(transport)
        conversation.clear()
        #expect(conversation.messages.isEmpty)

        _ = await sendTask.result

        #expect(conversation.messages.isEmpty, "late reply must not resurrect the cleared list")
        #expect(!conversation.isLoading, "sending re-enables after clear")
    }

    @Test("clear after a completed round wipes the transcript")
    func clearAfterRound() async {
        let transport = ScriptedChatTransport()
        transport.autoOutcome = .reply("a")
        let conversation = ChatConversation(transport: transport)
        await conversation.send("q", enclosureURL: "enc")
        #expect(conversation.messages.count == 2)

        conversation.clear()
        #expect(conversation.messages.isEmpty)
    }

    // MARK: - isLoading gating

    @Test("send is blocked while a request is in flight")
    func sendGatedWhileLoading() async {
        let transport = ScriptedChatTransport()
        let conversation = ChatConversation(transport: transport)

        let sendTask = Task { await conversation.send("first", enclosureURL: "enc") }
        await parkUntilParked(transport)
        await conversation.send("second", enclosureURL: "enc")

        #expect(transport.requests.count == 1, "gated send must not reach the transport")
        #expect(conversation.messages.map(\.text) == ["first", ""])

        transport.resolve(.reply("r"))
        _ = await sendTask.result
        #expect(conversation.messages.map(\.text) == ["first", "r"])
    }

    // MARK: - resolveUser parity

    @Test("display names: human → You, ai → AI")
    func displayNames() {
        #expect(ChatConversation.displayName(for: .human) == "You")
        #expect(ChatConversation.displayName(for: .ai) == "AI")
    }

    // MARK: - Thread store

    @Test("thread store returns the same conversation per URL and different ones per URL")
    func threadStorePerURL() {
        let store = ChatThreadStore()
        let transport = ScriptedChatTransport()
        let a1 = store.conversation(for: "enc-a") { transport }
        let a2 = store.conversation(for: "enc-a") { Issue.record("must not rebuild"); return transport }
        let b = store.conversation(for: "enc-b") { transport }
        #expect(a1 === a2)
        #expect(a1 !== b)
    }

    @Test("a thread keeps its messages and lands an in-flight reply with no observer attached")
    func threadSurvivesDismissal() async {
        let store = ChatThreadStore()
        let transport = ScriptedChatTransport()
        var conversation: ChatConversation? = store.conversation(for: "enc") { transport }
        conversation?.onMessagesChanged = { _ in }
        let sendTask = Task { [conversation] in await conversation?.send("hi", enclosureURL: "enc") }
        await parkUntilParked(transport)

        conversation?.onMessagesChanged = nil
        conversation = nil
        transport.resolve(.reply("while you were away"))
        _ = await sendTask.result

        let reopened = store.conversation(for: "enc") { transport }
        #expect(reopened.messages.map(\.text) == ["hi", "while you were away"])
    }

    // MARK: - Example questions

    @Test("example question 3 carries the current line; without one it is sent alone")
    func explainNowQuestion() {
        #expect(
            ChatExamplePrompts.question(for: ChatExamplePrompts.explainNow, currentLine: "the starter is the boss")
                == "Explain this part: \"the starter is the boss\""
        )
        #expect(ChatExamplePrompts.question(for: ChatExamplePrompts.explainNow, currentLine: nil) == "Explain what I'm hearing now")
        #expect(ChatExamplePrompts.question(for: ChatExamplePrompts.explainNow, currentLine: "  ") == "Explain what I'm hearing now")
        #expect(ChatExamplePrompts.question(for: ChatExamplePrompts.summarize, currentLine: "x") == "Summarize this episode")
    }
}
