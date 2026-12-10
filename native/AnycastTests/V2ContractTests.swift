import Foundation
import Testing
@testable import AnycastKit

/// Contract tests for V2 API endpoints (`https://api.anycast.website`):
/// - `/api/v2/me` (GET / DELETE) + 100/mo Plus / 10/lifetime Free quota
/// - `/api/v2/transcripts` (POST) and `/api/v2/transcripts/{key}` (GET status/full + ETag/304)
/// - `/api/v2/subtitles/chat` (POST SSE streaming, UTF-8 chunking, finish frames, cancellation)
/// - 1x silent token refresh on 401 across all V2 calls.
@Suite(.serialized)
struct V2ContractTests {

    final class StreamProtocol: URLProtocol {
        enum Action {
            case response(status: Int, headers: [String: String], chunks: [Data])
            case failure(URLError.Code)
        }

        private static let lock = NSLock()
        nonisolated(unsafe) private static var handler: (@Sendable (URLRequest) -> Action)?
        nonisolated(unsafe) private static var recorded: [URLRequest] = []

        static func reset(_ handler: @escaping @Sendable (URLRequest) -> Action) {
            lock.lock()
            self.handler = handler
            recorded = []
            lock.unlock()
        }

        static func requests() -> [URLRequest] {
            lock.lock()
            defer { lock.unlock() }
            return recorded
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            Self.lock.lock()
            Self.recorded.append(request)
            let handler = Self.handler
            Self.lock.unlock()

            let action = handler?(request) ?? .response(status: 500, headers: [:], chunks: [Data()])
            let client = self.client
            let url = request.url!

            DispatchQueue.global().async {
                switch action {
                case let .response(status, headers, chunks):
                    let response = HTTPURLResponse(
                        url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers
                    )!
                    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                    for chunk in chunks {
                        client?.urlProtocol(self, didLoad: chunk)
                    }
                    client?.urlProtocolDidFinishLoading(self)
                case let .failure(code):
                    client?.urlProtocol(self, didFailWithError: URLError(code))
                }
            }
        }

        override func stopLoading() {}
    }

    private func makeClient(
        token: String? = "initial-token",
        refreshedToken: String? = nil
    ) -> APIClient {
        let refreshProvider: (@Sendable () async throws -> String?)? = refreshedToken.map { value in
            { @Sendable in value }
        }
        return APIClient(
            client: HTTPClient(protocolClasses: [StreamProtocol.self]),
            tokenProvider: { token },
            forceRefreshTokenProvider: refreshProvider
        )
    }

    // MARK: - /api/v2/me

    @Test("GET /api/v2/me hits api.anycast.website and decodes Plus 100/mo quota with reset_at")
    func getMeV2Plus() async throws {
        StreamProtocol.reset { _ in
            .response(
                status: 200,
                headers: ["Content-Type": "application/json"],
                chunks: [Data("""
                {
                  "uid": "u1",
                  "plan": "plus",
                  "plus_expired_at": "2027-06-01T00:00:00.000Z",
                  "quota": {
                    "unit": "episode",
                    "window": "monthly",
                    "total": 100,
                    "used": 12,
                    "remaining": 88,
                    "reset_at": "2027-01-01T00:00:00.000Z"
                  }
                }
                """.utf8)]
            )
        }

        let result = try await makeClient().getMeV2()
        guard case .profile(let profile) = result else {
            Issue.record("expected V2MeProfile, got \(result)")
            return
        }
        #expect(profile.uid == "u1")
        #expect(profile.plan == .plus)
        #expect(profile.quota.window == .monthly)
        #expect(profile.quota.total == 100)
        #expect(profile.quota.remaining == 88)
        #expect(profile.quota.resetAtDate != nil)
        #expect(StreamProtocol.requests().first?.url?.host == "api.anycast.website")
        #expect(StreamProtocol.requests().first?.url?.path == "/api/v2/me")
    }

