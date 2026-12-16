import CryptoKit
import Foundation
import Testing
@testable import AnycastKit

/// Contract tests for V2 API endpoints (`https://api.anycast.website`):
/// - `/api/v2/me` (GET / DELETE) + 100/mo Plus / 10/lifetime Free quota
/// - `/api/v2/shares` (POST, unauthenticated; 3 s, 3 attempts, nil degradation)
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

    // MARK: - /api/v2/shares (no auth)

    private func sentBody(_ request: URLRequest) -> [String: Any] {
        (try? JSONSerialization.jsonObject(
            with: L2ContractTests.ReplayProtocol.body(of: request)
        )) as? [String: Any] ?? [:]
    }

    private func shareResponse(_ body: String, status: Int = 200) -> StreamProtocol.Action {
        .response(
            status: status,
            headers: ["Content-Type": "application/json"],
            chunks: [Data(body.utf8)]
        )
    }

    @Test("POST /api/v2/shares channel share: path, method, headers, body, server url")
    func createChannelShareV2() async throws {
        StreamProtocol.reset { _ in
            shareResponse(
                #"{"key":"k7f3","url":"https://anycast-share.com/k7f3","target_url":"https://anycast.website/channel?rssfeedurl=https%3A%2F%2Fexample.com%2Ffeed.xml"}"#
            )
        }

        // Pair "channel" with a signed-out client: the request must carry no
        // Authorization header at all.
        let share = await makeClient(token: nil)
            .createChannelShareV2(rssFeedURL: "https://example.com/feed.xml")
        #expect(share?.absoluteString == "https://anycast-share.com/k7f3")

        let request = try #require(StreamProtocol.requests().first)
        #expect(request.url?.absoluteString == "https://api.anycast.website/api/v2/shares")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(request.timeoutInterval == 3, "share link timeout is 3 s")

        let payload = sentBody(request)
        #expect(Set(payload.keys) == ["type", "rss_feed_url"])
        #expect(payload["type"] as? String == "channel")
        #expect(payload["rss_feed_url"] as? String == "https://example.com/feed.xml")
    }

    @Test("POST /api/v2/shares episode share: body carries both URLs; url is returned verbatim")
    func createEpisodeShareV2() async throws {
        // `url` deliberately disagrees with `key`/`target_url`: the client must
        // return the server value and never assemble the short link itself.
        StreamProtocol.reset { _ in
            shareResponse(
                #"{"key":"ignored","url":"https://anycast-share.com/opaque-token","target_url":"https://anycast.website/player?rssfeedurl=a&enclosureurl=b"}"#
            )
        }

        let share = await makeClient(token: nil).createEpisodeShareV2(
            rssFeedURL: "https://example.com/feed.xml",
            enclosureURL: "https://cdn.example.com/ep1.mp3"
        )
        #expect(share?.absoluteString == "https://anycast-share.com/opaque-token")

        let request = try #require(StreamProtocol.requests().first)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        let payload = sentBody(request)
        #expect(Set(payload.keys) == ["type", "rss_feed_url", "enclosure_url"])
        #expect(payload["type"] as? String == "episode")
        #expect(payload["rss_feed_url"] as? String == "https://example.com/feed.xml")
        #expect(payload["enclosure_url"] as? String == "https://cdn.example.com/ep1.mp3")
    }

    @Test("POST /api/v2/shares episode share: two-argument callers omit start_s")
    func createEpisodeShareV2TwoArgumentCompatibility() async throws {
        StreamProtocol.reset { _ in
            shareResponse(
                #"{"key":"k","url":"https://anycast-share.com/k","target_url":"x"}"#
            )
        }
        let share = await makeClient(token: nil).createEpisodeShareV2(
            rssFeedURL: "https://example.com/feed.xml",
            enclosureURL: "https://cdn.example.com/ep1.mp3"
        )
        #expect(share?.absoluteString == "https://anycast-share.com/k")
        let payload = sentBody(try #require(StreamProtocol.requests().first))
        #expect(Set(payload.keys) == ["type", "rss_feed_url", "enclosure_url"])
        #expect(payload["start_s"] == nil)
    }

    @Test("POST /api/v2/shares episode share: start_s emitted only within 1...86400")
    func createEpisodeShareV2StartSecondsEncoding() async throws {
        let client = makeClient(token: nil)

        for value in [1, 731, 86400] {
            StreamProtocol.reset { _ in
                shareResponse(
                    #"{"key":"k","url":"https://anycast-share.com/k","target_url":"x"}"#
                )
            }
            _ = await client.createEpisodeShareV2(
                rssFeedURL: "https://example.com/feed.xml",
                enclosureURL: "https://cdn.example.com/ep1.mp3",
                startSeconds: value
            )
            let payload = sentBody(try #require(StreamProtocol.requests().first))
            #expect((payload["start_s"] as? Int) == value, "valid start \(value) must be encoded as Int")
            #expect(payload["note"] == nil)
        }

        for value in [nil, 0, -1, -60, 86401, 100_000] as [Int?] {
            StreamProtocol.reset { _ in
                shareResponse(
                    #"{"key":"k","url":"https://anycast-share.com/k","target_url":"x"}"#
                )
            }
            _ = await client.createEpisodeShareV2(
                rssFeedURL: "https://example.com/feed.xml",
                enclosureURL: "https://cdn.example.com/ep1.mp3",
                startSeconds: value
            )
            let payload = sentBody(try #require(StreamProtocol.requests().first))
            #expect(payload["start_s"] == nil, "start \(String(describing: value)) must be omitted")
        }
    }

    @Test("Share failures degrade to nil: non-2xx, malformed JSON, missing/empty/invalid url")
    func shareFailuresDegradeToNil() async throws {
        let client = makeClient(token: nil)
        let failures: [(String, StreamProtocol.Action)] = [
            ("500", shareResponse("boom", status: 500)),
            ("400", shareResponse(#"{"error":{"code":"INVALID_ARGUMENT","message":"bad url"}}"#, status: 400)),
            ("429", shareResponse("", status: 429)),
            ("malformed JSON", shareResponse("not json")),
            ("missing url", shareResponse(#"{"key":"k","target_url":"https://anycast.website/channel?rssfeedurl=a"}"#)),
            ("empty url", shareResponse(#"{"key":"k","url":"   ","target_url":"x"}"#)),
            ("relative url", shareResponse(#"{"key":"k","url":"/k","target_url":"x"}"#)),
            ("non-http url", shareResponse(#"{"key":"k","url":"ftp://anycast-share.com/k","target_url":"x"}"#)),
            ("wrong destination host", shareResponse(#"{"key":"k","url":"https://evil.example/k","target_url":"x"}"#)),
            ("raw feed destination", shareResponse(#"{"key":"k","url":"https://example.com/feed.xml?token=secret","target_url":"x"}"#)),
            ("approved host with credentials", shareResponse(#"{"key":"k","url":"https://user:pass@anycast-share.com/k","target_url":"x"}"#)),
            ("suffix lookalike host", shareResponse(#"{"key":"k","url":"https://notanycast-share.com/k","target_url":"x"}"#)),
        ]

        for (label, failure) in failures {
            StreamProtocol.reset { _ in failure }
            let channel = await client.createChannelShareV2(rssFeedURL: "https://example.com/feed.xml")
            let episode = await client.createEpisodeShareV2(
                rssFeedURL: "https://example.com/feed.xml",
                enclosureURL: "https://cdn.example.com/a.mp3"
            )
            #expect(channel == nil, "\(label): channel share must degrade to nil")
            #expect(episode == nil, "\(label): episode share must degrade to nil")
            // HTTP statuses and body problems are never retried.
            #expect(StreamProtocol.requests().count == 2, "\(label): one attempt per share")
        }
    }

    @Test("Private, credentialed, tokenized, or local URLs never reach the share transport")
    func sharePrivacyGateSkipsTransport() async throws {
        let blockedPairs: [(String, String)] = [
            ("https://example.com/feed.xml?token=secret", "https://cdn.example.com/a.mp3"),
            ("https://example.com/feed.xml?ToKeN=secret", "https://cdn.example.com/a.mp3"),
            ("https://example.com/feed.xml?AuTh=secret", "https://cdn.example.com/a.mp3"),
            ("https://example.com/feed.xml", "https://cdn.example.com/a.mp3?accessToken=secret"),
            ("https://example.com/feed.xml", "https://cdn.example.com/a.mp3?apiKey=secret"),
            ("https://example.com/feed.xml", "https://cdn.example.com/a.mp3?SeCrEt=secret"),
            ("https://example.com/feed.xml", "https://cdn.example.com/a.mp3?ApI_kEy=secret"),
            ("https://user:pass@example.com/feed.xml", "https://cdn.example.com/a.mp3"),
            ("https://example.com/feed.xml", "https://192.168.1.5/a.mp3"),
            ("https://localhost/feed.xml", "https://cdn.example.com/a.mp3"),
            ("https://example.com/feed.xml", "https://[::127.0.0.1]/a.mp3"),
            ("https://example.com/feed.xml", "ftp://cdn.example.com/a.mp3"),
            ("", "https://cdn.example.com/a.mp3"),
            ("https://example.com/feed.xml", ""),
        ]
        let client = makeClient(token: nil)
        for (rss, enclosure) in blockedPairs {
            StreamProtocol.reset { _ in
                shareResponse(
                    #"{"key":"k","url":"https://anycast-share.com/k","target_url":"x"}"#
                )
            }
            let result = await client.createEpisodeShareV2(
                rssFeedURL: rss, enclosureURL: enclosure
            )
            #expect(result == nil, "blocked pair must degrade to nil")
            #expect(
                StreamProtocol.requests().isEmpty,
                "blocked pair must not emit POST /api/v2/shares: \(rss) / \(enclosure)"
            )
        }

        // Channel shares use the same privacy gate for the feed URL.
        StreamProtocol.reset { _ in
            shareResponse(
                #"{"key":"k","url":"https://anycast-share.com/k","target_url":"x"}"#
            )
        }
        let channel = await client.createChannelShareV2(
            rssFeedURL: "https://example.com/feed.xml?feedToken=secret"
        )
        #expect(channel == nil)
        #expect(StreamProtocol.requests().isEmpty)
    }

    @Test("Share transports retry twice (3 attempts, 3 s each) and still degrade to nil")
    func shareNetworkRetries() async throws {
        let attempts = L2ContractTests.Locked(0)
        StreamProtocol.reset { _ in
            let number = attempts.with { $0 += 1; return $0 }
            if number < 3 {
                return .failure(.timedOut)
            }
            return shareResponse(#"{"key":"k","url":"https://anycast-share.com/after-retry","target_url":"x"}"#)
        }

        let recovered = await makeClient(token: nil)
            .createEpisodeShareV2(rssFeedURL: "https://example.com/f.xml", enclosureURL: "https://cdn.example.com/a.mp3")
        #expect(recovered?.absoluteString == "https://anycast-share.com/after-retry")
        #expect(attempts.with { $0 } == 3, "1 initial + 2 retries")
        #expect(StreamProtocol.requests().allSatisfy { $0.timeoutInterval == 3 })

        // Exhausted: nil after 3 attempts, never throws.
        let exhausted = L2ContractTests.Locked(0)
        StreamProtocol.reset { _ in
            exhausted.with { $0 += 1 }
            return .failure(.timedOut)
        }
        let degraded = await makeClient(token: nil)
            .createChannelShareV2(rssFeedURL: "https://example.com/feed.xml")
        #expect(degraded == nil)
        #expect(exhausted.with { $0 } == 3)
        #expect(StreamProtocol.requests().count == 3)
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

    @Test func alignmentUsesAuthenticatedRevisionAndVerifiesBytes() async throws {
        let revision = String(repeating: "a", count: 64)
        let payload = V2AudioAlignmentPayload(version: 1, algorithm: "pcm-subband-32-v1", transcriptRevision: revision,
            sampleRate: 16000, windowSamples: 16384, hopSamples: 4000, frameCount: 16,
            framesBase64: Data(count: 64).base64EncodedString())
        let body = try JSONEncoder().encode(payload)
        StreamProtocol.reset { _ in .response(status: 200, headers: [:], chunks: [body]) }
        let client = makeClient()
        let result = try await client.fetchTranscriptAlignment(episodeKey: revision, revision: revision)
        #expect(result == payload)
        let request = try #require(StreamProtocol.requests().first)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer initial-token")
        #expect(request.url?.query == "fields=alignment&revision=" + revision)
        let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let valid = V2AudioAlignmentDescriptor(version: 1, algorithm: payload.algorithm,
            transcriptRevision: revision, sha256: digest, byteLength: body.count)
        let verified = try await client.fetchTranscriptAlignment(episodeKey: revision, revision: revision, descriptor: valid)
        #expect(verified == payload)
        let truncated = V2AudioAlignmentDescriptor(version: 1, algorithm: payload.algorithm,
            transcriptRevision: revision, sha256: digest, byteLength: body.count - 1)
        await #expect(throws: APIClient.APIError.invalidJSON) {
            try await client.fetchTranscriptAlignment(episodeKey: revision, revision: revision, descriptor: truncated)
        }
        let bad = V2AudioAlignmentDescriptor(version: 1, algorithm: payload.algorithm,
            transcriptRevision: revision, sha256: revision, byteLength: body.count)
        await #expect(throws: APIClient.APIError.invalidJSON) {
            try await client.fetchTranscriptAlignment(episodeKey: revision, revision: revision, descriptor: bad)
        }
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

    // MARK: - /api/v2/translations

    private func translationSucceededJSON(sameLanguage: Bool = false) -> String {
        """
        {"status":"succeeded","episode_key":"k","language":"zh","same_language":\(sameLanguage),
         "poll_after_ms":null,
         "data":{"schema_version":1,"episode_key":"k","source_engine":"cohere-transcribe-2.0",
           "source_language":"en","target_language":"zh","model":"deepinfra/test","prompt_version":1,
           "segment_count":1,"segments":[{"id":4,"start":0.0,"end":4.0,"text":"你好"}]}}
        """
    }

    private func translationBody(_ request: URLRequest) -> [String: Any] {
        (try? JSONSerialization.jsonObject(
            with: L2ContractTests.ReplayProtocol.body(of: request)
        )) as? [String: Any] ?? [:]
    }

    @Test("POST /api/v2/translations: authenticated payload, 200 succeeded with segment ids")
    func createTranslationV2Succeeded() async throws {
        StreamProtocol.reset { _ in
            .response(
                status: 200,
                headers: ["Content-Type": "application/json"],
                chunks: [Data(translationSucceededJSON().utf8)]
            )
        }
        let response = try await makeClient().createTranslationV2(
            enclosureURL: "https://cdn.example/a.m4a", language: "zh"
        )
        #expect(response.status == "succeeded")
        #expect(response.sameLanguage == false)
        #expect(response.data?.segments.first?.id == 4)
        #expect(response.data?.segments.first?.text == "你好")
        #expect(response.data?.targetLanguage == "zh")

        let request = try #require(StreamProtocol.requests().first)
        #expect(request.url?.absoluteString == "https://api.anycast.website/api/v2/translations")
        #expect(request.httpMethod == "POST")
        #expect(request.timeoutInterval == 30)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer initial-token")
        let body = translationBody(request)
        #expect(body["enclosure_url"] as? String == "https://cdn.example/a.m4a")
        #expect(body["language"] as? String == "zh")
    }

    @Test("POST /api/v2/translations: same_language passthrough and 202 queued/processing progress")
    func createTranslationV2SameLanguageAndQueued() async throws {
        let sameLanguage = translationSucceededJSON(sameLanguage: true)
        StreamProtocol.reset { _ in
            .response(status: 200, headers: [:], chunks: [Data(sameLanguage.utf8)])
        }
        var response = try await makeClient().createTranslationV2(
            enclosureURL: "https://cdn.example/a.m4a", language: "zh"
        )
        #expect(response.status == "succeeded")
        #expect(response.sameLanguage)
        #expect(response.data != nil, "the passthrough payload still decodes")

        for status in ["queued", "processing"] {
            StreamProtocol.reset { _ in
                .response(
                    status: 202,
                    headers: ["Content-Type": "application/json"],
                    chunks: [Data("""
                    {"status":"\(status)","episode_key":"k","language":"zh",
                     "progress":{"completed_chunks":2,"total_chunks":7},"poll_after_ms":3000}
                    """.utf8)]
                )
            }
            response = try await makeClient().createTranslationV2(
                enclosureURL: "https://cdn.example/a.m4a", language: "zh"
            )
            #expect(response.status == status)
            #expect(response.progress == V2TranslationProgress(completedChunks: 2, totalChunks: 7))
            #expect(response.pollAfterMs == 3_000)
        }
    }

    @Test("POST /api/v2/translations: 403 FORBIDDEN, 429 RATE_LIMITED and DAILY_BUDGET_EXHAUSTED map to failed")
    func createTranslationV2Errors() async throws {
        StreamProtocol.reset { _ in
            .response(status: 403, headers: [:], chunks: [Data(#"{"error":{"code":"FORBIDDEN","message":"Unlock first","retryable":false}}"#.utf8)])
        }
        var response = try await makeClient().createTranslationV2(
            enclosureURL: "https://cdn.example/a.m4a", language: "zh"
        )
        #expect(response.status == "failed")
        #expect(response.error?.status == 403)
        #expect(response.error?.code == "FORBIDDEN")
        #expect(response.error?.retryable == false)

        StreamProtocol.reset { _ in
            .response(
                status: 429,
                headers: ["Retry-After": "60"],
                chunks: [Data(#"{"error":{"code":"RATE_LIMITED","message":"Too many","retryable":true}}"#.utf8)]
            )
        }
        response = try await makeClient().createTranslationV2(
            enclosureURL: "https://cdn.example/a.m4a", language: "zh"
        )
        #expect(response.error?.code == "RATE_LIMITED")
        #expect(response.error?.retryAfterSeconds == 60)
        #expect(response.error?.retryable == true)

        StreamProtocol.reset { _ in
            .response(
                status: 429,
                headers: [:],
                chunks: [Data(#"{"error":{"code":"DAILY_BUDGET_EXHAUSTED","message":"Capacity reached","retryable":false}}"#.utf8)]
            )
        }
        response = try await makeClient().createTranslationV2(
            enclosureURL: "https://cdn.example/a.m4a", language: "zh"
        )
        #expect(response.error?.code == "DAILY_BUDGET_EXHAUSTED")
        #expect(response.error?.retryable == false)
    }

    @Test("POST /api/v2/translations: 401 retries once with the force-refreshed token")
    func createTranslationV2SilentRefresh() async throws {
        StreamProtocol.reset { request in
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer fresh-token" {
                return .response(status: 200, headers: [:], chunks: [Data(self.translationSucceededJSON().utf8)])
            }
            return .response(
                status: 401,
                headers: [:],
                chunks: [Data(#"{"error":{"code":"UNAUTHORIZED","message":"Expired","retryable":false}}"#.utf8)]
            )
        }
        let response = try await makeClient(
            token: "stale-token", refreshedToken: "fresh-token"
        ).createTranslationV2(enclosureURL: "https://cdn.example/a.m4a", language: "zh")
        #expect(response.status == "succeeded")
        #expect(StreamProtocol.requests().map {
            $0.value(forHTTPHeaderField: "Authorization")
        } == ["Bearer stale-token", "Bearer fresh-token"])
    }

    @Test("GET /api/v2/translations/{key}/{lang}: fields query, ETag/304, progress, missing and failed")
    func getTranslationV2() async throws {
        let key = APIClient.episodeKey(forEnclosureURL: "https://cdn.example/a.m4a")

        StreamProtocol.reset { _ in
            .response(
                status: 200,
                headers: ["ETag": #"W/"tr-1""#],
                chunks: [Data(translationSucceededJSON().utf8)]
            )
        }
        var response = try await makeClient().getTranslationV2(
            episodeKey: key, language: "zh", fields: .full
        )
        #expect(response.status == "succeeded")
        #expect(response.etag == #"W/"tr-1""#)
        #expect(response.notModified == false)
        var request = try #require(StreamProtocol.requests().first)
        #expect(request.url?.path == "/api/v2/translations/\(key)/zh")
        #expect(request.url?.query == "fields=full")
        #expect(request.httpMethod == "GET")
        #expect(request.timeoutInterval == 30)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer initial-token")

        // 304: cached payload is unchanged.
        StreamProtocol.reset { _ in
            .response(status: 304, headers: ["ETag": #"W/"tr-1""#], chunks: [])
        }
        response = try await makeClient().getTranslationV2(
            episodeKey: key, language: "zh", fields: .full, ifNoneMatch: #"W/"tr-1""#
        )
        #expect(response.status == "succeeded")
        #expect(response.notModified)
        #expect(response.etag == #"W/"tr-1""#)
        #expect(response.data == nil)
        request = try #require(StreamProtocol.requests().first)
        #expect(request.value(forHTTPHeaderField: "If-None-Match") == #"W/"tr-1""#)

        // status-only polling is a 10 s request.
        StreamProtocol.reset { _ in
            .response(
                status: 200,
                headers: [:],
                chunks: [Data(#"{"status":"processing","episode_key":"k","language":"zh","progress":{"completed_chunks":1,"total_chunks":4},"poll_after_ms":2000}"#.utf8)]
            )
        }
        response = try await makeClient().getTranslationV2(
            episodeKey: key, language: "zh", fields: .status
        )
        #expect(response.status == "processing")
        #expect(response.progress?.completedChunks == 1)
        request = try #require(StreamProtocol.requests().first)
        #expect(request.url?.query == "fields=status")
        #expect(request.timeoutInterval == 10)

        // A status-only succeeded answer carries meta and same_language.
        StreamProtocol.reset { _ in
            .response(
                status: 200,
                headers: [:],
                chunks: [Data("""
                {"status":"succeeded","episode_key":"k","language":"zh","same_language":true,
                 "poll_after_ms":null,
                 "meta":{"source_engine":"cohere-transcribe-2.0","target_language":"zh",
                   "model":"passthrough","prompt_version":1,"segment_count":2}}
                """.utf8)]
            )
        }
        response = try await makeClient().getTranslationV2(
            episodeKey: key, language: "zh", fields: .status
        )
        #expect(response.status == "succeeded")
        #expect(response.sameLanguage)
        #expect(response.meta?.sourceEngine == "cohere-transcribe-2.0")
        #expect(response.meta?.targetLanguage == "zh")
        #expect(response.meta?.model == "passthrough")
        #expect(response.meta?.promptVersion == 1)
        #expect(response.meta?.segmentCount == 2)

        // In-progress GET answers HTTP 200 (not 202) with progress.
        StreamProtocol.reset { _ in
            .response(
                status: 200,
                headers: [:],
                chunks: [Data(#"{"status":"queued","episode_key":"k","language":"zh","progress":{"completed_chunks":0,"total_chunks":9},"poll_after_ms":4000}"#.utf8)]
            )
        }
        response = try await makeClient().getTranslationV2(episodeKey: key, language: "zh")
        #expect(response.status == "queued")
        #expect(response.progress?.totalChunks == 9)
        #expect(response.pollAfterMs == 4_000)

        // missing job.
        StreamProtocol.reset { _ in
            .response(
                status: 200,
                headers: [:],
                chunks: [Data(#"{"status":"missing","episode_key":"k","language":"zh","poll_after_ms":null}"#.utf8)]
            )
        }
        response = try await makeClient().getTranslationV2(episodeKey: key, language: "zh")
        #expect(response.status == "missing")
        #expect(response.progress == nil)

        // failed job with in-body retryability.
        for retryable in [true, false] {
            StreamProtocol.reset { _ in
                .response(
                    status: 200,
                    headers: [:],
                    chunks: [Data("""
                    {"status":"failed","episode_key":"k","language":"zh","poll_after_ms":null,
                     "error":{"code":"TRANSLATION_FAILED","message":"Bad input","retryable":\(retryable)}}
                    """.utf8)]
                )
            }
            response = try await makeClient().getTranslationV2(episodeKey: key, language: "zh")
            #expect(response.status == "failed")
            #expect(response.jobError?.retryable == retryable)
            #expect(response.error == nil)
        }

        // 404 non-2xx becomes a failed response carrying the envelope.
        StreamProtocol.reset { _ in
            .response(status: 404, headers: [:], chunks: [Data(#"{"error":{"code":"TRANSCRIPT_NOT_FOUND","message":"Subtitle not found","retryable":false}}"#.utf8)])
        }
        response = try await makeClient().getTranslationV2(episodeKey: key, language: "zh")
        #expect(response.status == "failed")
        #expect(response.error?.code == "TRANSCRIPT_NOT_FOUND")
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

    // MARK: - /api/v2/listening

    private func listeningPayload(
        id: UUID = UUID(),
        deviceId: String = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
        enclosure: String = "https://cdn.example/listening-ep.mp3",
        completed: Int = 1
    ) -> ListeningSessionWirePayload {
        let started: Int64 = 1_770_000_000_000
        let projection = ListeningSessionRow.localProjection(
            startedAtMs: started, timezoneOffsetMinutes: 480
        )
        return ListeningSessionWirePayload(
            id: id.uuidString.lowercased(),
            deviceId: deviceId,
            enclosureUrl: enclosure,
            episodeKey: ListeningSessionRow.episodeKey(forEnclosureURL: enclosure),
            rssFeedUrl: nil,
            showTitle: "Show",
            episodeTitle: "Episode",
            artworkUrl: nil,
            startedAtMs: started,
            endedAtMs: started + 60_000,
            timezoneOffsetMinutes: 480,
            localDay: projection.localDay,
            localHour: projection.localHour,
            audibleSeconds: 60,
            playbackRate: 1.0,
            startPositionSeconds: 0,
            endPositionSeconds: 60,
            episodeDurationSeconds: 120,
            completed: completed,
            createdAtMs: started
        )
    }

    private func makePinnedClient(
        token: String = "uid-token",
        generation: UInt64 = 1
    ) -> APIClient {
        APIClient(
            client: HTTPClient(protocolClasses: [StreamProtocol.self]),
            tokenProvider: { token },
            forceRefreshTokenProvider: { token },
            pinnedTokenProvider: { expectedUID, expectedGeneration, _ in
                guard !expectedUID.isEmpty, expectedGeneration == generation else {
                    throw APIClient.APIError.uidMismatch
                }
                return token
            },
            pinnedGenerationProvider: { generation }
        )
    }

    @Test("listening sync request omits bootstrap expected_clear_generation and enforces wire validation")
    func listeningSyncRequestEncoding() throws {
        // Bootstrap pull: expected_clear_generation omitted.
        let bootstrap = try APIClient.encodeListeningSyncRequest(
            cursor: nil, expectedClearGeneration: nil, sessions: []
        )
        let bootstrapJSON = try #require(
            JSONSerialization.jsonObject(with: bootstrap) as? [String: Any]
        )
        #expect(bootstrapJSON["expected_clear_generation"] == nil)
        #expect(bootstrapJSON["sessions"] is [Any])
        #expect(bootstrapJSON["cursor"] == nil)

        // Non-empty sessions require expected_clear_generation.
        let payload = listeningPayload()
        #expect(throws: APIClient.APIError.invalidBatch) {
            _ = try APIClient.encodeListeningSyncRequest(
                cursor: 0, expectedClearGeneration: nil, sessions: [payload]
            )
        }

        let body = try APIClient.encodeListeningSyncRequest(
            cursor: 5, expectedClearGeneration: 3, sessions: [payload]
        )
        let json = try #require(
            JSONSerialization.jsonObject(with: body) as? [String: Any]
        )
        #expect(json["cursor"] as? Int == 5)
        #expect(json["expected_clear_generation"] as? Int == 3)
        let session = try #require((json["sessions"] as? [[String: Any]])?.first)
        #expect(session["id"] as? String == payload.id)
        #expect(session["device_id"] as? String == payload.deviceId)
        #expect(session["enclosure_url"] as? String == payload.enclosureUrl)
        #expect(session["episode_key"] as? String == payload.episodeKey)
        #expect(session["rss_feed_url"] is NSNull)
        #expect(session["artwork_url"] is NSNull)
        #expect(session["episode_duration_s"] as? Int == 120)
        #expect(session["playback_rate"] as? Double == 1.0)
        #expect(session["start_position_s"] as? Int == 0)
        #expect(session["end_position_s"] as? Int == 60)
        #expect(session["completed"] as? Int == 1)
        #expect(session["local_day"] as? String == payload.localDay)
        #expect(session["local_hour"] as? Int == payload.localHour)
        #expect(session["timezone_offset_minutes"] as? Int == 480)
        #expect(session["started_at_ms"] is NSNumber)
        #expect(session["ended_at_ms"] is NSNumber)
        #expect(session["created_at_ms"] is NSNumber)
        #expect(session["createdAtMs"] == nil, "camelCase keys are never emitted")

        // Per-field validation.
        let badUUID = ListeningSessionWirePayload(
            id: "NOT-A-UUID", deviceId: payload.deviceId, enclosureUrl: payload.enclosureUrl,
            episodeKey: payload.episodeKey, rssFeedUrl: nil, showTitle: "Show",
            episodeTitle: "Episode", artworkUrl: nil, startedAtMs: payload.startedAtMs,
            endedAtMs: payload.endedAtMs, timezoneOffsetMinutes: 480,
            localDay: payload.localDay, localHour: payload.localHour,
            audibleSeconds: 60, playbackRate: 1.0, startPositionSeconds: 0,
            endPositionSeconds: 60, episodeDurationSeconds: 120, completed: 1,
            createdAtMs: payload.createdAtMs
        )
        #expect(throws: APIClient.APIError.invalidBatch) {
            _ = try APIClient.encodeListeningSyncRequest(
                cursor: 0, expectedClearGeneration: 1, sessions: [badUUID]
            )
        }
        let badCompleted = ListeningSessionWirePayload(
            id: payload.id, deviceId: payload.deviceId, enclosureUrl: payload.enclosureUrl,
            episodeKey: payload.episodeKey, rssFeedUrl: nil, showTitle: "Show",
            episodeTitle: "Episode", artworkUrl: nil, startedAtMs: payload.startedAtMs,
            endedAtMs: payload.endedAtMs, timezoneOffsetMinutes: 480,
            localDay: payload.localDay, localHour: payload.localHour,
            audibleSeconds: 60, playbackRate: 1.0, startPositionSeconds: 0,
            endPositionSeconds: 60, episodeDurationSeconds: 120, completed: 2,
            createdAtMs: payload.createdAtMs
        )
        #expect(throws: APIClient.APIError.invalidBatch) {
            _ = try APIClient.encodeListeningSyncRequest(
                cursor: 0, expectedClearGeneration: 1, sessions: [badCompleted]
            )
        }
        let badDay = ListeningSessionWirePayload(
            id: payload.id, deviceId: payload.deviceId, enclosureUrl: payload.enclosureUrl,
            episodeKey: payload.episodeKey, rssFeedUrl: nil, showTitle: "Show",
            episodeTitle: "Episode", artworkUrl: nil, startedAtMs: payload.startedAtMs,
            endedAtMs: payload.endedAtMs, timezoneOffsetMinutes: 480,
            localDay: "2020-01-01", localHour: payload.localHour,
            audibleSeconds: 60, playbackRate: 1.0, startPositionSeconds: 0,
            endPositionSeconds: 60, episodeDurationSeconds: 120, completed: 1,
            createdAtMs: payload.createdAtMs
        )
        #expect(throws: APIClient.APIError.invalidBatch) {
            _ = try APIClient.encodeListeningSyncRequest(
                cursor: 0, expectedClearGeneration: 1, sessions: [badDay]
            )
        }

        // Count cap 100.
        let overCap = Array(repeating: payload, count: 101)
        #expect(throws: APIClient.APIError.invalidBatch) {
            _ = try APIClient.encodeListeningSyncRequest(
                cursor: 0, expectedClearGeneration: 1, sessions: overCap
            )
        }
        let atCap = try APIClient.encodeListeningSyncRequest(
            cursor: 0, expectedClearGeneration: 1, sessions: Array(repeating: payload, count: 100)
        )
        #expect(atCap.count <= APIClient.listeningSyncMaxBodyBytes)
    }

    @Test("POST /api/v2/listening/sync sends pinned requests, decodes acks/pages, and rejects oversized bodies")
    func syncListeningV2Contract() async throws {
        let payload = listeningPayload()
        let wireSession = ListeningSessionWireRow(
            id: payload.id, deviceId: payload.deviceId, enclosureUrl: payload.enclosureUrl,
            episodeKey: payload.episodeKey, rssFeedUrl: nil, showTitle: payload.showTitle,
            episodeTitle: payload.episodeTitle, artworkUrl: nil,
            startedAtMs: payload.startedAtMs, endedAtMs: payload.endedAtMs,
            timezoneOffsetMinutes: payload.timezoneOffsetMinutes,
            localDay: payload.localDay, localHour: payload.localHour,
            audibleSeconds: payload.audibleSeconds, playbackRate: payload.playbackRate,
            startPositionSeconds: payload.startPositionSeconds,
            endPositionSeconds: payload.endPositionSeconds,
            episodeDurationSeconds: payload.episodeDurationSeconds,
            completed: payload.completed, createdAtMs: payload.createdAtMs,
            serverSeq: 77
        )
        let responseBody = try JSONEncoder().encode(ListeningSessionSyncResponse(
            resetRequired: false,
            clearGeneration: 3,
            serverTimeMs: 1_770_000_500_000,
            acks: [
                ListeningSessionSyncAck(id: payload.id, status: .inserted, serverSeq: 77),
                ListeningSessionSyncAck(
                    id: UUID().uuidString.lowercased(), status: .rejected,
                    code: "INVALID", message: "nope"
                ),
            ],
            nextCursor: 12,
            hasMore: true,
            sessions: [wireSession]
        ))
        StreamProtocol.reset { _ in
            .response(
                status: 200,
                headers: ["Content-Type": "application/json"],
                chunks: [responseBody]
            )
        }
        let client = makePinnedClient()
        let response = try await client.syncListeningV2(
            expectedUID: "uid-a", expectedGeneration: 1,
            cursor: 4, expectedClearGeneration: 3, sessions: [payload]
        )
        #expect(response.resetRequired == false)
        #expect(response.clearGeneration == 3)
        #expect(response.serverTimeMs == 1_770_000_500_000)
        #expect(response.acks.map(\.status) == [.inserted, .rejected])
        #expect(response.acks.first?.serverSeq == 77)
        #expect(response.nextCursor == 12)
        #expect(response.hasMore)
        #expect(response.sessions.first?.serverSeq == 77)
        #expect(response.sessions.first?.id == payload.id)

        let request = try #require(StreamProtocol.requests().first)
        #expect(request.url?.absoluteString == "https://api.anycast.website/api/v2/listening/sync")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer uid-token")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let sent = try #require(
            JSONSerialization.jsonObject(with: L2ContractTests.ReplayProtocol.body(of: request)) as? [String: Any]
        )
        #expect(sent["cursor"] as? Int == 4)
        #expect(sent["expected_clear_generation"] as? Int == 3)
        #expect((sent["sessions"] as? [[String: Any]])?.count == 1)

        // Bootstrap request omits expected_clear_generation on the wire.
        StreamProtocol.reset { _ in
            .response(
                status: 200,
                headers: [:],
                chunks: [Data("""
                {"reset_required":false,"clear_generation":2,"server_time_ms":10,
                 "acks":[],"next_cursor":0,"has_more":false,"sessions":[]}
                """.utf8)]
            )
        }
        _ = try await client.syncListeningV2(
            expectedUID: "uid-a", expectedGeneration: 1,
            cursor: nil, expectedClearGeneration: nil, sessions: []
        )
        let bootstrapRequest = try #require(StreamProtocol.requests().first)
        let bootstrapSent = try #require(
            JSONSerialization.jsonObject(with: L2ContractTests.ReplayProtocol.body(of: bootstrapRequest)) as? [String: Any]
        )
        #expect(bootstrapSent["expected_clear_generation"] == nil)
        #expect(bootstrapSent["sessions"] is [Any])

        // 409 ACCOUNT_DELETING surfaces clearly without transport retry.
        StreamProtocol.reset { _ in
            .response(
                status: 409,
                headers: [:],
                chunks: [Data(#"{"error":{"code":"ACCOUNT_DELETING","message":"Account is being deleted","retryable":false}}"#.utf8)]
            )
        }
        do {
            _ = try await client.syncListeningV2(
                expectedUID: "uid-a", expectedGeneration: 1,
                cursor: 0, expectedClearGeneration: 2, sessions: [payload]
            )
            Issue.record("expected V2Error")
        } catch let error as V2Error {
            #expect(error.status == 409)
            #expect(error.code == "ACCOUNT_DELETING")
            #expect(error.retryable == false)
        }
        #expect(StreamProtocol.requests().count == 1)

        // Body over 256 KiB is rejected before emitting a request.
        let longSuffix = String(repeating: "x", count: 1_900)
        let largeEnclosure = "https://example.test/\(longSuffix)"
        let largeURL = "https://example.test/\(String(repeating: "y", count: 1_800))"
        let largePayload = ListeningSessionWirePayload(
            id: payload.id, deviceId: payload.deviceId, enclosureUrl: largeEnclosure,
            episodeKey: ListeningSessionRow.episodeKey(forEnclosureURL: largeEnclosure),
            rssFeedUrl: largeURL, showTitle: String(repeating: "S", count: 400),
            episodeTitle: String(repeating: "E", count: 900), artworkUrl: largeURL,
            startedAtMs: payload.startedAtMs, endedAtMs: payload.endedAtMs,
            timezoneOffsetMinutes: payload.timezoneOffsetMinutes,
            localDay: payload.localDay, localHour: payload.localHour,
            audibleSeconds: payload.audibleSeconds, playbackRate: payload.playbackRate,
            startPositionSeconds: payload.startPositionSeconds,
            endPositionSeconds: payload.endPositionSeconds,
            episodeDurationSeconds: payload.episodeDurationSeconds,
            completed: payload.completed, createdAtMs: payload.createdAtMs
        )
        let oversized = Array(repeating: largePayload, count: 60)
        StreamProtocol.reset { _ in
            .response(status: 200, headers: [:], chunks: [Data("{}".utf8)])
        }
        do {
            _ = try await client.syncListeningV2(
                expectedUID: "uid-a", expectedGeneration: 1,
                cursor: 0, expectedClearGeneration: 1, sessions: oversized
            )
            Issue.record("expected PAYLOAD_TOO_LARGE")
        } catch let error as V2Error {
            #expect(error.status == 413)
            #expect(error.code == "PAYLOAD_TOO_LARGE")
        }
        #expect(StreamProtocol.requests().isEmpty)
    }

    @Test("DELETE /api/v2/listening/data sends Idempotency-Key, decodes clear result, and rejects invalid keys")
    func clearListeningDataV2Contract() async throws {
        let key = UUID().uuidString.lowercased()
        StreamProtocol.reset { _ in
            .response(
                status: 200,
                headers: ["Content-Type": "application/json"],
                chunks: [Data(#"{"deleted":true,"clear_generation":7,"deleted_count":4}"#.utf8)]
            )
        }
        let client = makePinnedClient()
        let result = try await client.clearListeningDataV2(
            expectedUID: "uid-a", expectedGeneration: 1, idempotencyKey: key
        )
        #expect(result == ListeningSessionClearResponse(
            deleted: true, clearGeneration: 7, deletedCount: 4
        ))
        let request = try #require(StreamProtocol.requests().first)
        #expect(request.url?.absoluteString == "https://api.anycast.website/api/v2/listening/data")
        #expect(request.httpMethod == "DELETE")
        #expect(request.value(forHTTPHeaderField: "Idempotency-Key") == key)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer uid-token")

        // 409 ACCOUNT_DELETING handled as a V2 error.
        StreamProtocol.reset { _ in
            .response(
                status: 409,
                headers: [:],
                chunks: [Data(#"{"error":{"code":"ACCOUNT_DELETING","message":"Being deleted","retryable":false}}"#.utf8)]
            )
        }
        do {
            _ = try await client.clearListeningDataV2(
                expectedUID: "uid-a", expectedGeneration: 1, idempotencyKey: key
            )
            Issue.record("expected ACCOUNT_DELETING")
        } catch let error as V2Error {
            #expect(error.code == "ACCOUNT_DELETING")
        }

        // Invalid idempotency keys never leave the device.
        StreamProtocol.reset { _ in
            .response(status: 200, headers: [:], chunks: [Data("{}".utf8)])
        }
        for bad in ["", String(repeating: "a", count: 129), "line\nbreak"] {
            await #expect(throws: APIClient.APIError.invalidBatch) {
                _ = try await client.clearListeningDataV2(
                    expectedUID: "uid-a", expectedGeneration: 1, idempotencyKey: bad
                )
            }
        }
        #expect(StreamProtocol.requests().isEmpty)
    }

    @Test("Pinned transport retries re-validate UID and authGeneration before every retry attempt")
    func pinnedTransportRetryRevalidatesGeneration() async throws {
        let tokenCalls = L2ContractTests.Locked(0)
        let payload = listeningPayload()
        let api = APIClient(
            client: HTTPClient(protocolClasses: [StreamProtocol.self]),
            tokenProvider: { "token" },
            pinnedTokenProvider: { _, _, _ in
                let call = tokenCalls.with { value -> Int in
                    value += 1
                    return value
                }
                if call == 1 { return "token-1" }
                throw APIClient.APIError.uidMismatch
            },
            pinnedGenerationProvider: { 1 }
        )
        let attempts = L2ContractTests.Locked(0)
        StreamProtocol.reset { _ in
            attempts.with { $0 += 1 }
            return .failure(.timedOut)
        }
        do {
            _ = try await api.syncListeningV2(
                expectedUID: "uid-a", expectedGeneration: 1,
                cursor: 0, expectedClearGeneration: 1, sessions: [payload]
            )
            Issue.record("expected uidMismatch during retry validation")
        } catch let error as APIClient.APIError {
            #expect(error == .uidMismatch)
        }
        #expect(attempts.with { $0 } == 1, "no second transport attempt after generation mismatch")
        #expect(tokenCalls.with { $0 } == 2, "pinned provider re-validated before retry")
        #expect(StreamProtocol.requests().count == 1)
    }
}
