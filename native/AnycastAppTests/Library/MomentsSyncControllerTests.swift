import Foundation
import Testing
import UIKit
@testable import AnycastKit
@testable import Anycast

/// End-to-end Moments sync, UID pinning, owner-scope isolation, and account
/// deletion behavior against a scripted HTTP transport.
@Suite(.serialized)
@MainActor
struct MomentsSyncControllerTests {

    // MARK: - Scripted HTTP transport

    nonisolated final class SyncProtocol: URLProtocol, @unchecked Sendable {
        nonisolated struct Recorded: Sendable {
            let method: String
            let url: URL
            let headers: [String: String]
            let body: Data

            var authorization: String? { headers["Authorization"] }
            var token: String? {
                authorization.flatMap { value -> String? in
                    guard value.hasPrefix("Bearer ") else { return nil }
                    return String(value.dropFirst("Bearer ".count))
                }
            }
        }

        nonisolated struct Outcome: @unchecked Sendable {
            var status: Int
            var body: Data
            var headers: [String: String]
            var failure: URLError.Code?
            var gate: DispatchSemaphore?

            static func response(status: Int = 200, body: Data = Data("{}".utf8), headers: [String: String] = ["Content-Type": "application/json"]) -> Outcome {
                Outcome(status: status, body: body, headers: headers, failure: nil, gate: nil)
            }

            static func failure(_ code: URLError.Code) -> Outcome {
                Outcome(status: 0, body: Data(), headers: [:], failure: code, gate: nil)
            }

            func gated(_ gate: DispatchSemaphore) -> Outcome {
                var copy = self
                copy.gate = gate
                return copy
            }
        }

        private static let lock = NSLock()
        nonisolated(unsafe) private static var handler: (@Sendable (Recorded) -> Outcome)?
        nonisolated(unsafe) private static var recorded: [Recorded] = []

        static func reset(_ handler: @escaping @Sendable (Recorded) -> Outcome) {
            lock.lock()
            self.handler = handler
            recorded = []
            lock.unlock()
        }

        static func records() -> [Recorded] {
            lock.lock()
            defer { lock.unlock() }
            return recorded
        }

        static func count() -> Int {
            lock.lock()
            defer { lock.unlock() }
            return recorded.count
        }

        static func body(of request: URLRequest) -> Data {
            if let data = request.httpBody { return data }
            guard let stream = request.httpBodyStream else { return Data() }
            stream.open()
            defer { stream.close() }
            var data = Data()
            let bufferSize = 4096
            let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
            defer { buffer.deallocate() }
            while stream.hasBytesAvailable {
                let read = stream.read(buffer, maxLength: bufferSize)
                if read <= 0 { break }
                data.append(buffer, count: read)
            }
            return data
        }

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            var headers: [String: String] = [:]
            for (key, value) in request.allHTTPHeaderFields ?? [:] {
                headers[key] = value
            }
            let record = Recorded(
                method: request.httpMethod ?? "GET",
                url: request.url!,
                headers: headers,
                body: Self.body(of: request)
            )
            Self.lock.lock()
            Self.recorded.append(record)
            let handler = Self.handler
            Self.lock.unlock()

            let outcome = handler?(record) ?? .response(status: 500)
            let client = self.client
            let url = request.url!
            DispatchQueue.global().async {
                outcome.gate?.wait()
                if let failure = outcome.failure {
                    client?.urlProtocol(self, didFailWithError: URLError(failure))
                    return
                }
                let response = HTTPURLResponse(
                    url: url, statusCode: outcome.status, httpVersion: "HTTP/1.1",
                    headerFields: outcome.headers
                )!
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                if !outcome.body.isEmpty {
                    client?.urlProtocol(self, didLoad: outcome.body)
                }
                client?.urlProtocolDidFinishLoading(self)
            }
        }

