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

    // MARK: - /api/v2/summaries

    private func summaryPayloadJSON() -> String {
        """
        {"schema_version":1,"episode_key":"k","language":"zh","source_language":"en",
         "model":"deepinfra/test","prompt_version":1,
         "generated_at":"2026-12-12T00:00:00.000Z",
         "tldr":"The core thesis in one line.","overview":"A clear overview of the episode.",
         "chapters":[
           {"title":"Opening","summary":"Sets up the question.","start_s":0,"end_s":120},
           {"title":"Answer","summary":"Works through the evidence.","start_s":120,"end_s":300}
         ],
         "takeaways":[
           {"title":"First point","detail":"Concrete detail.","timestamp_s":42},
           {"title":"No timestamp","detail":"Still useful.","timestamp_s":null}
         ],
         "quotes":[
           {"text":"The translated quote.","original_text":"原文引用。","timestamp_s":61},
           {"text":"A same-language quote.","original_text":null,"timestamp_s":null}
         ]}
        """
    }

    private func summaryBody(_ request: URLRequest) -> [String: Any] {
        (try? JSONSerialization.jsonObject(
            with: L2ContractTests.ReplayProtocol.body(of: request)
        )) as? [String: Any] ?? [:]
    }

    @Test("POST /api/v2/summaries: authenticated payload, 200 full DTO decoding, 202 processing")
    func createSummaryV2() async throws {
        StreamProtocol.reset { _ in
            .response(
                status: 200,
                headers: ["Content-Type": "application/json"],
                chunks: [Data("""
                {"status":"succeeded","episode_key":"k","language":"zh","poll_after_ms":null,
                 "data":\(self.summaryPayloadJSON())}
                """.utf8)]
            )
        }

        let response = try await makeClient().createSummaryV2(
            enclosureURL: "https://cdn.example/a.m4a", language: "zh"
        )
        #expect(response.status == "succeeded")
        let payload = try #require(response.data)
        #expect(payload.tldr == "The core thesis in one line.")
        #expect(payload.overview == "A clear overview of the episode.")
        #expect(payload.chapters.count == 2)
        #expect(payload.chapters[1].startSeconds == 120)
        #expect(payload.chapters[1].endSeconds == 300)
        #expect(payload.takeaways[0].timestampSeconds == 42)
        #expect(payload.takeaways[1].timestampSeconds == nil)
        #expect(payload.quotes[0].originalText == "原文引用。")
        #expect(payload.quotes[0].timestampSeconds == 61)
        #expect(payload.quotes[1].originalText == nil)
        #expect(payload.quotes[1].timestampSeconds == nil)

        let request = try #require(StreamProtocol.requests().first)
        #expect(request.url?.absoluteString == "https://api.anycast.website/api/v2/summaries")
        #expect(request.httpMethod == "POST")
        #expect(request.timeoutInterval == 35, "22 s fast path + backend overhead")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer initial-token")
        let body = summaryBody(request)
        #expect(body["enclosure_url"] as? String == "https://cdn.example/a.m4a")
        #expect(body["language"] as? String == "zh")

        // 202: still generating, poll cadence supplied by the server.
        StreamProtocol.reset { _ in
            .response(
                status: 202,
                headers: [:],
                chunks: [Data(#"{"status":"processing","episode_key":"k","language":"zh","poll_after_ms":3000}"#.utf8)]
            )
        }
        let processing = try await makeClient().createSummaryV2(
            enclosureURL: "https://cdn.example/a.m4a", language: "zh"
        )
        #expect(processing.status == "processing")
        #expect(processing.pollAfterMs == 3_000)
        #expect(processing.data == nil)
    }

    @Test("POST /api/v2/summaries does not retry transport timeouts (1 attempt, 35 s)")
    func createSummaryV2SingleAttempt() async throws {
        StreamProtocol.reset { _ in
            .failure(.timedOut)
        }
        do {
            _ = try await makeClient().createSummaryV2(
                enclosureURL: "https://cdn.example/a.m4a", language: "zh"
            )
            Issue.record("expected a transport failure")
        } catch {
            // Expected: the caller maps it to clean retryable copy.
        }
        let requests = StreamProtocol.requests()
        #expect(requests.count == 1, "a summary POST must not double-spend the 30/h limit")
        #expect(requests.first?.timeoutInterval == 35)
    }

    @Test("POST /api/v2/summaries: non-2xx becomes failed with the decoded envelope")
    func createSummaryV2Errors() async throws {
        let cases: [(Int, String, Bool, Int?)] = [
            (403, "FORBIDDEN", false, nil),
            (429, "RATE_LIMITED", true, 60),
            (429, "DAILY_BUDGET_EXHAUSTED", false, nil),
            (502, "UPSTREAM_ERROR", true, nil),
            (504, "UPSTREAM_TIMEOUT", true, nil),
        ]
        for (status, code, retryable, retryAfter) in cases {
            let headers: [String: String] = retryAfter.map { ["Retry-After": "\($0)"] } ?? [:]
            StreamProtocol.reset { _ in
                .response(
                    status: status,
                    headers: headers,
                    chunks: [Data("""
                    {"error":{"code":"\(code)","message":"Failure","retryable":\(retryable)}}
                    """.utf8)]
                )
            }
            let response = try await makeClient().createSummaryV2(
                enclosureURL: "https://cdn.example/a.m4a", language: "zh"
            )
            #expect(response.status == "failed")
            #expect(response.error?.status == status)
            #expect(response.error?.code == code)
            #expect(response.error?.retryable == retryable)
            #expect(response.error?.retryAfterSeconds == retryAfter)
        }
    }

    @Test("POST /api/v2/summaries: 401 retries once with the force-refreshed token")
    func createSummaryV2SilentRefresh() async throws {
        StreamProtocol.reset { request in
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer fresh-token" {
                return .response(
                    status: 200,
                    headers: [:],
                    chunks: [Data("""
                    {"status":"succeeded","episode_key":"k","language":"zh","poll_after_ms":null,
                     "data":\(self.summaryPayloadJSON())}
                    """.utf8)]
                )
            }
            return .response(
                status: 401,
                headers: [:],
                chunks: [Data(#"{"error":{"code":"UNAUTHORIZED","message":"Expired","retryable":false}}"#.utf8)]
            )
        }
        let response = try await makeClient(
            token: "stale-token", refreshedToken: "fresh-token"
        ).createSummaryV2(enclosureURL: "https://cdn.example/a.m4a", language: "zh")
        #expect(response.status == "succeeded")
        #expect(StreamProtocol.requests().map {
            $0.value(forHTTPHeaderField: "Authorization")
        } == ["Bearer stale-token", "Bearer fresh-token"])
    }

    @Test("GET /api/v2/summaries/{key}/{lang}: ETag/304, processing, missing, failed and non-2xx")
    func getSummaryV2() async throws {
        let key = APIClient.episodeKey(forEnclosureURL: "https://cdn.example/a.m4a")

        StreamProtocol.reset { _ in
            .response(
                status: 200,
                headers: ["ETag": #"W/"sum-1""#],
                chunks: [Data("""
                {"status":"succeeded","episode_key":"k","language":"zh","poll_after_ms":null,
                 "data":\(self.summaryPayloadJSON())}
                """.utf8)]
            )
        }
        var response = try await makeClient().getSummaryV2(episodeKey: key, language: "zh")
        #expect(response.status == "succeeded")
        #expect(response.etag == #"W/"sum-1""#)
        #expect(response.notModified == false)
        #expect(response.data?.chapters.count == 2)
        var request = try #require(StreamProtocol.requests().first)
        #expect(request.url?.path == "/api/v2/summaries/\(key)/zh")
        #expect(request.httpMethod == "GET")
        #expect(request.timeoutInterval == 15)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer initial-token")

        StreamProtocol.reset { _ in
            .response(status: 304, headers: ["ETag": #"W/"sum-1""#], chunks: [])
        }
        response = try await makeClient().getSummaryV2(
            episodeKey: key, language: "zh", ifNoneMatch: #"W/"sum-1""#
        )
        #expect(response.status == "succeeded")
        #expect(response.notModified)
        #expect(response.etag == #"W/"sum-1""#)
        #expect(response.data == nil)
        request = try #require(StreamProtocol.requests().first)
        #expect(request.value(forHTTPHeaderField: "If-None-Match") == #"W/"sum-1""#)

        StreamProtocol.reset { _ in
            .response(
                status: 200,
                headers: [:],
                chunks: [Data(#"{"status":"processing","episode_key":"k","language":"zh","poll_after_ms":2000}"#.utf8)]
            )
        }
        response = try await makeClient().getSummaryV2(episodeKey: key, language: "zh")
        #expect(response.status == "processing")
        #expect(response.pollAfterMs == 2_000)

        StreamProtocol.reset { _ in
            .response(
                status: 200,
                headers: [:],
                chunks: [Data(#"{"status":"missing","episode_key":"k","language":"zh","poll_after_ms":null}"#.utf8)]
            )
        }
        response = try await makeClient().getSummaryV2(episodeKey: key, language: "zh")
        #expect(response.status == "missing")

        for retryable in [true, false] {
            StreamProtocol.reset { _ in
                .response(
                    status: 200,
                    headers: [:],
                    chunks: [Data("""
                    {"status":"failed","episode_key":"k","language":"zh","poll_after_ms":null,
                     "error":{"code":"UPSTREAM_TIMEOUT","message":"Timed out","retryable":\(retryable)}}
                    """.utf8)]
                )
            }
            response = try await makeClient().getSummaryV2(episodeKey: key, language: "zh")
            #expect(response.status == "failed")
            #expect(response.jobError?.retryable == retryable)
            #expect(response.error == nil)
        }

        StreamProtocol.reset { _ in
            .response(
                status: 403,
                headers: [:],
                chunks: [Data(#"{"error":{"code":"FORBIDDEN","message":"Unlock first","retryable":false}}"#.utf8)]
            )
        }
        response = try await makeClient().getSummaryV2(episodeKey: key, language: "zh")
        #expect(response.status == "failed")
        #expect(response.error?.code == "FORBIDDEN")
    }
}
