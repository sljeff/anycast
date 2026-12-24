import Foundation

/// URLSession wrapper carrying the HTTP contract red lines
/// (docs/migration/02 §6).
///
/// - **Retry**: only transport-level failures (URLError: network down,
///   timedOut, cannotConnect, …) retry — never HTTP 429/5xx. `reqWithAuth`
///   family: 2 total attempts; V2 share links: 3 total. Backoff mirrors the
///   Dart `retry` package: 200 ms base with ±25% jitter.
/// - **Timeouts**: request-scoped — 10 s (auth family + fetchWithRetry),
///   3 s (V2 share links); categories/top-channels carry no explicit timeout.
/// - **User-Agent**: own API requests send the native URLSession UA (backend
///   has no inbound UA filtering, verified — 02 §7); RSS fetches pin a
///   generic browser UA (K20).
public final class HTTPClient: Sendable {

    public struct Response: Sendable, Equatable {
        public let status: Int
        public let body: Data
        public let headers: [String: String]

        public var bodyString: String { String(decoding: body, as: UTF8.self) }
        public var is2xx: Bool { (200..<300).contains(status) }

        public init(status: Int, body: Data, headers: [String: String] = [:]) {
            self.status = status
            self.body = body
            self.headers = headers
        }

        /// Case-insensitive HTTP header lookup.
        public func header(_ name: String) -> String? {
            if let direct = headers[name] { return direct }
            let target = name.lowercased()
            return headers.first { $0.key.lowercased() == target }?.value
        }
    }

    /// Opened HTTP response with a live byte stream for SSE endpoints.
    public struct StreamResponse: Sendable {
        public let status: Int
        public let headers: [String: String]
        public let bytes: URLSession.AsyncBytes

        public var is2xx: Bool { (200..<300).contains(status) }

        public func header(_ name: String) -> String? {
            if let direct = headers[name] { return direct }
            let target = name.lowercased()
            return headers.first { $0.key.lowercased() == target }?.value
        }
    }

    public enum HTTPMethod: String, Sendable {
        case GET, POST, PUT, DELETE
    }

    public enum ClientError: Error, Equatable, Sendable {
        /// Transport failed after all attempts.
        case network(URLError)
        /// Not a transport failure — never retried by this client.
        case cancelled
    }

    public struct Request: Sendable {
        public var url: URL
        public var method: HTTPMethod
        public var headers: [String: String]
        public var body: Data?
        /// Total-request timeout (Dart `.timeout()` equivalent).
        public var timeout: TimeInterval?
        /// Overrides the native UA (RSS fetches pin a browser UA).
        public var userAgent: String?

        public init(url: URL, method: HTTPMethod = .GET,
                    headers: [String: String] = [:], body: Data? = nil,
                    timeout: TimeInterval? = nil, userAgent: String? = nil) {
            self.url = url
            self.method = method
            self.headers = headers
            self.body = body
            self.timeout = timeout
            self.userAgent = userAgent
        }
    }

    private let session: URLSession