        override func stopLoading() {}
    }

    // MARK: - Helpers

    nonisolated private final class LockedBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        private var objects: [String: NSObject] = [:]
        init(_ value: T) { self.value = value }
        func get() -> T {
            lock.lock(); defer { lock.unlock() }; return value
        }
        func set(_ newValue: T) {
            lock.lock(); value = newValue; lock.unlock()
        }
        func identity(for key: String) -> NSObject {
            lock.lock(); defer { lock.unlock() }
            if let existing = objects[key] { return existing }
            let created = NSObject()
            objects[key] = created
            return created
        }
    }

    nonisolated private struct RequestBody: Decodable {
        let cursor: Int
        let upserts: [V2MomentUpsert]
    }

    nonisolated private static func requestBody(_ record: SyncProtocol.Recorded) throws -> RequestBody {
        try JSONDecoder().decode(RequestBody.self, from: record.body)
    }

    nonisolated private static func response(
        acks: [V2MomentAck] = [],
        changes: [V2MomentDTO] = [],
        nextCursor: Int = 1,
        hasMore: Bool = false,
        serverTimeMs: Int64 = 1_700_000_000_000
    ) -> SyncProtocol.Outcome {
        let value = V2MomentSyncResponse(
            serverTimeMs: serverTimeMs, acks: acks, nextCursor: nextCursor,
            hasMore: hasMore, changes: changes
        )
        return .response(body: try! JSONEncoder().encode(value))
    }

    nonisolated private static func dto(
        id: UUID,
        quote: String,
        episode: String? = nil,
        start: Int64 = 1_000,
        end: Int64 = 2_000,
        updatedAt: Int64 = 2_000,
        deletedAt: Int64? = nil,
        source: String = "transcript"
    ) -> V2MomentDTO {
        V2MomentDTO(
            id: id.uuidString.lowercased(),
            enclosureURL: episode ?? "https://example.test/ep-\(id.uuidString.lowercased()).mp3",
            rssFeedURL: "https://example.test/feed.xml",
            episodeTitle: "Episode",
            showTitle: "Show",
            artworkURL: nil,
            startMs: start,
            endMs: end,
            quoteText: quote,
            translationText: nil,
            note: nil,
            source: source,
            createdAtMs: 1_000,
            updatedAtMs: updatedAt,
            deletedAtMs: deletedAt,
            serverSeq: updatedAt
        )
    }

    private func makeAuth(uid: String? = nil) -> AuthController {
        let auth = AuthController()
        auth.setCurrentUID(uid)
        return auth
    }

    private func makeClient(
        auth: AuthController,
        refreshProvider: (@Sendable () async -> String?)? = nil
    ) -> APIClient {
        let snapshot = auth.requestSnapshot
        let identities = LockedBox<[String: NSObject]>([:])
        return APIClient(
            client: HTTPClient(protocolClasses: [SyncProtocol.self]),
            tokenProvider: {
                snapshot.current().uid.map { "token-\($0)" }
            },
            forceRefreshTokenProvider: refreshProvider,
            pinnedTokenProvider: AuthController.makePinnedTokenProvider(snapshot: snapshot) {
                guard let uid = snapshot.current().uid else { return nil }
                let identity = identities.identity(for: uid)
                return AuthController.PinnedRequestUser(uid: uid, identity: identity) { force in
                    if force, let refreshProvider, let token = try await refreshProvider() {
                        return token
                    }
                    return "token-\(uid)"
                }
            },
            pinnedGenerationProvider: { snapshot.current().generation }
        )
    }

    private func makeDatabase() async throws -> (AppDatabase, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("moments-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try await AppDatabase.openAt(
            directory.appendingPathComponent("anycast.db"), localeIdentifier: "en_US"
        )
        return (database, directory)
    }

    private func moment(
        id: UUID = UUID(),
        quote: String = "kept",
        episode: String = "https://example.test/ep.mp3",
        start: Int = 1_000,
        end: Int? = nil,
        at created: TimeInterval = 1_000
    ) -> Moment {
        Moment(
            id: id,
            enclosureURL: episode,
            rssFeedURL: "https://example.test/feed.xml",
            episodeTitle: "Episode",
            showTitle: "Show",
            startMilliseconds: start,
            endMilliseconds: end,
            text: quote,
            translation: nil,
            createdAt: Date(timeIntervalSince1970: created)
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

    nonisolated private static func waitForSignal(_ semaphore: DispatchSemaphore) -> Bool {
        semaphore.wait(timeout: .now() + 3) == .success
    }

    private func cleanup(_ database: AppDatabase, _ directory: URL) {
        try? database.queue.close()
        try? FileManager.default.removeItem(at: directory)
    }

    // MARK: - UID-pinned API

    @Test("UID-pinned send rejects mismatches before initial send and before a 401 refresh")
    func uidPinnedMismatchRejection() async throws {
        let auth = makeAuth(uid: "uid-A")
        defer { auth.setCurrentUID(nil) }
        let refreshCalls = LockedBox(0)
        let api = makeClient(auth: auth, refreshProvider: {
            refreshCalls.set(refreshCalls.get() + 1)
            return "refreshed-token"
        })
        let upsert = moment().asRow.syncUpsert

        // Active UID differs from expectedUID before any request is emitted.
        SyncProtocol.reset { _ in MomentsSyncControllerTests.response() }
        auth.setCurrentUID("uid-B")
        await #expect(throws: APIClient.APIError.uidMismatch) {
            _ = try await api.syncMomentsV2(expectedUID: "uid-A", cursor: 0, upserts: [])
        }
        #expect(SyncProtocol.count() == 0, "no request on pre-send mismatch")

        // Active UID changes while the initial 401 response is in flight:
        // the pinned helper must abort before refreshing/sending again.
        auth.setCurrentUID("uid-A")
        let arrived = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let firstSeen = LockedBox(false)
        SyncProtocol.reset { _ in
            let outcome = SyncProtocol.Outcome.response(
                status: 401,
                body: Data(#"{"error":{"code":"UNAUTHORIZED","message":"Expired","retryable":false}}"#.utf8)
            )
            if !firstSeen.get() {
                firstSeen.set(true)
                arrived.signal()
                return outcome.gated(release)
            }
            return outcome
        }
        let task = Task {
            try await api.syncMomentsV2(expectedUID: "uid-A", cursor: 0, upserts: [upsert])
        }
        let waited = await Task.detached { MomentsSyncControllerTests.waitForSignal(arrived) }.value
        #expect(waited)
        auth.setCurrentUID("uid-B")
        release.signal()

        await #expect(throws: APIClient.APIError.uidMismatch) {
            _ = try await task.value
        }
        #expect(SyncProtocol.count() == 1, "the 401 refresh path sends nothing after UID changes")
        #expect(refreshCalls.get() == 0, "forced refresh is not invoked after UID changes")
    }

    @Test("A→B→A between initial DELETE send and 401 refresh aborts without touching the new A session")
    func uidPinnedGenerationRejectsABABetweenInitialSendAnd401Refresh() async throws {
        let auth = makeAuth(uid: "uid-A")
        defer { auth.setCurrentUID(nil) }
        let initialGeneration = auth.authGeneration
        let refreshCalls = LockedBox(0)
        let api = makeClient(auth: auth, refreshProvider: {
            refreshCalls.set(refreshCalls.get() + 1)
            return "refreshed-token"
        })
        let arrived = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let firstSeen = LockedBox(false)
        SyncProtocol.reset { record in
            if record.method == "DELETE" {
                let outcome = SyncProtocol.Outcome.response(
                    status: 401,
                    body: Data(#"{"error":{"code":"UNAUTHORIZED","message":"Expired","retryable":false}}"#.utf8)
                )
                if !firstSeen.get() {
                    firstSeen.set(true)
                    arrived.signal()
                    return outcome.gated(release)
                }
                return outcome
            }
            return MomentsSyncControllerTests.response(changes: [], nextCursor: 1)
        }
        let task = Task {
            try await api.deleteMeV2(
                expectedUID: "uid-A",
                expectedGeneration: initialGeneration
            )
        }
        let saw = await Task.detached { MomentsSyncControllerTests.waitForSignal(arrived) }.value
        #expect(saw)
        auth.setCurrentUID("uid-B")
        auth.setCurrentUID("uid-A")
        let freshAGeneration = auth.authGeneration
        #expect(freshAGeneration != initialGeneration)
        release.signal()

        await #expect(throws: APIClient.APIError.uidMismatch) {
            _ = try await task.value
        }
        #expect(SyncProtocol.count() == 1, "no request is sent with the new A session")
        #expect(refreshCalls.get() == 0, "401 refresh is pinned to the original generation")
        #expect(auth.currentUID == "uid-A")
        #expect(auth.authGeneration == freshAGeneration)
    }

    @Test("syncMomentsV2 enforces the 40-upsert cap, emits explicit nulls, and decodes acks/changes")
    func syncRequestContract() async throws {
        let auth = makeAuth(uid: "uid-A")
        defer { auth.setCurrentUID(nil) }
        let api = makeClient(auth: auth)
        SyncProtocol.reset { _ in MomentsSyncControllerTests.response() }
        let id = UUID()
        let upsert = V2MomentUpsert(
            id: id.uuidString.lowercased(),
            enclosureURL: "https://example.test/ep.mp3",
            rssFeedURL: nil,
            episodeTitle: "Ep",
            showTitle: "Show",
            artworkURL: nil,
            startMs: 10,
            endMs: 20,
            quoteText: "quote",
            translationText: nil,
            note: nil,
            source: "transcript",
            createdAtMs: 100,
            updatedAtMs: 200,
            deletedAtMs: nil
        )

        await #expect(throws: APIClient.APIError.invalidBatch) {
            _ = try await api.syncMomentsV2(
                expectedUID: "uid-A", cursor: 0,
                upserts: Array(repeating: upsert, count: 41)
            )
        }
        #expect(SyncProtocol.count() == 0)

        let authoritative = MomentsSyncControllerTests.dto(id: id, quote: "server wins", updatedAt: 9_000, deletedAt: 9_500)
        SyncProtocol.reset { _ in
            return MomentsSyncControllerTests.response(
                acks: [
                    V2MomentAck(id: id.uuidString.lowercased(), status: .conflictServerWon,
                                serverSeq: 12, authoritative: authoritative)
                ],
                changes: [authoritative],
                nextCursor: 17,
                hasMore: true,
                serverTimeMs: 5_555
            )
        }
        let reply = try await api.syncMomentsV2(expectedUID: "uid-A", cursor: 3, upserts: [upsert])
        #expect(reply.serverTimeMs == 5_555)
        #expect(reply.nextCursor == 17)
        #expect(reply.hasMore)
        #expect(reply.acks.first?.status == .conflictServerWon)
        #expect(reply.acks.first?.authoritative?.quoteText == "server wins")
        #expect(reply.changes.first?.deletedAtMs == 9_500)

        let record = try #require(SyncProtocol.records().first)
        #expect(record.url.absoluteString == "https://api.anycast.website/api/v2/moments/sync")
        #expect(record.method == "POST")
        #expect(record.authorization == "Bearer token-uid-A")
        #expect(record.headers["Content-Type"] == "application/json")
        let sent = try MomentsSyncControllerTests.requestBody(record)
        #expect(sent.cursor == 3)
        #expect(sent.upserts.count == 1)
        let raw = try JSONSerialization.jsonObject(with: record.body) as! [String: Any]
        let sentUpsert = (raw["upserts"] as! [[String: Any]])[0]
        #expect(sentUpsert.keys.contains("rss_feed_url"))
        #expect(sentUpsert["rss_feed_url"] is NSNull, "optional fields encode as explicit null")
        #expect(sentUpsert["deleted_at_ms"] is NSNull)
    }

    // MARK: - Auth transitions

    @Test("A→nil→B during startup discards A's stale response and syncs B only")
    func startupTransitionRejectsStaleResponse() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory,
            debounceDelay: .milliseconds(30), retryDelay: .milliseconds(30)
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let rowA = UUID()
        let rowB = UUID()
        let arrivedA = DispatchSemaphore(value: 0)
        let releaseA = DispatchSemaphore(value: 0)
        let blockedA = LockedBox(false)

        SyncProtocol.reset { record in
            if record.token == "token-uid-A" {
                let outcome = MomentsSyncControllerTests.response(
                    changes: [MomentsSyncControllerTests.dto(id: rowA, quote: "stale A change")],
                    nextCursor: 11, hasMore: false
                )
                if !blockedA.get() {
                    blockedA.set(true)
                    arrivedA.signal()
                    return outcome.gated(releaseA)
                }
                return outcome
            }
            return MomentsSyncControllerTests.response(
                changes: [MomentsSyncControllerTests.dto(id: rowB, quote: "fresh B change")],
                nextCursor: 22, hasMore: false
            )
        }

        await controller.start()
        let sawA = await Task.detached { MomentsSyncControllerTests.waitForSignal(arrivedA) }.value
        #expect(sawA)

        auth.setCurrentUID(nil)
        #expect(controller.status == .signedOut)
        auth.setCurrentUID("uid-B")

        try await waitUntil {
            let cursorB = try await database.momentRepository().momentsCursor(ownerScope: "uid-B")
            let rowsB = try await database.momentRepository().listActive(ownerScope: "uid-B")
            return cursorB == 22 && rowsB.map(\.id) == [rowB.uuidString.lowercased()]
        }

        releaseA.signal()
        try await Task.sleep(for: .milliseconds(200))

        let repository = database.momentRepository()
        #expect(try await repository.listActive(ownerScope: "uid-A").isEmpty,
                "A's late response must not commit under the new auth generation")
        #expect(try await repository.momentsCursor(ownerScope: "uid-A") == 0)
        #expect(try await repository.listActive(ownerScope: "uid-B").map(\.quoteText) == ["fresh B change"])
        #expect(try await repository.momentsCursor(ownerScope: "uid-B") == 22)
        #expect(controller.status == .synced)
        #expect(auth.authGeneration >= 3)
    }

    @Test("A→B during the 401 path aborts refresh and lets B sync")
    func refreshTransitionRejectsStaleAccount() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        defer { auth.setCurrentUID(nil) }
        let refreshCalls = LockedBox(0)
        let api = makeClient(auth: auth, refreshProvider: {
            refreshCalls.set(refreshCalls.get() + 1)
            return "refreshed-token"
        })
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory,
            debounceDelay: .milliseconds(30), retryDelay: .milliseconds(30)
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let arrivedA = DispatchSemaphore(value: 0)
        let releaseA = DispatchSemaphore(value: 0)
        let blockedA = LockedBox(false)

        SyncProtocol.reset { record in
            if record.token == "token-uid-A" {
                let outcome = SyncProtocol.Outcome.response(
                    status: 401,
                    body: Data(#"{"error":{"code":"UNAUTHORIZED","message":"Expired","retryable":false}}"#.utf8)
                )
                if !blockedA.get() {
                    blockedA.set(true)
                    arrivedA.signal()
                    return outcome.gated(releaseA)
                }
                return outcome
            }
            return MomentsSyncControllerTests.response(changes: [], nextCursor: 31, hasMore: false)
        }

        await controller.start()
        let sawA = await Task.detached { MomentsSyncControllerTests.waitForSignal(arrivedA) }.value
        #expect(sawA)
        auth.setCurrentUID("uid-B")

        try await waitUntil {
            let cursorB = try await database.momentRepository().momentsCursor(ownerScope: "uid-B")
            return cursorB == 31 && controller.status == .synced
        }
        releaseA.signal()
        try await Task.sleep(for: .milliseconds(100))
        #expect(refreshCalls.get() == 0, "no refresh under a changed account")
        #expect(SyncProtocol.records().contains { $0.token == "token-uid-B" })
        #expect(!SyncProtocol.records().contains { $0.authorization == "Bearer refreshed-token" })
        #expect(try await database.momentRepository().momentsCursor(ownerScope: "uid-A") == 0)
    }

    @Test("A→nil during page apply rejects the stale changes before any database commit")
    func pageApplyTransitionRejectsStaleChanges() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory,
            debounceDelay: .milliseconds(30), retryDelay: .milliseconds(30)
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let staleID = UUID()
        let arrived = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let blocked = LockedBox(false)

        SyncProtocol.reset { _ in
            let outcome = MomentsSyncControllerTests.response(
                changes: [MomentsSyncControllerTests.dto(id: staleID, quote: "must not land")],
                nextCursor: 44, hasMore: true
            )
            if !blocked.get() {
                blocked.set(true)
                arrived.signal()
                return outcome.gated(release)
            }
            return outcome
        }

        await controller.start()
        let saw = await Task.detached { MomentsSyncControllerTests.waitForSignal(arrived) }.value
        #expect(saw)
        auth.setCurrentUID(nil)
        release.signal()
        try await Task.sleep(for: .milliseconds(200))

        let repository = database.momentRepository()
        #expect(try await repository.listActive(ownerScope: "uid-A").isEmpty)
        #expect(try await repository.momentsCursor(ownerScope: "uid-A") == 0)
        #expect(controller.status == .signedOut)
    }

    // MARK: - Owner scope

    @Test("The same UUID lives independently in different owner scopes")
    func sameUUIDSeparateScopes() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: nil)
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let shared = UUID()
        let repository = database.momentRepository()

        #expect(try await controller.addMoment(moment(id: shared, quote: "anon")) == .added)
        auth.setCurrentUID("uid-A")
        #expect(try await controller.addMoment(moment(id: shared, quote: "A")) == .added)
        auth.setCurrentUID("uid-B")
        #expect(try await controller.addMoment(moment(id: shared, quote: "B")) == .added)

        #expect(try await repository.listActive(ownerScope: "").map(\.quoteText) == ["anon"])
        #expect(try await repository.listActive(ownerScope: "uid-A").map(\.quoteText) == ["A"])
        #expect(try await repository.listActive(ownerScope: "uid-B").map(\.quoteText) == ["B"])

        #expect(try await controller.removeMoment(id: shared) == true)
        #expect(try await repository.listActive(ownerScope: "uid-B").isEmpty)
        #expect(try await repository.listActive(ownerScope: "uid-A").count == 1)
        #expect(try await repository.listActive(ownerScope: "").count == 1)
    }

    @Test("Signed-out reads/writes/edits/deletes stay on ownerScope == '' and retained account rows stay hidden")
    func signedOutIsolationAndRetainedRows() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: nil)
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory,
            debounceDelay: .milliseconds(30), retryDelay: .milliseconds(30)
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let repository = database.momentRepository()
        SyncProtocol.reset { record in
            let body = try! MomentsSyncControllerTests.requestBody(record)
            return MomentsSyncControllerTests.response(
                acks: body.upserts.map { V2MomentAck(id: $0.id, status: .applied, serverSeq: 1) },
                changes: [],
                nextCursor: 1
            )
        }

        await controller.start()
        #expect(controller.status == .signedOut)

        let anon = moment(id: UUID(), quote: "signed-out row")
        #expect(try await controller.addMoment(anon) == .added)
        #expect(controller.status == .signedOut, "signed-out mutation never starts a sync")
        _ = try await repository.update(
            ownerScope: "", id: anon.canonicalID,
            quoteText: "edited signed-out", translationText: nil, note: nil
        )
        #expect(try await controller.activeMoments().map(\.text) == ["edited signed-out"])
        #expect(SyncProtocol.count() == 0)

        auth.setCurrentUID("uid-A")
        try await waitUntil {
            let rows = try await repository.listActive(ownerScope: "uid-A")
            let cursor = try await repository.syncStateValue(forKey: "moments_cursor:uid-A")
            return rows.count == 1 && cursor == "1"
        }
        #expect(try await controller.activeMoments().map(\.text) == ["edited signed-out"])
        let accountRow = moment(
            id: UUID(), quote: "A-only row", episode: "https://example.test/account-only.mp3"
        )
        #expect(try await controller.addMoment(accountRow) == .added)
        try await waitUntil {
            controller.status == .synced
        }

        // Sign out: account rows remain on disk but signed-out reads see only "".
        auth.setCurrentUID(nil)
        #expect(controller.status == .signedOut)
        #expect(try await controller.activeMoments().isEmpty)
        #expect(try await repository.listActive(ownerScope: "uid-A").count == 2)
        let anonAfterSignOut = moment(id: UUID(), quote: "new signed-out row")
        #expect(try await controller.addMoment(anonAfterSignOut) == .added)
        #expect(try await controller.removeMoment(id: anonAfterSignOut.id) == true)
        #expect(try await controller.activeMoments().isEmpty)

        // Sign back in as the same account: account rows return, and the
        // still-anonymous first row is not duplicated.
        auth.setCurrentUID("uid-A")
        try await waitUntil {
            try await repository.listActive(ownerScope: "uid-A").count == 2
        }
        #expect(Set(try await controller.activeMoments().map(\.text)) == ["edited signed-out", "A-only row"])

        // Another account sees none of A's rows.
        auth.setCurrentUID("uid-B")
        try await waitUntil {
            controller.status == .synced
        }
        #expect(try await controller.activeMoments().isEmpty)
        #expect(try await repository.listActive(ownerScope: "uid-A").count == 2)
    }

    // MARK: - Sync apply semantics

    @Test("In-flight local edits keep dirty and are uploaded again after an older applied ack")
    func inFlightEditProtectedByRevision() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory,
            debounceDelay: .milliseconds(30), retryDelay: .milliseconds(30)
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let repository = database.momentRepository()
        let id = UUID()
        try await repository.add(moment(id: id, quote: "original"), ownerScope: "uid-A")

        let arrivedFirst = DispatchSemaphore(value: 0)
        let releaseFirst = DispatchSemaphore(value: 0)
        let firstBlocked = LockedBox(false)
        let uploads = LockedBox<[[V2MomentUpsert]]>([])

        SyncProtocol.reset { record in
            let body = try! MomentsSyncControllerTests.requestBody(record)
            if !body.upserts.isEmpty {
                uploads.set(uploads.get() + [body.upserts])
            }
            if !body.upserts.isEmpty && !firstBlocked.get() {
                firstBlocked.set(true)
                arrivedFirst.signal()
                // An older applied ack plus a server change for the same row.
                let outcome = MomentsSyncControllerTests.response(
                    acks: [V2MomentAck(id: id.uuidString.lowercased(), status: .applied, serverSeq: 1)],
                    changes: [MomentsSyncControllerTests.dto(id: id, quote: "server stale change", updatedAt: 2_500)],
                    nextCursor: 1
                )
                return outcome.gated(releaseFirst)
            }
            return MomentsSyncControllerTests.response(
                acks: body.upserts.map {
                    V2MomentAck(id: $0.id, status: .applied, serverSeq: 2)
                },
                changes: [],
                nextCursor: 2,
                serverTimeMs: 6_666
            )
        }

        await controller.start()
        let sawFirst = await Task.detached { MomentsSyncControllerTests.waitForSignal(arrivedFirst) }.value
        #expect(sawFirst)

        // Edit while the first request is in flight: localRevision becomes 2.
        try await repository.update(
            ownerScope: "uid-A", id: id.uuidString, quoteText: "edited in flight",
            translationText: nil, note: nil
        )
        releaseFirst.signal()

        try await waitUntil {
            let row = try await repository.fetch(ownerScope: "uid-A", id: id.uuidString)
            return row?.dirty == 0 && row?.syncedAt == 6_666 && controller.status == .synced
        }

        let row = try #require(try await repository.fetch(ownerScope: "uid-A", id: id.uuidString))
        #expect(row.quoteText == "edited in flight", "stale change and ack did not overwrite the newer edit")
        #expect(row.localRevision == 2)
        #expect(row.dirty == 0)
        #expect(row.syncedAt == 6_666)
        let sentBatches = uploads.get()
        #expect(sentBatches.count == 2)
        #expect(sentBatches[0].first?.quoteText == "original")
        #expect(sentBatches[1].first?.quoteText == "edited in flight")
    }

    @Test("conflict_server_won applies authoritative content and tombstones without re-dirtying")
    func conflictServerWonConvergence() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory,
            debounceDelay: .milliseconds(30), retryDelay: .milliseconds(30)
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let repository = database.momentRepository()
        let activeID = UUID()
        let tombstoneID = UUID()
        try await repository.add(
            moment(id: activeID, quote: "local active", episode: "https://example.test/conflict-active.mp3"),
            ownerScope: "uid-A"
        )
        try await repository.add(
            moment(id: tombstoneID, quote: "local tombstone", episode: "https://example.test/conflict-tombstone.mp3"),
            ownerScope: "uid-A"
        )

        let serverActive = MomentsSyncControllerTests.dto(id: activeID, quote: "server wins", updatedAt: 9_000, deletedAt: nil)
        let serverTombstone = MomentsSyncControllerTests.dto(id: tombstoneID, quote: "server deleted", updatedAt: 9_100, deletedAt: 9_200)
        let sentBatches = LockedBox(0)

        SyncProtocol.reset { record in
            let body = try! MomentsSyncControllerTests.requestBody(record)
            guard !body.upserts.isEmpty else {
                return MomentsSyncControllerTests.response(changes: [], nextCursor: 5)
            }
            sentBatches.set(sentBatches.get() + 1)
            let ids = Set(body.upserts.map(\.id))
            if ids.contains(activeID.uuidString.lowercased()) {
                return MomentsSyncControllerTests.response(
                    acks: [V2MomentAck(id: activeID.uuidString.lowercased(), status: .conflictServerWon,
                                       serverSeq: 8, authoritative: serverActive)],
                    nextCursor: 5,
                    serverTimeMs: 7_777
                )
            }
            return MomentsSyncControllerTests.response(
                acks: [V2MomentAck(id: tombstoneID.uuidString.lowercased(), status: .conflictServerWon,
                                   serverSeq: 9, authoritative: serverTombstone)],
                nextCursor: 6,
                serverTimeMs: 7_778
            )
        }

        await controller.start()
        try await waitUntil {
            let a = try await repository.fetch(ownerScope: "uid-A", id: activeID.uuidString)
            let t = try await repository.fetch(ownerScope: "uid-A", id: tombstoneID.uuidString)
            return a?.dirty == 0 && t?.dirty == 0 && controller.status == .synced
        }

        let active = try #require(try await repository.fetch(ownerScope: "uid-A", id: activeID.uuidString))
        #expect(active.quoteText == "server wins")
        #expect(active.updatedAt == 9_000)
        #expect(active.dirty == 0)
        #expect(active.syncRejected == 0)
        #expect(active.syncedAt == 7_777)
        #expect(active.localRevision == 1)

        let tombstone = try #require(try await repository.fetch(ownerScope: "uid-A", id: tombstoneID.uuidString))
        #expect(tombstone.deletedAt == 9_200)
        #expect(tombstone.dirty == 0)
        #expect(tombstone.syncedAt == 7_778)
        #expect(try await repository.listActive(ownerScope: "uid-A").map(\.id) == [activeID.uuidString.lowercased()])
        #expect(try await repository.pendingCount(ownerScope: "uid-A") == 0)
        #expect(sentBatches.get() == 1 || sentBatches.get() == 2)
    }

    @Test("Multi-batch upload drains all rows in <= 40 chunks and stops when has_more is false")
    func multiBatchUploadDrain() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory,
            debounceDelay: .milliseconds(30), retryDelay: .milliseconds(30)
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let repository = database.momentRepository()
        let ids = (0..<85).map { _ in UUID() }
        for (index, id) in ids.enumerated() {
            try await repository.add(
                moment(id: id, quote: "row \(index)", episode: "https://example.test/\(id.uuidString).mp3"),
                ownerScope: "uid-A"
            )
        }

        let batchSizes = LockedBox<[Int]>([])
        let rawSizes = LockedBox<[Int]>([])
        let cursors = LockedBox<[Int]>([])

        SyncProtocol.reset { record in
            let body = try! MomentsSyncControllerTests.requestBody(record)
            batchSizes.set(batchSizes.get() + [body.upserts.count])
            rawSizes.set(rawSizes.get() + [record.body.count])
            cursors.set(cursors.get() + [body.cursor])
            return MomentsSyncControllerTests.response(
                acks: body.upserts.map {
                    V2MomentAck(id: $0.id, status: .applied, serverSeq: Int64(body.cursor + 1))
                },
                changes: [],
                nextCursor: body.cursor + 1,
                hasMore: false
            )
        }

        await controller.start()
        try await waitUntil(timeout: .seconds(10)) {
            let pending = try await repository.pendingCount(ownerScope: "uid-A")
            return pending == 0 && controller.status == .synced
        }

        #expect(batchSizes.get() == [40, 40, 5], "three batches, never more than 40 upserts")
        #expect(cursors.get() == [0, 1, 2])
        #expect(rawSizes.get().allSatisfy { $0 < APIClient.momentSyncMaxBodyBytes })
        #expect(try await repository.momentsCursor(ownerScope: "uid-A") == 3)
        let rows = try await repository.listActive(ownerScope: "uid-A")
        #expect(rows.count == 85)
        #expect(rows.allSatisfy { $0.dirty == 0 && $0.syncedAt == 1_700_000_000_000 })
    }

    @Test("Pull pages drain while has_more stays true until false")
    func pullPagesDrain() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory,
            debounceDelay: .milliseconds(30), retryDelay: .milliseconds(30)
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let page1 = UUID()
        let page2 = UUID()
        let cursors = LockedBox<[Int]>([])

        SyncProtocol.reset { record in
            let body = try! MomentsSyncControllerTests.requestBody(record)
            cursors.set(cursors.get() + [body.cursor])
            switch body.cursor {
            case 0:
                return MomentsSyncControllerTests.response(
                    changes: [MomentsSyncControllerTests.dto(id: page1, quote: "page 1")],
                    nextCursor: 10, hasMore: true
                )
            case 10:
                return MomentsSyncControllerTests.response(
                    changes: [MomentsSyncControllerTests.dto(id: page2, quote: "page 2")],
                    nextCursor: 20, hasMore: false
                )
            default:
                return MomentsSyncControllerTests.response(changes: [], nextCursor: body.cursor)
            }
        }

        await controller.start()
        try await waitUntil {
            controller.status == .synced
        }

        #expect(cursors.get() == [0, 10], "stops as soon as has_more becomes false")
        let rows = try await database.momentRepository().listActive(ownerScope: "uid-A")
        #expect(Set(rows.map(\.quoteText)) == ["page 1", "page 2"])
        #expect(try await database.momentRepository().momentsCursor(ownerScope: "uid-A") == 20)
    }

    @Test("Rejected rows stay preserved locally and never block later queue drain")
    func syncRejectedIsolation() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory,
            debounceDelay: .milliseconds(30), retryDelay: .milliseconds(30)
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let repository = database.momentRepository()
        let id1 = UUID()
        let badID = UUID()
        let id3 = UUID()
        try await repository.add(moment(id: id1, quote: "one", episode: "https://example.test/1.mp3"), ownerScope: "uid-A")
        try await repository.add(moment(id: badID, quote: "bad legacy", episode: "https://example.test/2.mp3"), ownerScope: "uid-A")
        try await repository.add(moment(id: id3, quote: "three", episode: "https://example.test/3.mp3"), ownerScope: "uid-A")

        let sentRowIDs = LockedBox<[[String]]>([])
        SyncProtocol.reset { record in
            let body = try! MomentsSyncControllerTests.requestBody(record)
            guard !body.upserts.isEmpty else {
                return MomentsSyncControllerTests.response(changes: [], nextCursor: 5)
            }
            sentRowIDs.set(sentRowIDs.get() + [body.upserts.map(\.id)])
            let acks = body.upserts.map { upsert -> V2MomentAck in
                if upsert.id == badID.uuidString.lowercased() {
                    return V2MomentAck(id: upsert.id, status: .rejected, code: "INVALID_MOMENT",
                                       message: "rejected by server")
                }
                return V2MomentAck(id: upsert.id, status: .applied, serverSeq: 1)
            }
            return MomentsSyncControllerTests.response(acks: acks, nextCursor: 5)
        }

        await controller.start()
        try await waitUntil {
            controller.status == .partial
        }
        #expect(controller.rejectedCount == 1)
        #expect(try await repository.pendingCount(ownerScope: "uid-A") == 0)
        let bad = try #require(try await repository.fetch(ownerScope: "uid-A", id: badID.uuidString))
        #expect(bad.quoteText == "bad legacy", "rejected row is preserved locally")
        #expect(bad.syncRejected == 1)
        #expect(bad.dirty == 0)
        #expect(try await repository.listActive(ownerScope: "uid-A").count == 3)

        // A later mutation uploads only the new row; the rejected row stays untouched.
        let laterID = UUID()
        let later = moment(id: laterID, quote: "later", episode: "https://example.test/4.mp3")
        try await repository.add(later, ownerScope: "uid-A")
        try await waitUntil {
            let row = try await repository.fetch(ownerScope: "uid-A", id: laterID.uuidString)
            return row?.dirty == 0 && controller.status == .partial
        }
        #expect(controller.rejectedCount == 1)
        let allSent = sentRowIDs.get().flatMap { $0 }
        #expect(allSent.contains(laterID.uuidString.lowercased()))
        #expect(allSent.filter { $0 == badID.uuidString.lowercased() }.count == 1,
                "rejected row is excluded from future batches")
        let badAfter = try #require(try await repository.fetch(ownerScope: "uid-A", id: badID.uuidString))
        #expect(badAfter.syncRejected == 1)
        #expect(badAfter.quoteText == "bad legacy")
    }

    @Test("An individually oversized row is rejected locally without blocking smaller rows")
    func oversizedRowLocallyRejected() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory,
            debounceDelay: .milliseconds(30), retryDelay: .milliseconds(30)
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let repository = database.momentRepository()
        let hugeID = UUID()
        let smallID = UUID()
        try await repository.add(
            moment(id: hugeID, quote: String(repeating: "x", count: 300_000),
                   episode: "https://example.test/huge.mp3"),
            ownerScope: "uid-A"
        )
        try await repository.add(
            moment(id: smallID, quote: "small", episode: "https://example.test/small.mp3"),
            ownerScope: "uid-A"
        )
        let sent = LockedBox<[String]>([])

        SyncProtocol.reset { record in
            let body = try! MomentsSyncControllerTests.requestBody(record)
            sent.set(sent.get() + body.upserts.map(\.id))
            return MomentsSyncControllerTests.response(
                acks: body.upserts.map { V2MomentAck(id: $0.id, status: .applied, serverSeq: 1) },
                nextCursor: 1
            )
        }

        await controller.start()
        try await waitUntil {
            let pending = try await repository.pendingCount(ownerScope: "uid-A")
            return controller.status == .partial && pending == 0
        }
        #expect(controller.rejectedCount == 1)
        #expect(!sent.get().contains(hugeID.uuidString.lowercased()),
                "oversized row is never put in an illegal request")
        #expect(sent.get().contains(smallID.uuidString.lowercased()))
        #expect(SyncProtocol.records().allSatisfy { $0.body.count < APIClient.momentSyncMaxBodyBytes })
        let huge = try #require(try await repository.fetch(ownerScope: "uid-A", id: hugeID.uuidString))
        #expect(huge.syncRejected == 1)
        #expect(huge.dirty == 0)
        #expect(huge.quoteText.count == 300_000)
        let small = try #require(try await repository.fetch(ownerScope: "uid-A", id: smallID.uuidString))
        #expect(small.dirty == 0)
    }

    // MARK: - Triggers, status, retries

    @Test("Local mutations debounce 2s-equivalent delay; foreground sync is throttled")
    func debounceAndForegroundThrottle() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let clock = LockedBox(Date(timeIntervalSince1970: 10_000))
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory,
            debounceDelay: .milliseconds(200), foregroundThrottle: 60, retryDelay: .milliseconds(30),
            now: { clock.get() }
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let repository = database.momentRepository()
        SyncProtocol.reset { record in
            let body = try! MomentsSyncControllerTests.requestBody(record)
            return MomentsSyncControllerTests.response(
                acks: body.upserts.map { V2MomentAck(id: $0.id, status: .applied, serverSeq: 1) },
                changes: [],
                nextCursor: body.cursor + 1
            )
        }

        await controller.start()
        try await waitUntil { controller.status == .synced }
        let initialRequests = SyncProtocol.count()

        let local = moment(id: UUID(), quote: "debounced")
        try await repository.add(local, ownerScope: "uid-A")
        try await waitUntil { controller.status == .pending }
        try await Task.sleep(for: .milliseconds(60))
        #expect(SyncProtocol.count() == initialRequests, "not sent before the debounce window")

        try await waitUntil {
            let row = try await repository.fetch(ownerScope: "uid-A", id: local.canonicalID)
            return row?.dirty == 0 && controller.status == .synced
        }
        let afterDebounce = SyncProtocol.count()
        #expect(afterDebounce == initialRequests + 1)

        // Foreground sync: first call runs, an immediate second is throttled.
        controller.applicationDidBecomeActive()
        try await waitUntil { SyncProtocol.count() == afterDebounce + 1 }
        try await waitUntil { controller.status == .synced }
        let afterFirstForeground = SyncProtocol.count()
        controller.applicationDidBecomeActive()
        try await Task.sleep(for: .milliseconds(120))
        #expect(SyncProtocol.count() == afterFirstForeground, "foreground is throttled for 60 s")

        clock.set(clock.get().addingTimeInterval(61))
        controller.applicationDidBecomeActive()
        try await waitUntil { SyncProtocol.count() == afterFirstForeground + 1 }
    }

    @Test("Transient network failures retry silently; 409 ACCOUNT_DELETING stops retries for that account")
    func silentRetryAndAccountDeletingStop() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory,
            debounceDelay: .milliseconds(30), retryDelay: .milliseconds(40)
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let attempts = LockedBox(0)
        SyncProtocol.reset { record in
            attempts.set(attempts.get() + 1)
            if attempts.get() <= 2 {
                return .failure(.notConnectedToInternet)
            }
            return MomentsSyncControllerTests.response(changes: [], nextCursor: 3)
        }

        await controller.start()
        try await waitUntil {
            self.attemptsReach(attempts, 3) && controller.status == .synced
        }
        #expect(SyncProtocol.count() == 3, "network failures retry silently until success")

        // Switch to an account whose server state is ACCOUNT_DELETING.
        auth.setCurrentUID("uid-deleting")
        let deletingRequests = LockedBox(0)
        SyncProtocol.reset { _ in
            deletingRequests.set(deletingRequests.get() + 1)
            return .response(
                status: 409,
                body: Data(#"{"error":{"code":"ACCOUNT_DELETING","message":"Account is being deleted","retryable":false}}"#.utf8)
            )
        }
        try await waitUntil { deletingRequests.get() == 1 }
        try await waitUntil { controller.status == .error }
        try await Task.sleep(for: .milliseconds(200))
        #expect(deletingRequests.get() == 1, "409 stops retries for the account")

        // A different account clears the stop and can sync again.
        SyncProtocol.reset { _ in MomentsSyncControllerTests.response(changes: [], nextCursor: 8) }
        auth.setCurrentUID("uid-C")
        try await waitUntil {
            let cursor = try await database.momentRepository().momentsCursor(ownerScope: "uid-C")
            return cursor == 8 && controller.status == .synced
        }
        #expect(SyncProtocol.count() >= 1)
    }

    @Test("Direct A -> B UID transition resets status immediately before the new account syncs")
    func directAToBResetsStatusImmediately() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory,
            debounceDelay: .milliseconds(20), retryDelay: .milliseconds(20)
        )
        defer {
            auth.setCurrentUID(nil)
            cleanup(database, directory)
        }
        SyncProtocol.reset { _ in MomentsSyncControllerTests.response(changes: [], nextCursor: 4) }
        await controller.start()
        try await waitUntil { controller.status == .synced }

        // Direct A -> B: the old account's synced status must not linger.
        auth.setCurrentUID("uid-B")
        #expect(controller.status == .syncing)
        try await waitUntil { controller.status == .synced }
        try await waitUntil {
            try await database.momentRepository().momentsCursor(ownerScope: "uid-B") == 4
        }
        #expect(SyncProtocol.records().allSatisfy { $0.token == "token-uid-B" || $0.token == "token-uid-A" })
    }

    @Test("Local mutation arriving during a sync invalidates the clean snapshot and never reports synced")
    func localMutationInvalidatesSnapshot() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: nil)
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory,
            debounceDelay: .milliseconds(20), retryDelay: .milliseconds(20)
        )
        defer {
            auth.setCurrentUID(nil)
            cleanup(database, directory)
        }
        SyncProtocol.reset { _ in MomentsSyncControllerTests.response(changes: [], nextCursor: 1) }
        await controller.start()
        #expect(controller.status == .signedOut)

        // Sign in and add a local row while the initial sync request is gated.
        auth.setCurrentUID("uid-A")
        let gate = DispatchSemaphore(value: 0)
        SyncProtocol.reset { _ in
            MomentsSyncControllerTests.response(changes: [], nextCursor: 2).gated(gate)
        }
        try await waitUntil { SyncProtocol.count() == 1 }
        let added = moment(quote: "Raced local", start: 3_000)
        #expect(try await controller.repository.add(added, ownerScope: "uid-A") == .added)
        // Subsequent requests (including the raced upload) answer normally.
        SyncProtocol.reset { record in
            let body = try? MomentsSyncControllerTests.requestBody(record)
            let acks = (body?.upserts ?? []).map {
                V2MomentAck(id: $0.id, status: .applied, serverSeq: 2)
            }
            return MomentsSyncControllerTests.response(
                acks: acks, changes: [], nextCursor: 2
            )
        }
        gate.signal()
        try await waitUntil {
            let rows = try await controller.repository.listActive(ownerScope: "uid-A")
            return rows.contains { $0.id == added.canonicalID }
        }
        // The raced mutation forces another sync pass before synced can be true;
        // once the upload ack clears it, both dirty and rejected are zero.
        try await waitUntil {
            let snapshot = try await controller.repository.syncSnapshot(ownerScope: "uid-A")
            return snapshot.pendingCount == 0 && snapshot.rejectedCount == 0 && controller.status == .synced
        }
        let rejected = try await controller.repository.listRejected(ownerScope: "uid-A")
        #expect(rejected.isEmpty)
    }

    private nonisolated func attemptsReach(_ box: LockedBox<Int>, _ value: Int) -> Bool {
        box.get() >= value
    }

    // MARK: - Token provider pinning

    @Test("Pinned token provider captures the exact user and rejects delayed-observer and A→B→A switches")
    func pinnedProviderDelayedObserverAndABA() async throws {
        let snapshot = AuthSessionSnapshot()
        snapshot.update(uid: "uid-A", generation: 1)
        let identityA1 = NSObject()
        let identityA2 = NSObject()
        let identityB = NSObject()
        let arrived = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let tokenCalls = LockedBox(0)
        let userBox = LockedBox<AuthController.PinnedRequestUser?>(nil)
        func user(_ uid: String, _ identity: NSObject) -> AuthController.PinnedRequestUser {
            AuthController.PinnedRequestUser(uid: uid, identity: identity) { _ in
                tokenCalls.set(tokenCalls.get() + 1)
                return await Task.detached {
                    arrived.signal()
                    _ = MomentsSyncControllerTests.waitForSignal(release)
                    return "token-\(uid)"
                }.value
            }
        }
        userBox.set(user("uid-A", identityA1))
        let provider = AuthController.makePinnedTokenProvider(snapshot: snapshot) {
            userBox.get()
        }

        // Scenario 1: the real active user changed to B while the auth
        // observer (snapshot) is delayed. Post-await user check must abort.
        let taskB = Task { try await provider("uid-A", 1, false) }
        let sawB = await Task.detached { MomentsSyncControllerTests.waitForSignal(arrived) }.value
        #expect(sawB)
        userBox.set(user("uid-B", identityB))
        release.signal()
        await #expect(throws: APIClient.APIError.uidMismatch) {
            _ = try await taskB.value
        }
        #expect(tokenCalls.get() == 1, "token fetched on the originally captured A user")

        // Scenario 2: A→B→A before a delayed observer updates the snapshot;
        // the active user object is a new A session (different identity).
        snapshot.update(uid: "uid-A", generation: 1)
        userBox.set(user("uid-A", identityA1))
        let arrived2 = DispatchSemaphore(value: 0)
        let release2 = DispatchSemaphore(value: 0)
        let tokenCalls2 = LockedBox(0)
        let userBox2 = LockedBox<AuthController.PinnedRequestUser?>(nil)
        func user2(_ uid: String, _ identity: NSObject) -> AuthController.PinnedRequestUser {
            AuthController.PinnedRequestUser(uid: uid, identity: identity) { _ in
                tokenCalls2.set(tokenCalls2.get() + 1)
                return await Task.detached {
                    arrived2.signal()
                    _ = MomentsSyncControllerTests.waitForSignal(release2)
                    return "token-\(uid)"
                }.value
            }
        }
        userBox2.set(user2("uid-A", identityA1))
        let provider2 = AuthController.makePinnedTokenProvider(snapshot: snapshot) { userBox2.get() }
        let taskABA = Task { try await provider2("uid-A", 1, false) }
        let sawA = await Task.detached { MomentsSyncControllerTests.waitForSignal(arrived2) }.value
        #expect(sawA)
        userBox2.set(user2("uid-A", identityA2))
        release2.signal()
        await #expect(throws: APIClient.APIError.uidMismatch) {
            _ = try await taskABA.value
        }
        #expect(tokenCalls2.get() == 1)

        // Scenario 3: A→B→A updates the generation even though uid is A again.
        snapshot.update(uid: "uid-A", generation: 5)
        let arrived3 = DispatchSemaphore(value: 0)
        let release3 = DispatchSemaphore(value: 0)
        let userBox3 = LockedBox<AuthController.PinnedRequestUser?>(
            AuthController.PinnedRequestUser(uid: "uid-A", identity: identityA1) { _ in
                return await Task.detached {
                    arrived3.signal()
                    _ = MomentsSyncControllerTests.waitForSignal(release3)
                    return "token-a"
                }.value
            }
        )
        let provider3 = AuthController.makePinnedTokenProvider(snapshot: snapshot) { userBox3.get() }
        let taskGen = Task { try await provider3("uid-A", 5, true) }
        let sawGen = await Task.detached { MomentsSyncControllerTests.waitForSignal(arrived3) }.value
        #expect(sawGen)
        snapshot.update(uid: "uid-A", generation: 7)
        release3.signal()
        await #expect(throws: APIClient.APIError.uidMismatch) {
            _ = try await taskGen.value
        }
    }

    @Test("Exact 256 KiB sync body is accepted; one byte more is rejected before sending")
    func exactBodyCapBoundary() async throws {
        let auth = makeAuth(uid: "uid-A")
        defer { auth.setCurrentUID(nil) }
        let api = makeClient(auth: auth)
        let id = UUID().uuidString.lowercased()
        func upsert(quoteCount: Int) -> V2MomentUpsert {
            V2MomentUpsert(
                id: id, enclosureURL: "https://example.test/a.mp3", rssFeedURL: nil,
                episodeTitle: "E", showTitle: "S", artworkURL: nil, startMs: 0, endMs: 1,
                quoteText: String(repeating: "q", count: quoteCount),
                translationText: nil, note: nil, source: "transcript",
                createdAtMs: 0, updatedAtMs: 1, deletedAtMs: nil
            )
        }
        let baseSize = try APIClient.encodeMomentSyncRequest(
            cursor: 0, upserts: [upsert(quoteCount: 0)]
        ).count
        let exactQuote = APIClient.momentSyncMaxBodyBytes - baseSize
        #expect(exactQuote > 0)
        #expect(try APIClient.encodeMomentSyncRequest(
            cursor: 0, upserts: [upsert(quoteCount: exactQuote)]
        ).count == APIClient.momentSyncMaxBodyBytes)
        #expect(try APIClient.encodeMomentSyncRequest(
            cursor: 0, upserts: [upsert(quoteCount: exactQuote + 1)]
        ).count > APIClient.momentSyncMaxBodyBytes)

        SyncProtocol.reset { _ in
            MomentsSyncControllerTests.response(changes: [], nextCursor: 1)
        }
        _ = try await api.syncMomentsV2(
            expectedUID: "uid-A", cursor: 0, upserts: [upsert(quoteCount: exactQuote)]
        )
        #expect(SyncProtocol.count() == 1, "exact 262144-byte payload is sent")
        await #expect(throws: V2Error.self) {
            _ = try await api.syncMomentsV2(
                expectedUID: "uid-A", cursor: 0, upserts: [upsert(quoteCount: exactQuote + 1)]
            )
        }
        #expect(SyncProtocol.count() == 1, "oversized body is rejected client-side")
    }

    // MARK: - Account deletion

    @discardableResult
    private func seedOwnedArchive(
        database: AppDatabase,
        momentsDirectory: URL,
        uid: String,
        filename: String,
        ids: [String],
        pendingSource: Bool = false,
        digestOverride: String? = nil
    ) async throws -> String {
        try FileManager.default.createDirectory(at: momentsDirectory, withIntermediateDirectories: true)
        let repo = database.momentRepository()
        let bytes = pendingSource
            ? Data("legacy-source-\(filename)".utf8)
            : Data("migrated-\(filename)".utf8)
        let digest = digestOverride ?? LegacyMomentsMigrator.fingerprint(of: bytes)
        let idsJSON = String(data: try JSONEncoder().encode(ids), encoding: .utf8)!
        try await repo.setSyncStateValue("complete", forKey: LegacyMomentsMigrator.dispositionKeyPrefix + digest)
        try await repo.setSyncStateValue(idsJSON, forKey: LegacyMomentsMigrator.idsKeyPrefix + digest)
        try await repo.setSyncStateValue(uid, forKey: LegacyMomentsMigrator.ownerKeyPrefix + digest)
        try await repo.setSyncStateValue(filename, forKey: LegacyMomentsMigrator.archiveKeyPrefix + digest)
        if pendingSource {
            try await repo.setSyncStateValue("1", forKey: LegacyMomentsMigrator.archivePendingKeyPrefix + digest)
            try bytes.write(to: momentsDirectory.appendingPathComponent("moments.json"))
        } else {
            try bytes.write(to: momentsDirectory.appendingPathComponent(filename))
        }
        return digest
    }

    @Test("Confirmed deletion purges rows, cursors, and confirmed owned complete archives, then signs out")
    func confirmedAccountDeletionPurgesLocalData() async throws {
        for cleanupStatus in ["completed", "pending_compensation"] {
            let (database, directory) = try await makeDatabase()
            let auth = makeAuth(uid: "uid-A")
            let api = makeClient(auth: auth)
            let momentsDirectory = directory.appendingPathComponent("Moments", isDirectory: true)
            let controller = MomentsSyncController(
                database: database, api: api, auth: auth, momentsDirectory: momentsDirectory,
                debounceDelay: .milliseconds(30), retryDelay: .milliseconds(30)
            )
            defer {
                cleanup(database, directory)
                auth.setCurrentUID(nil)
            }
            let repository = database.momentRepository()
            let aID = UUID()
            let aSecondID = UUID()
            let bID = UUID()
            try await repository.add(moment(id: aID, quote: "A row", episode: "https://example.test/a1.mp3"), ownerScope: "uid-A")
            try await repository.add(moment(id: aSecondID, quote: "A second", episode: "https://example.test/a2.mp3"), ownerScope: "uid-A")
            try await repository.add(moment(id: bID, quote: "B row", episode: "https://example.test/b.mp3"), ownerScope: "uid-B")
            try await repository.setMomentsCursor(77, ownerScope: "uid-A")
            try await repository.setMomentsCursor(12, ownerScope: "uid-B")
            try await repository.setSyncStateValue("receipt-digest", forKey: LegacyMomentsMigrator.receiptKey)
            let digest1 = try await seedOwnedArchive(
                database: database, momentsDirectory: momentsDirectory, uid: "uid-A",
                filename: "moments.migrated-1000.json",
                ids: [aID.uuidString.lowercased()]
            )
            let digest2 = try await seedOwnedArchive(
                database: database, momentsDirectory: momentsDirectory, uid: "uid-A",
                filename: "moments.migrated-1001.json",
                ids: [aSecondID.uuidString.lowercased()], pendingSource: true
            )
            let unreadable = momentsDirectory.appendingPathComponent("moments.unreadable-1000.json")
            try Data("unreadable".utf8).write(to: unreadable)

            let deleteArrived = DispatchSemaphore(value: 0)
            let releaseDelete = DispatchSemaphore(value: 0)
            let deleteCount = LockedBox(0)
            SyncProtocol.reset { record in
                if record.method == "DELETE" {
                    deleteCount.set(deleteCount.get() + 1)
                    deleteArrived.signal()
                    return SyncProtocol.Outcome.response(
                        body: Data("{\"deleted\":true,\"cleanup_status\":\"\(cleanupStatus)\"}".utf8)
                    ).gated(releaseDelete)
                }
                return MomentsSyncControllerTests.response(changes: [], nextCursor: 1)
            }
            let context = await self.makeContext(
                database: database, api: api, auth: auth,
                momentsSync: controller, directory: directory
            )
            let task = Task {
                await AccountDeletionFlow.deleteAccount(
                    context: context,
                    capturedUID: "uid-A",
                    capturedGeneration: auth.authGeneration
                )
            }
            let arrived = await Task.detached { MomentsSyncControllerTests.waitForSignal(deleteArrived) }.value
            #expect(arrived)
            #expect(try await repository.accountDeletionPhase(for: "uid-A") == .pendingRequest,
                    "pending_request marker persisted before DELETE")
            releaseDelete.signal()
            let outcome = await task.value
            #expect(outcome == .deleted)
            #expect(deleteCount.get() == 1)
            #expect(auth.currentUID == nil, "same session signs out after confirmed deletion")

            #expect(try await repository.listActive(ownerScope: "uid-A").isEmpty)
            #expect(try await repository.momentsCursor(ownerScope: "uid-A") == 0)
            #expect(try await repository.accountDeletionPhase(for: "uid-A") == nil)
            #expect(try await repository.listActive(ownerScope: "uid-B").count == 1)
            #expect(try await repository.momentsCursor(ownerScope: "uid-B") == 12)
            #expect(try await repository.syncStateValue(forKey: LegacyMomentsMigrator.receiptKey) == "receipt-digest")
            #expect(!FileManager.default.fileExists(atPath: momentsDirectory.appendingPathComponent("moments.migrated-1000.json").path))
            #expect(!FileManager.default.fileExists(atPath: momentsDirectory.appendingPathComponent("moments.json").path),
                    "receipt-matched moments.json left by rename failure is cleaned for its owner")
            #expect(FileManager.default.fileExists(atPath: unreadable.path), "unreadable/partial archive is never deleted")
            #expect(try await repository.syncStateValue(
                forKey: LegacyMomentsMigrator.ownerKeyPrefix + digest1
            ) == nil)
            #expect(try await repository.syncStateValue(
                forKey: LegacyMomentsMigrator.ownerKeyPrefix + digest2
            ) == nil)
        }
    }

    @Test("Cleanup preserves replaced source or archive files on digest mismatch and surfaces recovery")
    func cleanupPreservesMismatchedDigestFiles() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let momentsDirectory = directory.appendingPathComponent("Moments", isDirectory: true)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: momentsDirectory
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let repository = database.momentRepository()
        let aID = UUID()
        try await repository.add(moment(id: aID, quote: "A row"), ownerScope: "uid-A")
        let sourceDigest = try await seedOwnedArchive(
            database: database, momentsDirectory: momentsDirectory, uid: "uid-A",
            filename: "moments.migrated-6000.json",
            ids: [aID.uuidString.lowercased()], pendingSource: true
        )
        let replacedArchiveDigest = try await seedOwnedArchive(
            database: database, momentsDirectory: momentsDirectory, uid: "uid-A",
            filename: "moments.migrated-6001.json",
            ids: [aID.uuidString.lowercased()]
        )
        _ = try await seedOwnedArchive(
            database: database, momentsDirectory: momentsDirectory, uid: "uid-A",
            filename: "moments.migrated-6002.json",
            ids: [aID.uuidString.lowercased()]
        )
        let sourceURL = momentsDirectory.appendingPathComponent("moments.json")
        let replacedSource = Data("replaced source".utf8)
        try replacedSource.write(to: sourceURL)
        let replacedArchiveURL = momentsDirectory.appendingPathComponent("moments.migrated-6001.json")
        let replacedArchive = Data("replaced archive".utf8)
        try replacedArchive.write(to: replacedArchiveURL)

        SyncProtocol.reset { record in
            if record.method == "DELETE" {
                return .response(body: Data(#"{"deleted":true,"cleanup_status":"completed"}"#.utf8))
            }
            return MomentsSyncControllerTests.response(changes: [], nextCursor: 1)
        }
        let context = await makeContext(
            database: database, api: api, auth: auth,
            momentsSync: controller, directory: directory
        )
        let outcome = await AccountDeletionFlow.deleteAccount(
            context: context, capturedUID: "uid-A", capturedGeneration: auth.authGeneration
        )
        #expect(outcome == .deleted)
        #expect(try Data(contentsOf: sourceURL) == replacedSource,
                "replaced moments.json source is preserved untouched")
        #expect(try Data(contentsOf: replacedArchiveURL) == replacedArchive,
                "replaced archive with mismatched digest is preserved untouched")
        #expect(!FileManager.default.fileExists(
            atPath: momentsDirectory.appendingPathComponent("moments.migrated-6002.json").path
        ), "matching complete archive is still removed")
        #expect(Set(controller.archiveCleanupRecovery.map(\.filename)) == [
            "moments.json", "moments.migrated-6001.json"
        ])
        #expect(controller.archiveCleanupRecovery.allSatisfy { $0.reason == "digest_mismatch" })
        #expect(try await repository.listActive(ownerScope: "uid-A").isEmpty)
        #expect(try await repository.accountDeletionPhase(for: "uid-A") == nil)
        #expect(auth.currentUID == nil)
        #expect(try await repository.syncStateValue(
            forKey: LegacyMomentsMigrator.ownerKeyPrefix + sourceDigest
        ) == nil)
        #expect(try await repository.syncStateValue(
            forKey: LegacyMomentsMigrator.ownerKeyPrefix + replacedArchiveDigest
        ) == nil)
    }

    @Test("Account switch during durable marker write aborts before DELETE and never signs out the new account")
    func accountSwitchDuringMarkerWrite() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth,
            momentsDirectory: directory.appendingPathComponent("Moments", isDirectory: true)
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let repository = database.momentRepository()
        try await repository.add(moment(quote: "A row"), ownerScope: "uid-A")
        SyncProtocol.reset { _ in
            .response(body: Data(#"{"deleted":true,"cleanup_status":"completed"}"#.utf8))
        }
        let blockerStarted = DispatchSemaphore(value: 0)
        let blockerEnded = DispatchSemaphore(value: 0)
        let blocker = Task {
            _ = try? await controller.writeQueue.enqueueBarrier { _ in
                blockerStarted.signal()
                try await Task.sleep(for: .milliseconds(200))
                blockerEnded.signal()
                return ()
            }
        }
        _ = await Task.detached { MomentsSyncControllerTests.waitForSignal(blockerStarted) }.value
        let context = await makeContext(
            database: database, api: api, auth: auth,
            momentsSync: controller, directory: directory
        )
        let deleteTask = Task {
            await AccountDeletionFlow.deleteAccount(
                context: context,
                capturedUID: "uid-A",
                capturedGeneration: auth.authGeneration
            )
        }
        try await Task.sleep(for: .milliseconds(60))
        auth.setCurrentUID("uid-B")
        _ = await blocker.value
        _ = await Task.detached { MomentsSyncControllerTests.waitForSignal(blockerEnded) }.value
        let outcome = await deleteTask.value
        #expect(outcome == .staleSession)
        #expect(SyncProtocol.records().filter { $0.method == "DELETE" }.isEmpty)
        #expect(auth.currentUID == "uid-B", "new account must not be signed out")
        #expect(try await repository.listActive(ownerScope: "uid-A").count == 1)
        #expect(try await repository.accountDeletionPhase(for: "uid-A") == nil,
                "definitely unsent marker write is cancelled instead of sticking")
        #expect(try await repository.accountDeletionPhase(for: "uid-B") == nil)
    }

    @Test("A non-ACCOUNT_DELETING 409 does not confirm deletion, purge, or sign out")
    func nonAccountDeleting409DoesNotConfirmDeletion() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let repository = database.momentRepository()
        try await repository.add(moment(quote: "keep me"), ownerScope: "uid-A")
        try await repository.setMomentsCursor(3, ownerScope: "uid-A")
        SyncProtocol.reset { record in
            if record.method == "DELETE" {
                return .response(
                    status: 409,
                    body: Data(#"{"error":{"code":"CONFLICT","message":"Try again","retryable":false}}"#.utf8)
                )
            }
            return MomentsSyncControllerTests.response(changes: [], nextCursor: 4)
        }
        let context = await makeContext(
            database: database, api: api, auth: auth,
            momentsSync: controller, directory: directory
        )
        let outcome = await AccountDeletionFlow.deleteAccount(
            context: context, capturedUID: "uid-A", capturedGeneration: auth.authGeneration
        )
        guard case .error(let v2) = outcome else {
            Issue.record("expected V2 error, got \(outcome)")
            return
        }
        #expect(v2.code == "CONFLICT")
        #expect(auth.currentUID == "uid-A")
        #expect(try await repository.listActive(ownerScope: "uid-A").count == 1)
        #expect(try await repository.momentsCursor(ownerScope: "uid-A") == 3)
        #expect(try await repository.accountDeletionPhase(for: "uid-A") == .pendingRequest)
    }

    @Test("Account switch during a 401 refresh aborts and never signs out or purges the new account")
    func accountSwitchDuring401Refresh() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let refreshCalls = LockedBox(0)
        let api = makeClient(auth: auth, refreshProvider: {
            refreshCalls.set(refreshCalls.get() + 1)
            return "refreshed-token"
        })
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let repository = database.momentRepository()
        try await repository.add(moment(quote: "A row"), ownerScope: "uid-A")
        let arrived = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let blocked = LockedBox(false)
        SyncProtocol.reset { record in
            if record.method == "DELETE" {
                let outcome = SyncProtocol.Outcome.response(
                    status: 401,
                    body: Data(#"{"error":{"code":"UNAUTHORIZED","message":"Expired","retryable":false}}"#.utf8)
                )
                if !blocked.get() {
                    blocked.set(true)
                    arrived.signal()
                    return outcome.gated(release)
                }
                return outcome
            }
            return MomentsSyncControllerTests.response(changes: [], nextCursor: 1)
        }
        let context = await makeContext(
            database: database, api: api, auth: auth,
            momentsSync: controller, directory: directory
        )
        let deleteTask = Task {
            await AccountDeletionFlow.deleteAccount(
                context: context,
                capturedUID: "uid-A",
                capturedGeneration: auth.authGeneration
            )
        }
        let saw = await Task.detached { MomentsSyncControllerTests.waitForSignal(arrived) }.value
        #expect(saw)
        auth.setCurrentUID("uid-B")
        release.signal()
        let outcome = await deleteTask.value
        #expect(outcome == .staleSession)
        #expect(refreshCalls.get() == 0, "forced refresh never runs for a changed account")
        #expect(SyncProtocol.records().filter { $0.method == "DELETE" }.count == 1)
        #expect(!SyncProtocol.records().contains { $0.authorization == "Bearer refreshed-token" })
        #expect(auth.currentUID == "uid-B")
        #expect(try await repository.listActive(ownerScope: "uid-A").count == 1)
        #expect(try await repository.accountDeletionPhase(for: "uid-A") == .pendingRequest)
    }

    @Test("Delayed success after switching to B purges A only and never signs out B")
    func delayedSuccessAfterAccountSwitch() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let momentsDirectory = directory.appendingPathComponent("Moments", isDirectory: true)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: momentsDirectory
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let repository = database.momentRepository()
        let aID = UUID()
        try await repository.add(moment(id: aID, quote: "A row"), ownerScope: "uid-A")
        try await repository.add(moment(quote: "B row", episode: "https://example.test/b.mp3"), ownerScope: "uid-B")
        try await repository.setMomentsCursor(8, ownerScope: "uid-A")
        try await repository.setMomentsCursor(9, ownerScope: "uid-B")
        _ = try await seedOwnedArchive(
            database: database, momentsDirectory: momentsDirectory, uid: "uid-A",
            filename: "moments.migrated-2000.json",
            ids: [aID.uuidString.lowercased()]
        )
        let arrived = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        SyncProtocol.reset { record in
            if record.method == "DELETE" {
                arrived.signal()
                return SyncProtocol.Outcome.response(
                    body: Data("{\"deleted\":true,\"cleanup_status\":\"completed\"}".utf8)
                ).gated(release)
            }
            return MomentsSyncControllerTests.response(changes: [], nextCursor: 1)
        }
        let context = await makeContext(
            database: database, api: api, auth: auth,
            momentsSync: controller, directory: directory
        )
        let deleteTask = Task {
            await AccountDeletionFlow.deleteAccount(
                context: context,
                capturedUID: "uid-A",
                capturedGeneration: auth.authGeneration
            )
        }
        let saw = await Task.detached { MomentsSyncControllerTests.waitForSignal(arrived) }.value
        #expect(saw)
        auth.setCurrentUID("uid-B")
        release.signal()
        let outcome = await deleteTask.value
        #expect(outcome == .deleted)
        #expect(auth.currentUID == "uid-B", "different active session is never signed out")
        #expect(try await repository.listActive(ownerScope: "uid-A").isEmpty)
        #expect(try await repository.momentsCursor(ownerScope: "uid-A") == 0)
        #expect(try await repository.listActive(ownerScope: "uid-B").count == 1)
        #expect(try await repository.momentsCursor(ownerScope: "uid-B") == 9)
        #expect(try await repository.accountDeletionPhase(for: "uid-A") == nil)
        #expect(!FileManager.default.fileExists(atPath: momentsDirectory.appendingPathComponent("moments.migrated-2000.json").path))
    }

    @Test("Transport failure retains pending_request uncertainty without purging; a later retry can confirm")
    func transportFailureRetainsUncertaintyAndRetrySucceeds() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let repository = database.momentRepository()
        try await repository.add(moment(quote: "must survive"), ownerScope: "uid-A")
        try await repository.setMomentsCursor(9, ownerScope: "uid-A")
        SyncProtocol.reset { record in
            if record.method == "DELETE" { return .failure(.notConnectedToInternet) }
            return MomentsSyncControllerTests.response(changes: [], nextCursor: 10)
        }
        let context = await makeContext(
            database: database, api: api, auth: auth,
            momentsSync: controller, directory: directory
        )
        let outcome = await AccountDeletionFlow.deleteAccount(
            context: context, capturedUID: "uid-A", capturedGeneration: auth.authGeneration
        )
        #expect(outcome == .transportError)
        #expect(AccountDeletionFlow.transportFailureMessage == "Could not delete account. Please try again.")
        #expect(auth.currentUID == "uid-A")
        #expect(try await repository.listActive(ownerScope: "uid-A").count == 1)
        #expect(try await repository.momentsCursor(ownerScope: "uid-A") == 9)
        #expect(try await repository.accountDeletionPhase(for: "uid-A") == .pendingRequest,
                "uncertain transport result retains the durable marker")

        SyncProtocol.reset { record in
            if record.method == "DELETE" {
                return .response(body: Data(#"{"deleted":true,"cleanup_status":"completed"}"#.utf8))
            }
            return MomentsSyncControllerTests.response(changes: [], nextCursor: 1)
        }
        let retry = await AccountDeletionFlow.deleteAccount(
            context: context, capturedUID: "uid-A", capturedGeneration: auth.authGeneration
        )
        #expect(retry == .deleted)
        #expect(try await repository.listActive(ownerScope: "uid-A").isEmpty)
        #expect(try await repository.accountDeletionPhase(for: "uid-A") == nil)
        #expect(auth.currentUID == nil)
    }

    @Test("Marker persistence failure aborts before DELETE")
    func markerPersistenceFailureAbortsBeforeDelete() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let repository = database.momentRepository()
        try await repository.add(moment(quote: "A row"), ownerScope: "uid-A")
        try await database.queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_deletion_marker
                BEFORE INSERT ON syncState
                WHEN NEW.key LIKE 'account_deletion_phase:%'
                BEGIN
                  SELECT RAISE(ABORT, 'forced marker failure');
                END
                """)
        }
        SyncProtocol.reset { _ in
            .response(body: Data(#"{"deleted":true,"cleanup_status":"completed"}"#.utf8))
        }
        let context = await makeContext(
            database: database, api: api, auth: auth,
            momentsSync: controller, directory: directory
        )
        let outcome = await AccountDeletionFlow.deleteAccount(
            context: context, capturedUID: "uid-A", capturedGeneration: auth.authGeneration
        )
        #expect(outcome == .storageFailure)
        #expect(SyncProtocol.records().filter { $0.method == "DELETE" }.isEmpty,
                "DELETE must not be sent if pending_request could not be persisted")
        #expect(auth.currentUID == "uid-A")
        #expect(try await repository.listActive(ownerScope: "uid-A").count == 1)
        #expect(try await repository.accountDeletionPhase(for: "uid-A") == nil)
    }

    @Test("Forced storage failure during purge retains confirmed phase and retries cleanup")
    func forcedPurgeFailureRetainsPhaseAndRetries() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let repository = database.momentRepository()
        try await repository.add(moment(quote: "A row"), ownerScope: "uid-A")
        try await database.queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_purge
                BEFORE DELETE ON moment
                BEGIN
                  SELECT RAISE(ABORT, 'forced purge failure');
                END
                """)
        }
        SyncProtocol.reset { record in
            if record.method == "DELETE" {
                return .response(body: Data(#"{"deleted":true,"cleanup_status":"completed"}"#.utf8))
            }
            return MomentsSyncControllerTests.response(changes: [], nextCursor: 1)
        }
        let context = await makeContext(
            database: database, api: api, auth: auth,
            momentsSync: controller, directory: directory
        )
        let outcome = await AccountDeletionFlow.deleteAccount(
            context: context, capturedUID: "uid-A", capturedGeneration: auth.authGeneration
        )
        #expect(outcome == .cleanupFailure)
        #expect(auth.currentUID == "uid-A", "cleanup failure must not sign out")
        #expect(try await repository.listActive(ownerScope: "uid-A").count == 1)
        #expect(try await repository.accountDeletionPhase(for: "uid-A") == .confirmedPurging)

        try await database.queue.write { db in
            try db.execute(sql: "DROP TRIGGER fail_purge")
        }
        try await controller.reconcilePendingAccountDeletions()
        #expect(try await repository.listActive(ownerScope: "uid-A").isEmpty)
        #expect(try await repository.accountDeletionPhase(for: "uid-A") == nil)
    }

    @Test("Restart reconciliation: killed-before-send retains pending marker, writes gated, no purge")
    func restartKilledBeforeSendRetainsUncertainty() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let repository = database.momentRepository()
        try await repository.add(moment(quote: "preserve me"), ownerScope: "uid-A")
        try await repository.setMomentsCursor(4, ownerScope: "uid-A")
        try await repository.setAccountDeletionPhase(.pendingRequest, for: "uid-A")
        SyncProtocol.reset { _ in
            MomentsSyncControllerTests.response(changes: [], nextCursor: 99)
        }
        await controller.start()
        #expect(controller.status == .error)
        #expect(try await repository.listActive(ownerScope: "uid-A").map(\.quoteText) == ["preserve me"])
        #expect(try await repository.momentsCursor(ownerScope: "uid-A") == 4)
        #expect(try await repository.accountDeletionPhase(for: "uid-A") == .pendingRequest)
        #expect(auth.currentUID == "uid-A")
        await #expect(throws: MomentRepositoryError.accountDeletionPending("uid-A")) {
            _ = try await repository.add(moment(quote: "blocked"), ownerScope: "uid-A")
        }
    }

    @Test("Restart pending → 409 ACCOUNT_DELETING purges owner rows without claiming anonymous rows or restarting sync")
    func restartLost200ConfirmedBy409() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let momentsDirectory = directory.appendingPathComponent("Moments", isDirectory: true)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: momentsDirectory
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let repository = database.momentRepository()
        let aID = UUID()
        try await repository.add(moment(id: aID, quote: "delete me"), ownerScope: "uid-A")
        try await repository.setMomentsCursor(5, ownerScope: "uid-A")
        try await repository.setAccountDeletionPhase(.pendingRequest, for: "uid-A")
        _ = try await seedOwnedArchive(
            database: database, momentsDirectory: momentsDirectory, uid: "uid-A",
            filename: "moments.migrated-3000.json",
            ids: [aID.uuidString.lowercased()]
        )
        let anonymousID = UUID()
        try await repository.add(moment(id: anonymousID, quote: "anonymous row"), ownerScope: "")
        let requests = LockedBox(0)
        SyncProtocol.reset { record in
            if record.method == "POST" {
                requests.set(requests.get() + 1)
                return .response(
                    status: 409,
                    body: Data(#"{"error":{"code":"ACCOUNT_DELETING","message":"Deleting","retryable":false}}"#.utf8)
                )
            }
            return MomentsSyncControllerTests.response(changes: [], nextCursor: 6)
        }
        await controller.start()
        #expect(controller.status == .error)
        #expect(requests.get() == 1, "only the pending-deletion probe is sent; no claim/upload sync starts")
        #expect(try await repository.listActive(ownerScope: "uid-A").isEmpty)
        #expect(try await repository.momentsCursor(ownerScope: "uid-A") == 0)
        #expect(try await repository.accountDeletionPhase(for: "uid-A") == nil)
        #expect(!FileManager.default.fileExists(atPath: momentsDirectory.appendingPathComponent("moments.migrated-3000.json").path))
        #expect(try await repository.listActive(ownerScope: "").map(\.id) == [anonymousID.uuidString.lowercased()],
                "anonymous rows are never claimed into the deleted account")
        #expect(auth.currentUID == "uid-A", "restart cleanup leaves the stopped session for guarded recovery")
        controller.requestSync()
        try await Task.sleep(for: .milliseconds(80))
        #expect(requests.get() == 1, "stopped deleted session never restarts sync")
        #expect(try await repository.listActive(ownerScope: "").map(\.id) == [anonymousID.uuidString.lowercased()])
    }

    @Test("Restart pending probe with a non-ACCOUNT_DELETING 409 neither purges nor syncs")
    func restartNonAccountDeleting409DoesNotPurge() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let repository = database.momentRepository()
        let aID = UUID()
        let anonymousID = UUID()
        try await repository.add(moment(id: aID, quote: "keep A"), ownerScope: "uid-A")
        try await repository.add(moment(id: anonymousID, quote: "anon"), ownerScope: "")
        try await repository.setAccountDeletionPhase(.pendingRequest, for: "uid-A")
        let requests = LockedBox(0)
        let allProbesEmpty = LockedBox(true)
        SyncProtocol.reset { record in
            requests.set(requests.get() + 1)
            let body = try! MomentsSyncControllerTests.requestBody(record)
            if !body.upserts.isEmpty { allProbesEmpty.set(false) }
            return .response(
                status: 409,
                body: Data(#"{"error":{"code":"CONFLICT","message":"Busy","retryable":false}}"#.utf8)
            )
        }
        await controller.start()
        #expect(controller.status == .error)
        #expect(requests.get() == 1)
        #expect(allProbesEmpty.get())
        #expect(try await repository.listActive(ownerScope: "uid-A").map(\.id) == [aID.uuidString.lowercased()])
        #expect(try await repository.listActive(ownerScope: "").map(\.id) == [anonymousID.uuidString.lowercased()])
        #expect(try await repository.accountDeletionPhase(for: "uid-A") == .pendingRequest)
        #expect(auth.currentUID == "uid-A")
    }

    @Test("Restart resumed confirmed_cleanup stops before cleanup, skips claim/upload, and guarded sign-out runs")
    func restartConfirmedCleanupWithAnonymousRowsStopsAndSignsOut() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let momentsDirectory = directory.appendingPathComponent("Moments", isDirectory: true)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: momentsDirectory
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let repository = database.momentRepository()
        let aID = UUID()
        let anonymousID = UUID()
        try await repository.add(moment(id: aID, quote: "delete A"), ownerScope: "uid-A")
        try await repository.add(moment(id: anonymousID, quote: "anon"), ownerScope: "")
        try await repository.setMomentsCursor(7, ownerScope: "uid-A")
        _ = try await seedOwnedArchive(
            database: database, momentsDirectory: momentsDirectory, uid: "uid-A",
            filename: "moments.migrated-5000.json",
            ids: [aID.uuidString.lowercased()]
        )
        try await repository.setAccountDeletionPhase(.confirmedCleanup, for: "uid-A")
        let context = await makeContext(
            database: database, api: api, auth: auth,
            momentsSync: controller, directory: directory
        )
        let purchases = context.purchases
        let signOutCalls = LockedBox(0)
        controller.performConfirmedDeletionSignOut = { [weak auth] uid, generation in
            signOutCalls.set(signOutCalls.get() + 1)
            guard let auth else { return }
            _ = try await auth.signOut(
                purchases: purchases,
                ifSessionMatches: uid,
                generation: generation
            )
        }
        let requests = LockedBox(0)
        SyncProtocol.reset { _ in
            requests.set(requests.get() + 1)
            return MomentsSyncControllerTests.response(changes: [], nextCursor: 8)
        }
        await controller.start()
        #expect(signOutCalls.get() == 1)
        #expect(auth.currentUID == nil, "guarded sign-out runs only after confirmed cleanup")
        #expect(requests.get() == 0, "stopped deleted session exits before claim or sync")
        #expect(try await repository.listActive(ownerScope: "uid-A").isEmpty)
        #expect(try await repository.momentsCursor(ownerScope: "uid-A") == 0)
        #expect(try await repository.accountDeletionPhase(for: "uid-A") == nil)
        #expect(!FileManager.default.fileExists(
            atPath: momentsDirectory.appendingPathComponent("moments.migrated-5000.json").path
        ))
        #expect(try await repository.listActive(ownerScope: "").map(\.id) == [anonymousID.uuidString.lowercased()],
                "anonymous rows are not claimed by the confirmed-deleted account")
    }

    @Test("Restart reconciliation never infers deletion from transient nil or switch to B")
    func restartTransientNilAndSwitchToBNeverPurge() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: nil)
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory,
            debounceDelay: .milliseconds(30), retryDelay: .milliseconds(30)
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let repository = database.momentRepository()
        try await repository.add(moment(quote: "A row"), ownerScope: "uid-A")
        try await repository.setMomentsCursor(11, ownerScope: "uid-A")
        try await repository.setAccountDeletionPhase(.pendingRequest, for: "uid-A")
        SyncProtocol.reset { record in
            let body = try! MomentsSyncControllerTests.requestBody(record)
            return MomentsSyncControllerTests.response(
                acks: body.upserts.map { V2MomentAck(id: $0.id, status: .applied, serverSeq: 1) },
                changes: [], nextCursor: body.cursor + 1
            )
        }
        await controller.start()
        #expect(controller.status == .signedOut)
        #expect(try await repository.listActive(ownerScope: "uid-A").count == 1)
        #expect(try await repository.accountDeletionPhase(for: "uid-A") == .pendingRequest)

        auth.setCurrentUID("uid-B")
        try await waitUntil { controller.status == .synced }
        #expect(try await repository.listActive(ownerScope: "uid-A").count == 1,
                "switch to B must not purge A")
        #expect(try await repository.momentsCursor(ownerScope: "uid-A") == 11)
        #expect(try await repository.accountDeletionPhase(for: "uid-A") == .pendingRequest)
        #expect(try await repository.accountDeletionPhase(for: "uid-B") == nil)
        _ = try await repository.add(moment(quote: "B allowed"), ownerScope: "uid-B")
        #expect(try await repository.listActive(ownerScope: "uid-B").count == 1)
    }

    @Test("Archive cleanup storage failure retains confirmedCleanup phase and retries cleanly")
    func archiveCleanupFailureRetries() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let momentsDirectory = directory.appendingPathComponent("Moments", isDirectory: true)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: momentsDirectory
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let repository = database.momentRepository()
        let aID = UUID()
        try await repository.add(moment(id: aID, quote: "A row"), ownerScope: "uid-A")
        let digest = try await seedOwnedArchive(
            database: database, momentsDirectory: momentsDirectory, uid: "uid-A",
            filename: "moments.migrated-4000.json",
            ids: [aID.uuidString.lowercased()]
        )
        try await repository.setAccountDeletionPhase(.confirmedPurging, for: "uid-A")
        try await database.queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_finish_cleanup
                BEFORE DELETE ON syncState
                WHEN OLD.key = 'account_deletion_phase:uid-A'
                BEGIN
                  SELECT RAISE(ABORT, 'forced cleanup metadata failure');
                END
                """)
        }
        await #expect(throws: (any Error).self) {
            try await controller.reconcilePendingAccountDeletions()
        }
        #expect(try await repository.accountDeletionPhase(for: "uid-A") == .confirmedCleanup)
        #expect(try await repository.listActive(ownerScope: "uid-A").isEmpty,
                "rows+cursor purged atomically before archive metadata cleanup")
        try await database.queue.write { db in
            try db.execute(sql: "DROP TRIGGER fail_finish_cleanup")
        }
        try await controller.reconcilePendingAccountDeletions()
        #expect(try await repository.accountDeletionPhase(for: "uid-A") == nil)
        #expect(try await repository.syncStateValue(
            forKey: LegacyMomentsMigrator.ownerKeyPrefix + digest
        ) == nil)
    }

    // MARK: - Account deletion: chat history purge

    private func seedChatRows(
        _ database: AppDatabase,
        episodes: [(url: String, question: String, answer: String?)]
    ) async throws {
        var rows: [ChatMessageRow] = []
        for (index, episode) in episodes.enumerated() {
            let base = index * 2
            rows.append(ChatMessageRow(
                id: UUID().uuidString.lowercased(),
                enclosureUrl: episode.url,
                position: base,
                author: "human",
                createdAt: 1_700_000_000_000 + Int64(index),
                text: episode.question,
                deliveryState: "sent"
            ))
            if let answer = episode.answer {
                rows.append(ChatMessageRow(
                    id: UUID().uuidString.lowercased(),
                    enclosureUrl: episode.url,
                    position: base + 1,
                    author: "ai",
                    createdAt: 1_700_000_000_000 + Int64(index),
                    text: answer,
                    deliveryState: "sent",
                    finish: "stop",
                    finishReason: "stop"
                ))
            }
        }
        try await database.chatRepository().apply(upserting: rows)
    }

    @Test("Confirmed deletion clears every chat row including episodes never loaded in memory")
    func confirmedDeletionClearsAllChatHistory() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory
        )
        let chatStore = ChatThreadStore()
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        try await seedChatRows(database, episodes: [
            (url: "https://chat.example/loaded.mp3", question: "Loaded question", answer: "Loaded answer"),
            (url: "https://chat.example/unloaded.mp3", question: "Unloaded question", answer: nil),
        ])
        #expect(try await database.chatRepository().count() == 3)

        SyncProtocol.reset { record in
            if record.method == "DELETE" {
                return .response(body: Data(#"{"deleted":true,"cleanup_status":"completed"}"#.utf8))
            }
            return MomentsSyncControllerTests.response(changes: [], nextCursor: 1)
        }
        let context = await makeContext(
            database: database, api: api, auth: auth,
            momentsSync: controller, directory: directory, chatThreads: chatStore
        )
        let outcome = await AccountDeletionFlow.deleteAccount(
            context: context,
            capturedUID: "uid-A",
            capturedGeneration: auth.authGeneration
        )
        #expect(outcome == .deleted)
        #expect(auth.currentUID == nil)
        #expect(try await database.chatRepository().count() == 0)
        #expect(try await controller.repository.accountDeletionPhase(for: "uid-A") == nil)
    }

    @Test("Forced chat purge failure reports cleanupFailure, keeps marker, and retry clears then completes")
    func forcedChatPurgeFailureRetriesToCompletion() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory
        )
        let chatStore = ChatThreadStore()
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        try await seedChatRows(database, episodes: [
            (url: "https://chat.example/fail-purge.mp3", question: "Keep until retry", answer: "Answer"),
        ])
        try await database.queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_chat_purge
                BEFORE DELETE ON chatMessage
                BEGIN
                  SELECT RAISE(ABORT, 'forced chat purge failure');
                END
                """)
        }
        SyncProtocol.reset { record in
            if record.method == "DELETE" {
                return .response(body: Data(#"{"deleted":true,"cleanup_status":"completed"}"#.utf8))
            }
            return MomentsSyncControllerTests.response(changes: [], nextCursor: 1)
        }
        let context = await makeContext(
            database: database, api: api, auth: auth,
            momentsSync: controller, directory: directory, chatThreads: chatStore
        )
        let outcome = await AccountDeletionFlow.deleteAccount(
            context: context,
            capturedUID: "uid-A",
            capturedGeneration: auth.authGeneration
        )
        #expect(outcome == .cleanupFailure)
        #expect(auth.currentUID == "uid-A", "cleanup failure must not sign out")
        #expect(try await database.chatRepository().count() == 2)
        #expect(try await controller.repository.accountDeletionPhase(for: "uid-A") == .confirmedPurging,
                "confirmed_purging is persisted before local cleanup runs")

        try await database.queue.write { db in
            try db.execute(sql: "DROP TRIGGER fail_chat_purge")
        }
        // Simulate a new session/restart: cleanup completes from the durable
        // confirmed_purging marker without sending DELETE again.
        let restartedAuth = makeAuth(uid: "uid-B")
        let restartedApi = makeClient(auth: restartedAuth)
        let restarted = MomentsSyncController(
            database: database, api: restartedApi, auth: restartedAuth, momentsDirectory: directory
        )
        restarted.onConfirmedAccountDeletion = { uid in
            try await AccountDeletionLocalCleanup.purgeForConfirmedDeletion(
                uid: uid,
                database: database,
                listeningSync: nil,
                chatThreads: chatStore
            )
        }
        SyncProtocol.reset { _ in
            .response(status: 500)
        }
        try await restarted.reconcilePendingAccountDeletions()
        #expect(SyncProtocol.records().filter { $0.method == "DELETE" }.isEmpty,
                "restart cleanup must not resend DELETE")
        #expect(SyncProtocol.count() == 0, "confirmed_purging cleanup needs no network")
        #expect(try await database.chatRepository().count() == 0)
        #expect(try await restarted.repository.accountDeletionPhase(for: "uid-A") == nil)
        #expect(restartedAuth.currentUID == "uid-B", "another session is never signed out")
        restartedAuth.setCurrentUID(nil)
    }

    @Test("Successful deletion invokes the single cleanup hook exactly once")
    func successfulDeletionInvokesCleanupHookOnce() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory
        )
        let chatStore = ChatThreadStore()
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        try await seedChatRows(database, episodes: [
            (url: "https://chat.example/once.mp3", question: "Once", answer: "Answer"),
        ])
        let hookCalls = LockedBox(0)
        controller.onConfirmedAccountDeletion = { uid in
            hookCalls.set(hookCalls.get() + 1)
            try await AccountDeletionLocalCleanup.purgeForConfirmedDeletion(
                uid: uid,
                database: database,
                listeningSync: nil,
                chatThreads: chatStore
            )
        }
        SyncProtocol.reset { record in
            if record.method == "DELETE" {
                return .response(body: Data(#"{"deleted":true,"cleanup_status":"completed"}"#.utf8))
            }
            return MomentsSyncControllerTests.response(changes: [], nextCursor: 1)
        }
        let context = await makeContext(
            database: database, api: api, auth: auth,
            momentsSync: controller, directory: directory, chatThreads: chatStore
        )
        let outcome = await AccountDeletionFlow.deleteAccount(
            context: context,
            capturedUID: "uid-A",
            capturedGeneration: auth.authGeneration
        )
        #expect(outcome == .deleted)
        #expect(hookCalls.get() == 1, "local cleanup must run exactly once through the single hook")
        #expect(try await database.chatRepository().count() == 0)
        #expect(try await controller.repository.accountDeletionPhase(for: "uid-A") == nil)
        #expect(auth.currentUID == nil)
    }

    @Test("Fallback controller created by AccountDeletionFlow installs the unified cleanup hook")
    func fallbackControllerCleansChatHistory() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let chatStore = ChatThreadStore()
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        try await seedChatRows(database, episodes: [
            (url: "https://chat.example/fallback.mp3", question: "Fallback", answer: "Answer"),
        ])
        SyncProtocol.reset { record in
            if record.method == "DELETE" {
                return .response(body: Data(#"{"deleted":true,"cleanup_status":"completed"}"#.utf8))
            }
            return MomentsSyncControllerTests.response(changes: [], nextCursor: 1)
        }
        let context = await makeContext(
            database: database, api: api, auth: auth,
            momentsSync: nil, directory: directory, chatThreads: chatStore
        )
        let outcome = await AccountDeletionFlow.deleteAccount(
            context: context,
            capturedUID: "uid-A",
            capturedGeneration: auth.authGeneration
        )
        #expect(outcome == .deleted)
        #expect(try await database.chatRepository().count() == 0)
        #expect(try await database.momentRepository().accountDeletionPhase(for: "uid-A") == nil)
        #expect(auth.currentUID == nil)
    }

    @Test("Restart reconciliation uses the unified cleanup entry to purge chat rows")
    func restartReconciliationClearsChatRowsThroughUnifiedEntry() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory
        )
        let chatStore = ChatThreadStore()
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        try await seedChatRows(database, episodes: [
            (url: "https://chat.example/recovered-a.mp3", question: "Recovered A", answer: "A answer"),
            (url: "https://chat.example/recovered-b.mp3", question: "Recovered B", answer: nil),
        ])
        try await controller.repository.setAccountDeletionPhase(.confirmedPurging, for: "uid-A")
        controller.onConfirmedAccountDeletion = { uid in
            try await AccountDeletionLocalCleanup.purgeForConfirmedDeletion(
                uid: uid,
                database: database,
                listeningSync: nil,
                chatThreads: chatStore
            )
        }
        SyncProtocol.reset { _ in
            MomentsSyncControllerTests.response(changes: [], nextCursor: 1)
        }
        try await controller.reconcilePendingAccountDeletions()
        #expect(try await database.chatRepository().count() == 0)
        #expect(try await controller.repository.accountDeletionPhase(for: "uid-A") == nil)
    }

    @Test("Ordinary sign-out leaves chat history untouched")
    func ordinarySignOutPreservesChatHistory() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        try await seedChatRows(database, episodes: [
            (url: "https://chat.example/signout.mp3", question: "Keep me", answer: "Kept"),
        ])
        #expect(try await database.chatRepository().count() == 2)
        await auth.signOut(purchases: RevenueCatController())
        #expect(auth.currentUID == nil)
        #expect(try await database.chatRepository().count() == 2)
    }

    // MARK: - Write queue, claim, import gate

    @Test("Delayed sign-in during an anonymous write preserves queue order so the row is claimed")
    func delayedSignInDuringAnonymousWrite() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: nil)
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory,
            debounceDelay: .milliseconds(30), retryDelay: .milliseconds(30)
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let repository = database.momentRepository()
        SyncProtocol.reset { record in
            let body = try! MomentsSyncControllerTests.requestBody(record)
            return MomentsSyncControllerTests.response(
                acks: body.upserts.map { V2MomentAck(id: $0.id, status: .applied, serverSeq: 1) },
                changes: [], nextCursor: body.cursor + 1
            )
        }
        await controller.start()
        #expect(controller.status == .signedOut)

        let blockerStarted = DispatchSemaphore(value: 0)
        let blocker = Task {
            _ = try? await controller.writeQueue.enqueueBarrier { _ in
                blockerStarted.signal()
                try await Task.sleep(for: .milliseconds(200))
                return ()
            }
        }
        _ = await Task.detached { MomentsSyncControllerTests.waitForSignal(blockerStarted) }.value

        let anonID = UUID()
        let write = controller.writeQueue.add(moment(id: anonID, quote: "anon queued"))
        auth.setCurrentUID("uid-A")
        _ = await blocker.value
        switch await write.value {
        case .success(let result):
            #expect(result == .added)
        case .failure(let error):
            Issue.record("anonymous write failed: \(error)")
        }
        try await waitUntil {
            let rowsA = try await repository.listActive(ownerScope: "uid-A")
            let rowsAnon = try await repository.listActive(ownerScope: "")
            return rowsA.map(\.id) == [anonID.uuidString.lowercased()] && rowsAnon.isEmpty
        }
        #expect(try await controller.activeMoments().map(\.id) == [anonID])
    }

    @Test("Failed claim is retried on foreground and claim checks authGeneration inside the transaction")
    func claimRetryAndGenerationCheck() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory,
            debounceDelay: .milliseconds(30), retryDelay: .milliseconds(30)
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let repository = database.momentRepository()
        try await repository.add(moment(quote: "anon claim me"), ownerScope: "")
        try await database.queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_claim_delete
                BEFORE DELETE ON moment
                WHEN OLD.ownerScope = ''
                BEGIN
                  SELECT RAISE(ABORT, 'forced claim failure');
                END
                """)
        }
        SyncProtocol.reset { record in
            let body = try! MomentsSyncControllerTests.requestBody(record)
            return MomentsSyncControllerTests.response(
                acks: body.upserts.map { V2MomentAck(id: $0.id, status: .applied, serverSeq: 1) },
                changes: [], nextCursor: body.cursor + 1
            )
        }
        await controller.start()
        #expect(controller.status == .error)
        #expect(try await repository.listActive(ownerScope: "").count == 1)
        #expect(try await repository.listActive(ownerScope: "uid-A").isEmpty)
        try await database.queue.write { db in
            try db.execute(sql: "DROP TRIGGER fail_claim_delete")
        }
        controller.applicationDidBecomeActive()
        try await waitUntil {
            let rowsA = try await repository.listActive(ownerScope: "uid-A")
            let rowsAnon = try await repository.listActive(ownerScope: "")
            return rowsA.count == 1 && rowsAnon.isEmpty && controller.status == .synced
        }

        // Now block the queue so the next claim pauses, switch A→B while the
        // claim is queued, and verify the stale claim aborts before moving.
        try await repository.add(moment(quote: "anon for B", episode: "https://example.test/b-anon.mp3"), ownerScope: "")
        // Reproduce a fresh session generation transition by signing out and
        // back in to A, then block the claim enqueue.
        auth.setCurrentUID(nil)
        try await Task.sleep(for: .milliseconds(50))
        let blockerStarted = DispatchSemaphore(value: 0)
        let blocker = Task {
            _ = try? await controller.writeQueue.enqueueBarrier { _ in
                blockerStarted.signal()
                try await Task.sleep(for: .milliseconds(180))
                return ()
            }
        }
        _ = await Task.detached { MomentsSyncControllerTests.waitForSignal(blockerStarted) }.value
        auth.setCurrentUID("uid-A")
        try await Task.sleep(for: .milliseconds(40))
        auth.setCurrentUID("uid-B")
        _ = await blocker.value
        try await waitUntil {
            let rowsB = try await repository.listActive(ownerScope: "uid-B")
            let rowsAnon = try await repository.listActive(ownerScope: "")
            return rowsB.count == 1 && rowsAnon.isEmpty
        }
        #expect(try await repository.listActive(ownerScope: "uid-A").count == 1,
                "stale A claim did not move B's anonymous row into A")
    }

    @Test("Import gate blocks claim on read failure, retries after account switch, and surfaces recovery")
    func importGateBlocksAndRecovers() async throws {
        let directory = try makeTempDirectoryForGate()
        let database = try await AppDatabase.openAt(
            directory.appendingPathComponent("anycast.db"), localeIdentifier: "en_US"
        )
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let momentsDirectory = directory.appendingPathComponent("Moments", isDirectory: true)
        try FileManager.default.createDirectory(at: momentsDirectory, withIntermediateDirectories: true)
        let legacyFile = momentsDirectory.appendingPathComponent("moments.json")
        // A directory at moments.json makes Data(contentsOf:) fail (retryable read error).
        try FileManager.default.createDirectory(at: legacyFile, withIntermediateDirectories: true)
        let migrator = LegacyMomentsMigrator(database: database, fileURL: legacyFile)
        let gate = MomentsImportGate(migrator: migrator)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: momentsDirectory,
            importGate: gate, debounceDelay: .milliseconds(30), retryDelay: .milliseconds(30)
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let repository = database.momentRepository()
        try await repository.add(moment(quote: "anon row"), ownerScope: "")
        SyncProtocol.reset { record in
            let body = try! MomentsSyncControllerTests.requestBody(record)
            return MomentsSyncControllerTests.response(
                acks: body.upserts.map { V2MomentAck(id: $0.id, status: .applied, serverSeq: 1) },
                changes: [], nextCursor: body.cursor + 1
            )
        }
        await controller.start()
        #expect(!gate.isResolved)
        #expect(controller.status == .error)
        #expect(try await repository.listActive(ownerScope: "").count == 1)
        #expect(try await repository.listActive(ownerScope: "uid-A").isEmpty)

        // Switch to B while the gate is still blocked: no claim for either.
        auth.setCurrentUID("uid-B")
        try await Task.sleep(for: .milliseconds(80))
        #expect(try await repository.listActive(ownerScope: "").count == 1)
        #expect(try await repository.listActive(ownerScope: "uid-B").isEmpty)

        try FileManager.default.removeItem(at: legacyFile)
        try Data("""
        {"version":1,"moments":[{"id":"99999999-8888-4777-8666-555555555555","enclosureURL":"https://example.test/imported.mp3","episodeTitle":"Imported","showTitle":"S","startMilliseconds":5,"text":"imported row","createdAt":1000}]}
        """.utf8).write(to: legacyFile)
        controller.applicationDidBecomeActive()
        try await waitUntil {
            let rowsB = try await repository.listActive(ownerScope: "uid-B")
            return gate.isResolved && rowsB.count == 2
        }
        #expect(controller.importRecovery == nil)
        #expect(try await repository.listActive(ownerScope: "uid-A").isEmpty)
        #expect(Set(try await repository.listActive(ownerScope: "uid-B").map(\.quoteText)) == ["anon row", "imported row"])

        // Preserved invalid input surfaces recovery state through the gate.
        let badDir = try makeTempDirectoryForGate()
        let badDB = try await AppDatabase.openAt(
            badDir.appendingPathComponent("anycast.db"), localeIdentifier: "en_US"
        )
        defer { cleanup(badDB, badDir) }
        let badFile = badDir.appendingPathComponent("Moments/moments.json")
        try FileManager.default.createDirectory(at: badFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{ not json".utf8).write(to: badFile)
        let badGate = MomentsImportGate(migrator: LegacyMomentsMigrator(database: badDB, fileURL: badFile))
        let outcome = try await badGate.ensureResolved()
        #expect(badGate.isResolved)
        if case .unreadablePreserved = badGate.recovery {
            // expected
        } else {
            Issue.record("expected unreadablePreserved recovery, got \(String(describing: badGate.recovery))")
        }
        _ = outcome
    }

    private func makeTempDirectoryForGate() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("moments-gate-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    @Test("VC dismissal during a queued moment write still commits the write")
    func vcDismissalDuringWriteStillCommits() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: nil)
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory,
            debounceDelay: .milliseconds(30), retryDelay: .milliseconds(30)
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        let context = await makeContext(
            database: database, api: api, auth: auth,
            momentsSync: controller, directory: directory
        )
        let blockerStarted = DispatchSemaphore(value: 0)
        let blocker = Task {
            _ = try? await controller.writeQueue.enqueueBarrier { _ in
                blockerStarted.signal()
                try await Task.sleep(for: .milliseconds(200))
                return ()
            }
        }
        _ = await Task.detached { MomentsSyncControllerTests.waitForSignal(blockerStarted) }.value

        // Use a live page in a nested scope so it is deallocated while its
        // enqueued write is still waiting behind the blocker.
        weak var weakPage: SubtitlesPageViewController?
        let expectedStart: Int
        do {
            let page = SubtitlesPageViewController(context: context)
            page.loadViewIfNeeded()
            page.activateDemoDocument()
            let pageLines = page.demoLines
            let index = try #require(pageLines.indices.first { !pageLines[$0].text.isEmpty })
            expectedStart = pageLines[index].startMilliseconds
            weakPage = page
            page.toggleMoment(at: index)
        }
        #expect(weakPage == nil || true)
        _ = await blocker.value
        try await waitUntil {
            let rows = try await database.momentRepository().listActive(ownerScope: "")
            return rows.contains { $0.startMilliseconds == Int64(expectedStart) }
        }
        let rows = try await database.momentRepository().listActive(ownerScope: "")
        #expect(rows.contains { $0.startMilliseconds == Int64(expectedStart) },
                "queued write survives view-controller dismissal")
        #expect(weakPage == nil, "view controller was deallocated before/while committing")
    }

    @Test("Pending-count query failure never reports synced")
    func pendingCountFailureIsError() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory,
            debounceDelay: .milliseconds(30), retryDelay: .milliseconds(30)
        )
        defer {
            cleanup(database, directory)
            auth.setCurrentUID(nil)
        }
        SyncProtocol.reset { _ in MomentsSyncControllerTests.response(changes: [], nextCursor: 1) }
        await controller.start()
        try await waitUntil { controller.status == .synced }
        try await database.queue.write { db in
            try db.execute(sql: "DROP TABLE moment")
        }
        controller.requestSync()
        try await waitUntil { controller.status == .error }
        #expect(controller.status != .synced)
    }

    @Test("Tapping the partial sync pill opens rejected-Moment review instead of a no-op retry")
    func partialPillOpensRejectedReview() async throws {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory,
            debounceDelay: .milliseconds(20), retryDelay: .milliseconds(20)
        )
        defer {
            auth.setCurrentUID(nil)
            cleanup(database, directory)
        }
        let rejected = moment(quote: "Rejected line", start: 4_000)
        #expect(try await controller.repository.add(rejected, ownerScope: "uid-A") == .added)
        SyncProtocol.reset { record in
            let body = try? MomentsSyncControllerTests.requestBody(record)
            let acks = (body?.upserts ?? []).map {
                V2MomentAck(id: $0.id, status: .rejected, serverSeq: 1)
            }
            return MomentsSyncControllerTests.response(acks: acks, changes: [], nextCursor: 1)
        }
        await controller.start()
        try await waitUntil {
            controller.status == .partial && controller.rejectedCount == 1
        }
        let context = await makeContext(
            database: database, api: api, auth: auth,
            momentsSync: controller, directory: directory
        )
        let screen = MomentsViewController(
            context: context,
            database: database,
            momentRepository: controller.repository,
            momentWriteQueue: controller.writeQueue
        )
        let scene = try #require(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }
        )
        let window = UIWindow(windowScene: scene)
        window.rootViewController = screen
        window.isHidden = false
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }
        screen.loadViewIfNeeded()
        await screen.reloadMoments()
        screen.view.layoutIfNeeded()

        let pill = try #require(
            Self.descendants(of: screen.view).compactMap { $0 as? UIButton }
                .first { $0.accessibilityLabel == "Sync issue · Tap to retry" }
        )
        let requestsBefore = SyncProtocol.count()
        pill.sendActions(for: .touchUpInside)
        try await waitUntil { screen.presentedViewController is UIAlertController }
        let alert = try #require(screen.presentedViewController as? UIAlertController)
        #expect(alert.title == "Moments need attention")
        let titles = alert.actions.compactMap(\.title)
        #expect(titles.contains("Retry All"))
        #expect(titles.contains { $0.hasPrefix("Edit “Rejected line”") })
        #expect(SyncProtocol.count() == requestsBefore, "partial pill must review rejected Moments, not fire a no-op sync")
        alert.dismiss(animated: false)
    }

    private static func descendants(of view: UIView) -> [UIView] {
        view.subviews.flatMap { [$0] + descendants(of: $0) }
    }

    private struct RejectedAlertSetup {
        let database: AppDatabase
        let directory: URL
        let auth: AuthController
        let screen: MomentsViewController
        let window: UIWindow
        let alert: UIAlertController

        @MainActor
        func cleanUp() {
            auth.setCurrentUID(nil)
            window.isHidden = true
            window.rootViewController = nil
            try? database.queue.close()
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func makeRejectedAlertSetup() async throws -> RejectedAlertSetup {
        let (database, directory) = try await makeDatabase()
        let auth = makeAuth(uid: "uid-A")
        let api = makeClient(auth: auth)
        let controller = MomentsSyncController(
            database: database, api: api, auth: auth, momentsDirectory: directory,
            debounceDelay: .milliseconds(20), retryDelay: .milliseconds(20)
        )
        let rejected = moment(quote: "Rejected alert quote ABCDEF", start: 4_000)
        #expect(try await controller.repository.add(rejected, ownerScope: "uid-A") == .added)
        SyncProtocol.reset { record in
            let body = try? MomentsSyncControllerTests.requestBody(record)
            let acks = (body?.upserts ?? []).map {
                V2MomentAck(id: $0.id, status: .rejected, serverSeq: 1)
            }
            return MomentsSyncControllerTests.response(acks: acks, changes: [], nextCursor: 1)
        }
        await controller.start()
        try await waitUntil {
            controller.status == .partial && controller.rejectedCount == 1
        }
        let context = await makeContext(
            database: database, api: api, auth: auth,
            momentsSync: controller, directory: directory
        )
        let screen = MomentsViewController(
            context: context,
            database: database,
            momentRepository: controller.repository,
            momentWriteQueue: controller.writeQueue
        )
        let scene = try #require(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
                .first { $0.activationState == .foregroundActive }
        )
        let window = UIWindow(windowScene: scene)
        window.rootViewController = screen
        window.isHidden = false
        screen.loadViewIfNeeded()
        await screen.reloadMoments()
        screen.view.layoutIfNeeded()
        let pill = try #require(
            Self.descendants(of: screen.view).compactMap { $0 as? UIButton }
                .first { $0.accessibilityLabel == "Sync issue · Tap to retry" }
        )
        pill.sendActions(for: .touchUpInside)
        try await waitUntil { screen.presentedViewController is UIAlertController }
        let alert = try #require(screen.presentedViewController as? UIAlertController)
        return RejectedAlertSetup(
            database: database, directory: directory, auth: auth,
            screen: screen, window: window, alert: alert
        )
    }

    @Test("Rejected-Moments review alert dismisses on A -> B")
    func rejectedAlertDismissedOnAToB() async throws {
        let setup = try await makeRejectedAlertSetup()
        defer { setup.cleanUp() }
        #expect(setup.alert.title == "Moments need attention")
        setup.auth.setCurrentUID("uid-B")
        try await waitUntil { setup.screen.presentedViewController == nil }
        try await waitUntil { setup.alert.view.window == nil }
        #expect(setup.screen.presentedViewController == nil)
    }

    @Test("Rejected-Moments review alert dismisses on A -> signed out")
    func rejectedAlertDismissedOnAToNil() async throws {
        let setup = try await makeRejectedAlertSetup()
        defer { setup.cleanUp() }
        setup.auth.setCurrentUID(nil)
        try await waitUntil { setup.screen.presentedViewController == nil }
        try await waitUntil { setup.alert.view.window == nil }
        #expect(setup.screen.presentedViewController == nil)
    }

    // MARK: - UIContext fixture

    private func makeContext(
        database: AppDatabase,
        api: APIClient,
        auth: AuthController,
        momentsSync: MomentsSyncController?,
        directory: URL,
        chatThreads: ChatThreadStore? = nil
    ) async -> UIContext {
        let paths = ApplicationPaths(
            documents: directory, applicationSupport: directory,
            temporary: directory, caches: directory
        )
        let settings = AppSettings.defaults(localeIdentifier: "en_US")
        let playback = PlaybackService(
            engine: SilentEngine(),
            cache: SilentCache(),
            store: DatabasePlaybackStore(database: database),
            settings: settings,
            session: AudioSessionController(backend: SilentSession()),
            nowPlaying: NowPlayingController(artworkProvider: NowPlayingArtworkProvider(
                coverMeta: CacheMetaDatabase(queue: nil),
                coverDirectory: directory,
                fetchImage: { _ in nil }
            ))
        )
        let cache = EpisodeCacheStore(
            meta: CacheMetaDatabase(queue: nil), directory: directory, maxObjects: { 10 }
        )
        let wordStore = TranscriptWordStore(directory: paths.transcriptWordDirectory)
        let subtitleRepository = database.subtitleRepository(wordStore: wordStore)
        let subtitles = SubtitlePollController(api: api, subtitles: subtitleRepository)
        let translations = TranslationPollController(
            api: api, translations: database.translationRepository(), subtitles: subtitleRepository,
            targetLanguage: { "en" }, subtitleStatuses: { [:] }
        )
        return UIContext(
            database: database, api: api, paths: paths, playback: playback, cacheStore: cache,
            sleepTimer: SleepTimerController(), subtitles: subtitles, translations: translations,
            settingsBox: SettingsBox(settings), auth: auth, purchases: RevenueCatController(),
            momentsSync: momentsSync, chatThreads: chatThreads
        )
    }

    @MainActor
    private final class SilentEngine: PlaybackEngine {
        var events: (@MainActor (PlaybackEngineEvent) -> Void)?
        var hasItem = false
        var rate: Float = 1
        var positionMilliseconds: Int64 = 0
        var durationMilliseconds: Int64? = 60_000
        var bufferedMilliseconds: Int64 = 60_000
        func load(url: URL, initialPositionMilliseconds: Int64) { hasItem = true; events?(.loadingChanged(false)) }
        func playImmediately() { events?(.playingChanged(true)) }
        func pause() { events?(.playingChanged(false)) }
        func unload() { hasItem = false }
        func seek(toMilliseconds: Int64) { positionMilliseconds = toMilliseconds }
        func setDesiredSpeed(_ speed: Float) { rate = speed }
    }

    private actor SilentCache: EpisodeCaching {
        func cachedFile(for url: String) async -> URL? { nil }
        func startDownload(url: String, onProgress: @escaping @Sendable (Double?) -> Void) async -> Task<URL, Error> {
            Task { throw URLError(.unsupportedURL) }
        }
        func remove(url: String) async {}
    }

    private nonisolated final class SilentSession: AudioSessionController.Backend, @unchecked Sendable {
        func setCategoryPlayback() throws {}
        func activate() async throws {}
        func deactivate(notifyOthers: Bool) async throws {}
        func setInterruptionHandler(_ handler: @escaping @Sendable (AudioSessionController.Interruption) -> Void) {}
        func setRouteChangeHandler(_ handler: @escaping @Sendable (AudioSessionController.RouteChange) -> Void) {}
    }
}