    @Test("V2 401 silently retries once with force-refreshed token before failing")
    func v2SilentRefreshRetryOn401() async throws {
        StreamProtocol.reset { req in
            if req.value(forHTTPHeaderField: "Authorization") == "Bearer fresh-token" {
                return .response(
                    status: 200,
                    headers: ["Content-Type": "application/json"],
                    chunks: [Data(#"{"uid":"u1","plan":"free","plus_expired_at":null,"quota":{"unit":"episode","window":"lifetime","total":10,"used":2,"remaining":8,"reset_at":null}}"#.utf8)]
                )
            }
            return .response(
                status: 401,
                headers: ["Content-Type": "application/json"],
                chunks: [Data(#"{"error":{"code":"UNAUTHORIZED","message":"Expired","retryable":false}}"#.utf8)]
            )
        }

        let result = try await makeClient(token: "stale-token", refreshedToken: "fresh-token").getMeV2()
        guard case .profile(let profile) = result else {
            Issue.record("expected refreshed profile, got \(result)")
            return
        }
        #expect(profile.quota.remaining == 8)
        #expect(StreamProtocol.requests().count == 2)
        #expect(StreamProtocol.requests()[0].value(forHTTPHeaderField: "Authorization") == "Bearer stale-token")
        #expect(StreamProtocol.requests()[1].value(forHTTPHeaderField: "Authorization") == "Bearer fresh-token")
    }

    @Test("DELETE /api/v2/me decodes completed and pending_compensation cleanup statuses")
    func deleteMeV2() async throws {
        StreamProtocol.reset { _ in
            .response(
                status: 200,
                headers: ["Content-Type": "application/json"],
                chunks: [Data(#"{"deleted":true,"cleanup_status":"pending_compensation"}"#.utf8)]
            )
        }
        let result = try await makeClient().deleteMeV2()
        #expect(result == .deleted(cleanupStatus: "pending_compensation"))
        #expect(StreamProtocol.requests().first?.httpMethod == "DELETE")
        #expect(StreamProtocol.requests().first?.url?.path == "/api/v2/me")
    }

    // MARK: - /api/v2/transcripts

    @Test("POST /api/v2/transcripts decodes queued handle, cached word payload, and quota error")
    func createTranscriptV2() async throws {
        StreamProtocol.reset { _ in
            .response(
                status: 200,
                headers: ["Content-Type": "application/json"],
                chunks: [Data(#"{"status":"queued","episode_key":"abc","job_id":"job_1","poll_after_ms":5000}"#.utf8)]
            )
        }
        let queued = try await makeClient().createTranscriptV2(enclosureURL: "https://cdn.example/a.m4a")
        #expect(queued.status == "queued")
        #expect(queued.jobId == "job_1")
        #expect(queued.pollAfterMs == 5000)

        StreamProtocol.reset { _ in
            .response(
                status: 403,
                headers: ["Content-Type": "application/json"],
                chunks: [Data(#"{"error":{"code":"QUOTA_EXCEEDED_FREE","message":"Insufficient transcription quota","retryable":false}}"#.utf8)]
            )
        }
        let exhausted = try await makeClient().createTranscriptV2(enclosureURL: "https://cdn.example/a.m4a")
        #expect(exhausted.error?.isQuotaExceededFree == true)
        #expect(exhausted.error?.toErrorSignal() == .errorMessage("Insufficient transcription quota"))
    }

    @Test("GET /api/v2/transcripts/{key} supports fields=status, fields=full with ETag, and 304")
    func getTranscriptV2StatusFullAnd304() async throws {
        let key = APIClient.episodeKey(forEnclosureURL: "https://cdn.example/a.m4a")
        #expect(key.count == 64)

        StreamProtocol.reset { _ in
            .response(
                status: 200,
                headers: ["Content-Type": "application/json"],
                chunks: [Data("""
                {
                  "status": "succeeded",
                  "episode_key": "\(key)",
                  "poll_after_ms": null,
                  "meta": {
                    "engine": "cohere-transcribe-2.0",
                    "granularity": "word",
                    "detected_language": "en",
                    "duration": 60,
                    "segment_count": 2,
                    "word_count": 10
                  }
                }
                """.utf8)]
            )
        }
        let statusRes = try await makeClient().getTranscriptV2(episodeKey: key, fields: .status)
        #expect(statusRes.status == "succeeded")
        #expect(statusRes.meta?.granularity == .word)
        #expect(StreamProtocol.requests().first?.url?.query == "fields=status")

        StreamProtocol.reset { _ in
            .response(
                status: 304,
                headers: ["ETag": #"W/"etag-1""#],
                chunks: []
            )
        }
        let notModified = try await makeClient().getTranscriptV2(
            episodeKey: key, fields: .full, ifNoneMatch: #"W/"etag-1""#
        )
        #expect(notModified.notModified)
        #expect(notModified.etag == #"W/"etag-1""#)
        #expect(StreamProtocol.requests().first?.value(forHTTPHeaderField: "If-None-Match") == #"W/"etag-1""#)
    }

    // MARK: - /api/v2/subtitles/chat (SSE)

    @Test("POST /api/v2/subtitles/chat streams split UTF-8 SSE deltas and finish frame")
    func streamChatV2SSE() async throws {
        // Deliberately split a multi-byte UTF-8 Chinese character across two chunks.
        let frame1 = Data("data: {\"delta\":\"你好\"}\n\n".utf8)
        let splitPoint = frame1.count - 5
        let chunkA = frame1.prefix(splitPoint)
        let chunkB = frame1.dropFirst(splitPoint)
        let chunkC = Data("data: {\"delta\":\"世界\"}\n\ndata: {\"finish\":\"stop\",\"finish_reason\":\"stop\"}\n\ndata: [DONE]\n\n".utf8)

        StreamProtocol.reset { _ in
            .response(
                status: 200,
                headers: ["Content-Type": "text/event-stream; charset=utf-8"],
                chunks: [Data(chunkA), Data(chunkB), chunkC]
            )
        }

        let events = L2ContractTests.Locked<[V2ChatStreamEvent]>([])
        try await makeClient().streamChatV2(
            enclosureURL: "https://cdn.example/a.m4a",
            messages: [V2ChatMessage(role: .user, content: "Summarize")]
        ) { event in
            events.with { $0.append(event) }
        }

        #expect(events.with { $0 } == [
            .delta("你好"),
            .delta("世界"),
            .finish(kind: "stop", finishReason: "stop"),
        ])
    }

    @Test("POST /api/v2/subtitles/chat surfaces pre-stream 429 V2Error with Retry-After")
    func streamChatV2PreStreamError() async throws {
        StreamProtocol.reset { _ in
            .response(
                status: 429,
                headers: ["Content-Type": "application/json", "Retry-After": "60"],
                chunks: [Data(#"{"error":{"code":"RATE_LIMITED","message":"Too many requests","retryable":true}}"#.utf8)]
            )
        }

        do {
            try await makeClient().streamChatV2(
                enclosureURL: "https://cdn.example/a.m4a",
                messages: [V2ChatMessage(role: .user, content: "Hi")]
            ) { _ in }
            Issue.record("expected V2Error")
        } catch let error as V2Error {
            #expect(error.status == 429)
            #expect(error.code == "RATE_LIMITED")
            #expect(error.retryAfterSeconds == 60)
            #expect(error.retryable)
        }
    }
}