    /// - Parameter protocolClasses: test hook — L2 replay injects a
    /// URLProtocol here; production passes nil.
    public init(protocolClasses: [AnyClass]? = nil) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        if let protocolClasses {
            configuration.protocolClasses = protocolClasses
        }
        self.session = URLSession(configuration: configuration)
    }

    /// Executes with the retry contract. `maxAttempts` = TOTAL attempts
    /// (Dart `retry(maxAttempts:)`), so 2 means one retry.
    ///
    /// `prepareAttempt` runs before EVERY attempt (including retries after
    /// backoff), letting UID/generation-pinned callers re-validate the
    /// session and rebuild their authorized request before it is sent. An
    /// error thrown there aborts immediately and is never retried.
    public func send(
        _ request: Request,
        maxAttempts: Int = 2,
        prepareAttempt: (@Sendable (_ attempt: Int) async throws -> Request)? = nil
    ) async throws -> Response {
        var lastError: Error = ClientError.network(
            URLError(.notConnectedToInternet)
        )
        let totalAttempts = max(1, maxAttempts)
        for attempt in 1...totalAttempts {
            let attemptRequest: Request
            if let prepareAttempt {
                attemptRequest = try await prepareAttempt(attempt)
            } else {
                attemptRequest = request
            }
            do {
                return try await sendOnce(attemptRequest)
            } catch let error as ClientError {
                if case .cancelled = error {
                    throw error // cancellation — never retried
                }
                lastError = error // transport failure — retryable
                if attempt < totalAttempts {
                    try? await Task.sleep(for: .milliseconds(Self.retryDelay))
                }
            } catch {
                lastError = error
                if attempt < totalAttempts {
                    try? await Task.sleep(for: .milliseconds(Self.retryDelay))
                }
            }
        }
        throw lastError
    }

    /// Single attempt, no retry.
    public func sendOnce(_ request: Request) async throws -> Response {
        #if DEBUG
        let traceStart = Date()
        if E2ELaunch.isOffline {
            RequestTrace.log(request, outcome: "offline-simulated", started: traceStart)
            throw ClientError.network(URLError(.notConnectedToInternet))
        }
        #endif
        let urlRequest = buildURLRequest(request)

        do {
            let (data, response) = try await session.data(for: urlRequest)
            guard let http = response as? HTTPURLResponse else {
                #if DEBUG
                RequestTrace.log(request, outcome: "non-http", started: traceStart)
                #endif
                throw ClientError.network(URLError(.badServerResponse))
            }
            #if DEBUG
            RequestTrace.log(request, outcome: "\(http.statusCode)", started: traceStart)
            #endif
            return Response(status: http.statusCode, body: data, headers: Self.extractHeaders(http))
        } catch let error as URLError {
            if error.code == .cancelled {
                throw ClientError.cancelled
            }
            #if DEBUG
            RequestTrace.log(request, outcome: "error:\(error.code.rawValue)", started: traceStart)
            #endif
            // Transport-level failure: the retryable family.
            throw ClientError.network(error)
        } catch is CancellationError {
            throw ClientError.cancelled
        } catch {
            #if DEBUG
            RequestTrace.log(request, outcome: "error:unknown", started: traceStart)
            #endif
            throw ClientError.network(URLError(.unknown, userInfo: [NSUnderlyingErrorKey: error]))
        }
    }

    /// Opens a streaming HTTP response (used by SSE chat V2). No automatic
    /// retry; structured concurrency cancellation terminates the stream.
    public func stream(_ request: Request) async throws -> StreamResponse {
        #if DEBUG
        if E2ELaunch.isOffline {
            throw ClientError.network(URLError(.notConnectedToInternet))
        }
        #endif
        let urlRequest = buildURLRequest(request)

        do {
            let (bytes, response) = try await session.bytes(for: urlRequest)
            guard let http = response as? HTTPURLResponse else {
                throw ClientError.network(URLError(.badServerResponse))
            }
            return StreamResponse(
                status: http.statusCode,
                headers: Self.extractHeaders(http),
                bytes: bytes
            )
        } catch let error as URLError {
            if error.code == .cancelled {
                throw ClientError.cancelled
            }
            throw ClientError.network(error)
        } catch is CancellationError {
            throw ClientError.cancelled
        } catch {
            throw ClientError.network(URLError(.unknown, userInfo: [NSUnderlyingErrorKey: error]))
        }
    }

    private func buildURLRequest(_ request: Request) -> URLRequest {
        var urlRequest = URLRequest(url: request.url)
        urlRequest.httpMethod = request.method.rawValue
        urlRequest.httpBody = request.body
        if let timeout = request.timeout {
            urlRequest.timeoutInterval = timeout
        }
        for (name, value) in request.headers {
            urlRequest.setValue(value, forHTTPHeaderField: name)
        }
        if let userAgent = request.userAgent {
            urlRequest.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
        return urlRequest
    }

    private static func extractHeaders(_ response: HTTPURLResponse) -> [String: String] {
        var out: [String: String] = [:]
        for (key, value) in response.allHeaderFields {
            if let k = key as? String {
                out[k] = "\(value)"
            }
        }
        return out
    }

    /// Dart retry package default: base 200 ms with factor-based exponential
    /// growth and ±25% jitter. The observed production paths never exceeded
    /// the first delay, so a single randomized base delay is used.
    static let retryDelay: UInt64 = {
        let jitter = Double.random(in: 0.75...1.25)
        return UInt64(200 * jitter)
    }()
}


#if DEBUG
/// Append-only request trace for isolated E2E runs. It records only method,
/// redacted route (plus opaque digest), outcome and duration — never raw
/// URLs, queries, headers, bodies, or credentials.
private enum RequestTrace {
    private static let lock = NSLock()

    static func log(_ request: HTTPClient.Request, outcome: String, started: Date) {
        guard let fileURL = E2ELaunch.traceFileURL else { return }
        let finished = Date()
        lock.lock()
        defer { lock.unlock() }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let route = OpaqueIdentity.redactedRoute(request.url)
        let line = "\(formatter.string(from: started)) | \(formatter.string(from: finished)) | "
            + "\(request.method.rawValue) \(route) | \(outcome) | "
            + "\(Int((finished.timeIntervalSince(started) * 1000).rounded()))ms\n"
        guard let data = line.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: fileURL) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
#endif
