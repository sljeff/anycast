import Foundation
import Testing
import AnycastKit
@testable import Anycast

/// APIClientChatTransport V2 SSE boundary: verifies live deltas, finish reasons,
/// pre-stream V2Error envelopes, and transport failures fold cleanly into
/// `ChatTransportOutcome`.
@MainActor
@Suite(.serialized)
struct ChatTransportMappingTests {

    nonisolated final class CannedProtocol: URLProtocol, @unchecked Sendable {
        nonisolated(unsafe) private static var canned: Result<(Int, Data), URLError>?
        private static let lock = NSLock()

        static func set(_ result: Result<(Int, Data), URLError>) {
            lock.lock()
            canned = result
            lock.unlock()
        }

        static func take() -> Result<(Int, Data), URLError>? {
            lock.lock()
            defer { lock.unlock() }
            return canned
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let result = Self.take() ?? .failure(URLError(.unsupportedURL))
            guard let client else { return }
            switch result {
            case .success(let (status, data)):
                let response = HTTPURLResponse(
                    url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil
                )!
                client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client.urlProtocol(self, didLoad: data)
                client.urlProtocolDidFinishLoading(self)
            case .failure(let error):
                client.urlProtocol(self, didFailWithError: error)
            }
        }

        override func stopLoading() {}
    }

    private func makeTransport() -> APIClientChatTransport {
        APIClientChatTransport(
            api: APIClient(
                client: HTTPClient(protocolClasses: [CannedProtocol.self]),
                tokenProvider: { "test-token" }
            )
        )
    }

    private let sampleMessages = [V2ChatMessage(role: .user, content: "i")]

    @Test("200 SSE stream delivers deltas and maps finish=stop to a reply")
    func replyMapping() async {
        let sse = """
        data: {"delta":"hel"}

        data: {"delta":"lo"}

        data: {"finish":"stop","finish_reason":"stop"}

        data: [DONE]

        """
        CannedProtocol.set(.success((200, Data(sse.utf8))))
        var deltas: [String] = []
        let outcome = await makeTransport().streamChat(
            enclosureURL: "https://cdn.example/u.mp3",
            messages: sampleMessages
        ) { deltas.append($0) }
        #expect(deltas == ["hel", "lo"])
        #expect(outcome == .reply("hello", finish: .stop))
    }

    @Test("SSE non-stop finish preserves partial text and maps finish reason")
    func truncatedFinishMapping() async {
        let sse = """
        data: {"delta":"cut off"}

        data: {"finish":"length","finish_reason":"length"}

        data: [DONE]

        """
        CannedProtocol.set(.success((200, Data(sse.utf8))))
        let outcome = await makeTransport().streamChat(
            enclosureURL: "https://cdn.example/u.mp3",
            messages: sampleMessages
        ) { _ in }
        #expect(outcome == .reply("cut off", finish: .length))
    }

    @Test("SSE finish=total_deadline maps to totalTimeout and finish_reason=content_filter maps to contentFilter")
    func deadlineAndContentFilterMapping() async {
        let deadlineSSE = """
        data: {"delta":"halfway"}

        data: {"finish":"total_deadline","finish_reason":null}

        data: [DONE]

        """
        CannedProtocol.set(.success((200, Data(deadlineSSE.utf8))))
        let deadlineOutcome = await makeTransport().streamChat(
            enclosureURL: "https://cdn.example/u.mp3",
            messages: sampleMessages
        ) { _ in }
        #expect(deadlineOutcome == .reply("halfway", finish: .totalTimeout))
        #expect(ChatFinishReason.totalTimeout.truncatedNote == "Response timed out")

        let filteredSSE = """
        data: {"delta":"partial"}

        data: {"finish":"other","finish_reason":"content_filter"}

        data: [DONE]

        """
        CannedProtocol.set(.success((200, Data(filteredSSE.utf8))))
        let filteredOutcome = await makeTransport().streamChat(
            enclosureURL: "https://cdn.example/u.mp3",
            messages: sampleMessages
        ) { _ in }
        #expect(filteredOutcome == .reply("partial", finish: .contentFilter))
        #expect(ChatFinishReason.contentFilter.truncatedNote == "Response filtered")
    }

    @Test("401 V2Error maps to loginRequired")
    func unauthorizedMapsToLogin() async {
        CannedProtocol.set(.success((401, Data(#"{"error":{"code":"UNAUTHORIZED","message":"Authentication required","retryable":false}}"#.utf8))))
        let outcome = await makeTransport().streamChat(
            enclosureURL: "https://cdn.example/u.mp3",
            messages: sampleMessages
        ) { _ in }
        #expect(outcome == .failure(.loginRequired))
    }

    @Test("429 and 404 V2Error envelopes surface the server message")
    func structuredErrorsMapping() async {
        CannedProtocol.set(.success((429, Data(#"{"error":{"code":"RATE_LIMITED","message":"Too many requests","retryable":true}}"#.utf8))))
        let rateLimited = await makeTransport().streamChat(
            enclosureURL: "https://cdn.example/u.mp3",
            messages: sampleMessages
        ) { _ in }
        #expect(rateLimited == .failure(.errorMessage("Too many requests")))

        CannedProtocol.set(.success((404, Data(#"{"error":{"code":"TRANSCRIPT_NOT_FOUND","message":"Subtitle not found","retryable":false}}"#.utf8))))
        let notFound = await makeTransport().streamChat(
            enclosureURL: "https://cdn.example/u.mp3",
            messages: sampleMessages
        ) { _ in }
        #expect(notFound == .failure(.errorMessage("Subtitle not found")))
    }

    @Test("transport-level failure folds into networkFailure")
    func networkFailureMapping() async {
        CannedProtocol.set(.failure(URLError(.cannotConnectToHost)))
        let outcome = await makeTransport().streamChat(
            enclosureURL: "https://cdn.example/u.mp3",
            messages: sampleMessages
        ) { _ in }
        #expect(outcome == .failure(.networkFailure))
    }
}
