import Foundation
import Testing
import UIKit
@testable import AnycastKit
@testable import Anycast

@Suite(.serialized)
@MainActor
struct ListeningSyncControllerTests {

    // MARK: - Scripted HTTP transport

    nonisolated final class WireProtocol: URLProtocol, @unchecked Sendable {
        nonisolated struct Recorded: Sendable {
            let method: String
            let url: URL
            let headers: [String: String]
            let body: Data

            var token: String? {
                guard let value = headers["Authorization"] else { return nil }
                guard value.hasPrefix("Bearer ") else { return nil }
                return String(value.dropFirst("Bearer ".count))
            }
        }

        nonisolated struct Outcome: @unchecked Sendable {
            var status: Int
            var body: Data
            var headers: [String: String]
            var failure: URLError.Code?
            var gate: DispatchSemaphore?

            static func response(
                status: Int = 200,
                body: Data = Data("{}".utf8),
                headers: [String: String] = ["Content-Type": "application/json"]
            ) -> Outcome {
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

        nonisolated static func reset(_ handler: @escaping @Sendable (Recorded) -> Outcome) {
            lock.lock()
            self.handler = handler
            recorded = []
            lock.unlock()
        }

        nonisolated static func records() -> [Recorded] {
            lock.lock()
            defer { lock.unlock() }
            return recorded
        }

        nonisolated static func count() -> Int {
            lock.lock()
            defer { lock.unlock() }
            return recorded.count
        }

        nonisolated static func body(of request: URLRequest) -> Data {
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

    nonisolated final class LockedBox<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: T
        init(_ value: T) { self.value = value }
        func get() -> T {
            lock.lock(); defer { lock.unlock() }; return value
        }
        func set(_ newValue: T) {
            lock.lock(); value = newValue; lock.unlock()
        }
        func update(_ transform: (T) -> T) {
            lock.lock(); value = transform(value); lock.unlock()
        }
    }

    @MainActor
    final class ManualClock {
        var wall: Date
        var monotonic: TimeInterval
        init(wall: Date, monotonic: TimeInterval = 1_000) {
            self.wall = wall
            self.monotonic = monotonic
        }
        func advance(_ seconds: TimeInterval) {
            wall = wall.addingTimeInterval(seconds)
            monotonic += seconds
        }
    }

    nonisolated struct RequestBody: Decodable {
        let cursor: Int64?
        let expectedClearGeneration: Int?
        let sessions: [ListeningSessionWirePayload]?

        enum CodingKeys: String, CodingKey {
            case cursor
            case expectedClearGeneration = "expected_clear_generation"
            case sessions
        }
    }

    nonisolated private static func requestBody(_ record: WireProtocol.Recorded) -> RequestBody? {
        try? JSONDecoder().decode(RequestBody.self, from: record.body)
    }

    nonisolated private static func syncOutcome(
        resetRequired: Bool = false,
        clearGeneration: Int = 1,
        serverTimeMs: Int64 = 1_770_000_100_000,
        acks: [ListeningSessionSyncAck] = [],
        nextCursor: Int64 = 1,
        hasMore: Bool = false,
        sessions: [ListeningSessionWireRow] = []
    ) -> WireProtocol.Outcome {
        let response = ListeningSessionSyncResponse(
            resetRequired: resetRequired,
            clearGeneration: clearGeneration,
            serverTimeMs: serverTimeMs,
            acks: acks,
            nextCursor: nextCursor,
            hasMore: hasMore,
            sessions: sessions
        )
        return .response(body: try! JSONEncoder().encode(response))
    }

    nonisolated private static func wireRow(from row: ListeningSessionRow) -> ListeningSessionWireRow {
        ListeningSessionWireRow(
            id: row.id,
            deviceId: row.deviceId,
            enclosureUrl: row.enclosureUrl,
            episodeKey: row.episodeKey,
            rssFeedUrl: row.rssFeedUrl,
            showTitle: row.showTitle,
            episodeTitle: row.episodeTitle,
            artworkUrl: row.artworkUrl,
            startedAtMs: row.startedAtMs,
            endedAtMs: row.endedAtMs,
            timezoneOffsetMinutes: row.timezoneOffsetMinutes,
            localDay: row.localDay,
            localHour: row.localHour,
            audibleSeconds: row.audibleSeconds,
            playbackRate: row.playbackRate,
            startPositionSeconds: row.startPositionSeconds,
            endPositionSeconds: row.endPositionSeconds,
            episodeDurationSeconds: row.episodeDurationSeconds,
            completed: row.completed,
            createdAtMs: row.createdAtMs,
            serverSeq: 5
        )
    }

    private func makeClient(auth: AuthController) -> APIClient {
        let snapshot = auth.requestSnapshot
        let identities = LockedBox<[String: NSObject]>([:])
        return APIClient(
            client: HTTPClient(protocolClasses: [WireProtocol.self]),
            tokenProvider: {
                snapshot.current().uid.map { "token-\($0)" }
            },
            forceRefreshTokenProvider: nil,
            pinnedTokenProvider: AuthController.makePinnedTokenProvider(snapshot: snapshot) {
                guard let uid = snapshot.current().uid else { return nil }
                let identity: NSObject = {
                    let lock = NSLock()
                    lock.lock(); defer { lock.unlock() }
                    if let existing = identities.get()[uid] { return existing }
                    let created = NSObject()
                    identities.update { var copy = $0; copy[uid] = created; return copy }
                    return created
                }()
                return AuthController.PinnedRequestUser(uid: uid, identity: identity) { _ in
                    "token-\(uid)"
                }
            },
            pinnedGenerationProvider: { snapshot.current().generation }
        )
    }

    private struct Harness {
        let database: AppDatabase
        let directory: URL
        let auth: AuthController
        let api: APIClient
        let clock: ManualClock
        let controller: ListeningSyncController
        let repository: ListeningSessionRepository
    }

    private func startDate(
        _ year: Int = 2026, _ month: Int = 3, _ day: Int = 10,
        _ hour: Int = 12, minute: Int = 0, second: Int = 0
    ) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        return cal.date(from: DateComponents(
            year: year, month: month, day: day,
            hour: hour, minute: minute, second: second
        ))!
    }

    private func makeHarness(
        uid: String? = "uid-A",
        start: Date? = nil,
        debounceDelay: Duration = .milliseconds(30),
        retryDelay: Duration = .milliseconds(30)
    ) async throws -> Harness {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("listening-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try await AppDatabase.openAt(
            directory.appendingPathComponent("anycast.db"), localeIdentifier: "en_US"
        )
        let auth = AuthController()
        auth.setCurrentUID(uid)
        let api = makeClient(auth: auth)
        let clock = ManualClock(wall: start ?? startDate())
        let zone = TimeZone(secondsFromGMT: 0)!
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let configuration = ListeningSessionCollector.Configuration(
            checkpointInterval: 30, calendar: calendar, timeZone: zone
        )
        let controller = ListeningSyncController(
            database: database,
            api: api,
            auth: auth,
            configuration: configuration,
            now: { clock.wall },
            nowMonotonic: { clock.monotonic },
            debounceDelay: debounceDelay,
            foregroundThrottle: 60,
            retryDelay: retryDelay
        )
        return Harness(
            database: database,
            directory: directory,
            auth: auth,
            api: api,
            clock: clock,
            controller: controller,
            repository: database.listeningSessionRepository()
        )
    }

    private func cleanUp(_ h: Harness) {
        try? h.database.queue.close()
        try? FileManager.default.removeItem(at: h.directory)
    }

    private func makeRow(
        ownerScope: String,
        state: ListeningSessionState = .finalized,
        generation: Int = 0,
        audibleSeconds: Int = 60,
        id: UUID = UUID(),
        enclosure: String? = nil,
        showTitle: String = "Show",
        episodeTitle: String = "Episode",
        rssFeedUrl: String? = "https://shows.example.test/feed.xml",
        artworkUrl: String? = nil,
        startedAtMs: Int64 = 1_770_000_000_000
    ) -> ListeningSessionRow {
        let url = enclosure ?? "https://episodes.example.test/\(id.uuidString.lowercased()).mp3"
        return ListeningSessionRow(
            ownerScope: ownerScope,
            id: id.uuidString.lowercased(),
            state: state,
            clearGeneration: generation,
            deviceId: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
            enclosureUrl: url,
            rssFeedUrl: rssFeedUrl,
            showTitle: showTitle,
            episodeTitle: episodeTitle,
            artworkUrl: artworkUrl,
            startedAtMs: startedAtMs,
            endedAtMs: startedAtMs + Int64(audibleSeconds) * 1_000,
            timezoneOffsetMinutes: 0,
            audibleSeconds: audibleSeconds,
            playbackRate: 1.0,
            startPositionSeconds: 0,
            endPositionSeconds: audibleSeconds,
            episodeDurationSeconds: 3_600,
            completed: 0,
            createdAtMs: startedAtMs
        )
    }

    private func waitUntil(
        timeout: Duration = .seconds(4),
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

    private func snapshot(
        _ reason: PlaybackSnapshot.Reason,
        isAudible: Bool,
        clock: ManualClock,
        positionMs: Int64 = 0,
        speed: Float = 1.0,
        url: String = "https://episodes.example.test/live-episode.mp3"
    ) -> PlaybackSnapshot {
        let episode = PlaybackEpisodeSnapshot(
            enclosureURL: url,
            rssFeedURL: "https://shows.example.test/feed.xml",
            showTitle: "Live Show",
            episodeTitle: "Live Episode",
            artworkURL: nil,
            durationMilliseconds: 1_800_000
        )
        return PlaybackSnapshot(
            sequence: 1,
            reason: reason,
            previousEpisode: episode,
            currentEpisode: episode,
            mediaSessionID: UUID(),
            monotonicUptime: clock.monotonic,
            positionMilliseconds: positionMs,
            speed: speed,
            isAudible: isAudible
        )
    }

    // MARK: - Drafts / upload contract

    @Test("Drafts are never uploaded; finalized rows upload with expected_clear_generation and only inserted/duplicate acks mark synced")
    func draftsNeverUploadedAndAcksAppliedPerID() async throws {
        let h = try await makeHarness()
        defer { cleanUp(h); h.auth.setCurrentUID(nil) }
        let draftID = UUID()
        let finalizedID = UUID()
        let rejectedID = UUID()
        WireProtocol.reset { record in
            let body = Self.requestBody(record)
            let sessions = body?.sessions ?? []
            let acks = sessions.map {
                ListeningSessionSyncAck(id: $0.id, status: .inserted, serverSeq: 1)
            }
            return Self.syncOutcome(clearGeneration: 1, acks: acks, nextCursor: 1, hasMore: false)
        }
        await h.controller.start()
        try await waitUntil { h.controller.status == .synced }
        let bootstrapRecords = WireProtocol.records()
        let bootstrap = try #require(bootstrapRecords.first)
        #expect(bootstrap.body.range(of: Data("expected_clear_generation".utf8)) == nil)
        try await h.repository.insertOrReplace(
            makeRow(ownerScope: "uid-A", state: .draft, generation: 1, audibleSeconds: 25, id: draftID)
        )
        try await h.repository.insertOrReplace(
            makeRow(ownerScope: "uid-A", state: .finalized, generation: 1, id: finalizedID)
        )
        try await h.repository.insertOrReplace(
            makeRow(ownerScope: "uid-A", state: .finalized, generation: 1, id: rejectedID)
        )
        WireProtocol.reset { record in
            let body = Self.requestBody(record)
            let sessions = body?.sessions ?? []
            let acks = sessions.map { session -> ListeningSessionSyncAck in
                if session.id == rejectedID.uuidString.lowercased() {
                    return ListeningSessionSyncAck(
                        id: session.id, status: .rejected,
                        code: "INVALID_SESSION", message: "bad"
                    )
                }
                return ListeningSessionSyncAck(id: session.id, status: .inserted, serverSeq: 2)
            }
            return Self.syncOutcome(clearGeneration: 1, acks: acks, nextCursor: 5, hasMore: false)
        }
        h.controller.requestSync()
        try await waitUntil {
            let finalized = try await h.repository.fetch(
                ownerScope: "uid-A", id: finalizedID.uuidString.lowercased()
            )
            let rejected = try await h.repository.fetch(
                ownerScope: "uid-A", id: rejectedID.uuidString.lowercased()
            )
            return finalized?.syncedAtMs != nil && rejected?.syncRejected == 1
        }

        let records = WireProtocol.records()
        let sessionRequests = records.compactMap { record -> RequestBody? in
            let body = Self.requestBody(record)
            return (body?.sessions?.isEmpty == false) ? body : nil
        }
        #expect(!sessionRequests.isEmpty)
        let uploadedIDs = Set(sessionRequests.flatMap { ($0.sessions ?? []).map(\.id) })
        #expect(uploadedIDs.contains(finalizedID.uuidString.lowercased()))
        #expect(uploadedIDs.contains(rejectedID.uuidString.lowercased()))
        #expect(!uploadedIDs.contains(draftID.uuidString.lowercased()))
        #expect(records.allSatisfy { !$0.body.isEmpty || $0.url.path.contains("/listening/sync") })
        #expect(sessionRequests.allSatisfy { $0.expectedClearGeneration == 1 })

        let draft = try #require(try await h.repository.fetch(
            ownerScope: "uid-A", id: draftID.uuidString.lowercased()
        ))
        #expect(draft.state == "draft")
        #expect(draft.syncedAtMs == nil)
        #expect(try await h.repository.fetch(
            ownerScope: "uid-A", id: finalizedID.uuidString.lowercased()
        )?.syncedAtMs != nil)
        let rejected = try #require(try await h.repository.fetch(
            ownerScope: "uid-A", id: rejectedID.uuidString.lowercased()
        ))
        #expect(rejected.syncRejected == 1)
        #expect(rejected.syncedAtMs == nil)
    }

    @Test("Multi-batch upload chunks at 100 sessions and drains with no extra pull requests")
    func multiBatchChunkByCount() async throws {
        let h = try await makeHarness()
        defer { cleanUp(h); h.auth.setCurrentUID(nil) }
        for _ in 0..<105 {
            try await h.repository.insertOrReplace(
                makeRow(ownerScope: "uid-A", state: .finalized, generation: 0)
            )
        }
        WireProtocol.reset { record in
            let body = Self.requestBody(record)
            let sessions = body?.sessions ?? []
            let acks = sessions.map {
                ListeningSessionSyncAck(id: $0.id, status: .inserted, serverSeq: 1)
            }
            return Self.syncOutcome(clearGeneration: 1, acks: acks, nextCursor: 1, hasMore: false)
        }
        await h.controller.start()
        try await waitUntil {
            let pending = try await h.repository.pendingCount(ownerScope: "uid-A")
            return pending == 0 && h.controller.status == .synced
        }
        let records = WireProtocol.records()
        let sessionRequests = records.compactMap { record -> RequestBody? in
            let body = Self.requestBody(record)
            return (body?.sessions?.isEmpty == false) ? body : nil
        }
        #expect(sessionRequests.map { ($0.sessions ?? []).count }.sorted() == [5, 100])
        #expect(records.count == 3, "one bootstrap + two upload batches, zero extra downloads")
        #expect(sessionRequests.allSatisfy { ($0.sessions ?? []).count <= 100 })
        #expect(sessionRequests.allSatisfy { $0.expectedClearGeneration == 1 })
        #expect(try await h.repository.pendingCount(ownerScope: "uid-A") == 0)
    }

    @Test("256 KiB body cap splits large-session batches safely")
    func multiBatchChunkByBytes() async throws {
        let h = try await makeHarness()
        defer { cleanUp(h); h.auth.setCurrentUID(nil) }
        let longURL = "https://example.test/" + String(repeating: "x", count: 1_850)
        let longRSS = "https://example.test/" + String(repeating: "y", count: 1_850)
        let longArtwork = "https://example.test/" + String(repeating: "z", count: 1_850)
        for index in 0..<40 {
            let id = UUID()
            let enclosure = index == 0 ? longURL : "https://example.test/\(longURL.suffix(1_850))-\(index)"
            let url = enclosure.utf8.count <= 2_048 ? enclosure : longURL
            try await h.repository.insertOrReplace(
                makeRow(
                    ownerScope: "uid-A",
                    state: .finalized,
                    generation: 0,
                    id: id,
                    enclosure: url,
                    showTitle: String(repeating: "S", count: 400),
                    episodeTitle: String(repeating: "E", count: 900),
                    rssFeedUrl: longRSS,
                    artworkUrl: longArtwork
                )
            )
        }
        WireProtocol.reset { record in
            let body = Self.requestBody(record)
            let sessions = body?.sessions ?? []
            let acks = sessions.map {
                ListeningSessionSyncAck(id: $0.id, status: .inserted, serverSeq: 1)
            }
            return Self.syncOutcome(clearGeneration: 1, acks: acks, nextCursor: 1, hasMore: false)
        }
        await h.controller.start()
        try await waitUntil {
            let pending = try await h.repository.pendingCount(ownerScope: "uid-A")
            return pending == 0 && h.controller.status == .synced
        }
        let records = WireProtocol.records()
        let sessionRecords = records.filter {
            (Self.requestBody($0)?.sessions?.isEmpty == false)
        }
        #expect(sessionRecords.count >= 2)
        #expect(sessionRecords.allSatisfy { $0.body.count <= APIClient.listeningSyncMaxBodyBytes })
        #expect(sessionRecords.allSatisfy { (Self.requestBody($0)?.sessions?.count ?? 0) <= 100 })
        #expect(try await h.repository.pendingCount(ownerScope: "uid-A") == 0)
    }

    // MARK: - clear_generation / reset_required

    @Test("reset_required wipes older-generation rows for the scope, advances generation/cursor, and re-pulls from zero")
    func resetRequiredWipeAndRepull() async throws {
        let h = try await makeHarness()
        defer { cleanUp(h); h.auth.setCurrentUID(nil) }
        try await h.repository.markGenerationBootstrapped(ownerScope: "uid-A", generation: 0)
        let oldID = UUID()
        try await h.repository.insertOrReplace(
            makeRow(ownerScope: "uid-A", state: .finalized, generation: 0, id: oldID)
        )
        let remoteID = UUID()
        let remoteRow = makeRow(ownerScope: "uid-A", state: .finalized, generation: 1,
                                audibleSeconds: 90, id: remoteID)
        let remoteWire = Self.wireRow(from: remoteRow)
        let syncCalls = LockedBox(0)
        WireProtocol.reset { record in
            let body = Self.requestBody(record)
            let index = syncCalls.get()
            syncCalls.set(index + 1)
            if index == 0 {
                // Pending upload sees a stale generation → reset_required.
                return Self.syncOutcome(
                    resetRequired: true, clearGeneration: 1,
                    serverTimeMs: 1_770_000_200_000, acks: [],
                    nextCursor: 0, hasMore: true, sessions: []
                )
            }
            return Self.syncOutcome(
                clearGeneration: 1, serverTimeMs: 1_770_000_200_500,
                acks: [], nextCursor: 9, hasMore: false, sessions: [remoteWire]
            )
        }
        await h.controller.start()
        try await waitUntil {
            let fetched = try await h.repository.fetch(
                ownerScope: "uid-A", id: remoteID.uuidString.lowercased()
            )
            return fetched?.syncedAtMs != nil && h.controller.status == .synced
        }

        #expect(try await h.repository.fetch(
            ownerScope: "uid-A", id: oldID.uuidString.lowercased()
        ) == nil, "older generation local row wiped")
        let remote = try #require(try await h.repository.fetch(
            ownerScope: "uid-A", id: remoteID.uuidString.lowercased()
        ))
        #expect(remote.syncedAtMs == 1_770_000_200_500)
        #expect(try await h.repository.clearGeneration(ownerScope: "uid-A") == 1)
        #expect(try await h.repository.cursor(ownerScope: "uid-A") == 9)
        #expect(try await h.repository.isGenerationBootstrapped(ownerScope: "uid-A"))

        let records = WireProtocol.records()
        #expect(records.count == 2)
        let first = try #require(Self.requestBody(records[0]))
        #expect(first.expectedClearGeneration == 0)
        #expect(first.sessions?.isEmpty ?? true, "first request is the sign-in generation refresh")
        let second = try #require(Self.requestBody(records[1]))
        #expect(second.cursor == 0)
        #expect(second.expectedClearGeneration == 1)
        #expect(second.sessions?.isEmpty ?? true)
        #expect(h.controller.collector.currentClearGeneration == 1)
    }

    @Test("Repository reset_required preserves newly created unclaimed signed-out rows")
    func resetRepositoryPreservesAnonymous() async throws {
        let h = try await makeHarness(uid: nil)
        defer { cleanUp(h); h.auth.setCurrentUID(nil) }
        let oldID = UUID()
        let newID = UUID()
        let anonymousID = UUID()
        try await h.repository.insertOrReplace(
            makeRow(ownerScope: "uid-A", state: .finalized, generation: 0, id: oldID)
        )
        try await h.repository.insertOrReplace(
            makeRow(ownerScope: "uid-A", state: .finalized, generation: 1, id: newID)
        )
        try await h.repository.insertOrReplace(
            makeRow(ownerScope: "", state: .finalized, generation: 0, id: anonymousID)
        )
        try await h.repository.setCursor(11, ownerScope: "uid-A")
        let deleted = try await h.repository.applyResetRequired(
            ownerScope: "uid-A", clearGeneration: 1
        )
        #expect(deleted == 1)
        #expect(try await h.repository.fetch(ownerScope: "uid-A", id: oldID.uuidString.lowercased()) == nil)
        #expect(try await h.repository.fetch(ownerScope: "uid-A", id: newID.uuidString.lowercased()) != nil)
        #expect(try await h.repository.fetch(ownerScope: "", id: anonymousID.uuidString.lowercased()) != nil)
        #expect(try await h.repository.clearGeneration(ownerScope: "uid-A") == 1)
        #expect(try await h.repository.cursor(ownerScope: "uid-A") == 0)
    }

    // MARK: - Clear data reconciliation

    @Test("Timed-out clear keeps pendingListeningClear and local rows; reconciliation reuses the key and removes post-clear sessions only after confirmation")
    func clearTimeoutReconciliation() async throws {
        let h = try await makeHarness(retryDelay: .seconds(5))
        defer { cleanUp(h); h.auth.setCurrentUID(nil) }
        let serverGeneration = LockedBox(1)
        let clearCalls = LockedBox(0)
        let idempotencyKeys = LockedBox<[String]>([])
        WireProtocol.reset { record in
            if record.method == "DELETE", record.url.path == "/api/v2/listening/data" {
                let key = record.headers["Idempotency-Key"] ?? ""
                idempotencyKeys.update { $0 + [key] }
                let call = clearCalls.get()
                clearCalls.set(call + 1)
                // Both transport attempts of the first clear call time out
                // → the caller sees an ambiguous failure.
                if call < 2 {
                    return .failure(.timedOut)
                }
                serverGeneration.set(5)
                return .response(
                    body: Data(#"{"deleted":true,"clear_generation":5,"deleted_count":1}"#.utf8)
                )
            }
            let body = Self.requestBody(record)
            let sessions = body?.sessions ?? []
            let gen = serverGeneration.get()
            let acks = sessions.map {
                ListeningSessionSyncAck(id: $0.id, status: .inserted, serverSeq: 1)
            }
            return Self.syncOutcome(
                clearGeneration: gen, acks: acks, nextCursor: 1, hasMore: false
            )
        }
        await h.controller.start()
        try await waitUntil { h.controller.status == .synced }

        let preClearID = UUID()
        try await h.repository.insertOrReplace(
            makeRow(ownerScope: "uid-A", state: .finalized, generation: 1, id: preClearID)
        )
        let ok = await h.controller.clearListeningData()
        #expect(ok == false, "ambiguous timeout does not report success")
        let pending = try #require(try await h.repository.pendingClear())
        #expect(pending.ownerScope == "uid-A")
        #expect(APIClient.isValidIdempotencyKey(pending.idempotencyKey))
        #expect(try await h.repository.count(ownerScope: "uid-A") == 1,
                "local rows are not purged before a confirmed 200")
        #expect(h.controller.collector.isFrozen)
        let initialKey = try #require(idempotencyKeys.get().first)

        // Foreground reconciliation re-sends the same idempotency key.
        h.controller.applicationDidBecomeActive()
        try await waitUntil {
            let pending = try await h.repository.pendingClear()
            let count = try await h.repository.count(ownerScope: "uid-A")
            let generation = try await h.repository.clearGeneration(ownerScope: "uid-A")
            return pending == nil && count == 0 && generation == 5
        }
        try await waitUntil { h.controller.status == .synced }
        #expect(clearCalls.get() == 3, "two timed-out transport attempts + one reconciliation call")
        #expect(idempotencyKeys.get().count == 3)
        #expect(Set(idempotencyKeys.get()) == [initialKey],
                "reconciliation reuses the persisted Idempotency-Key")
        #expect(!h.controller.collector.isFrozen)

        // A session created after the confirmed clear is collected with the
        // new generation and uploaded without being deleted.
        h.clock.advance(10)
        h.controller.collector.handle(
            snapshot(.audibleBegan, isAudible: true, clock: h.clock)
        )
        h.clock.advance(8)
        h.controller.collector.handle(
            snapshot(.paused, isAudible: false, clock: h.clock, positionMs: 8_000)
        )
        try await waitUntil {
            let rows = try await h.repository.listFinalized(ownerScope: "uid-A")
            return rows.count == 1 && rows.first?.syncedAtMs != nil
        }
        let postClear = try #require(try await h.repository.listFinalized(ownerScope: "uid-A").first)
        #expect(postClear.clearGeneration == 5)
        #expect(postClear.audibleSeconds == 8)
        #expect(try await h.repository.pendingClear() == nil)
        #expect(try await h.repository.clearGeneration(ownerScope: "uid-A") == 5)
    }

    @Test("Signed-out clear purges locally with zero network traffic")
    func signedOutClearZeroNetwork() async throws {
        let h = try await makeHarness(uid: nil)
        defer { cleanUp(h); h.auth.setCurrentUID(nil) }
        WireProtocol.reset { _ in Self.syncOutcome(clearGeneration: 0) }
        let id = UUID()
        try await h.repository.insertOrReplace(
            makeRow(ownerScope: "", state: .finalized, generation: 0, id: id)
        )
        let ok = await h.controller.clearListeningData()
        #expect(ok)
        #expect(try await h.repository.count(ownerScope: "") == 0)
        #expect(WireProtocol.records().isEmpty, "no network traffic signed out")
    }

    // MARK: - Auth transitions

    @Test("A → nil → B finalizes A's active draft before switching; B only claims signed-out rows")
    func accountTransitionsFinalizeOldDraftAndClaimAnonymous() async throws {
        let h = try await makeHarness(uid: "uid-A")
        defer { cleanUp(h); h.auth.setCurrentUID(nil) }
        WireProtocol.reset { record in
            let token = record.token ?? ""
            let clearGeneration = token == "token-uid-B" ? 3 : 1
            let body = Self.requestBody(record)
            let sessions = body?.sessions ?? []
            let acks = sessions.map {
                ListeningSessionSyncAck(id: $0.id, status: .inserted, serverSeq: 1)
            }
            return Self.syncOutcome(
                clearGeneration: clearGeneration, acks: acks, nextCursor: 1, hasMore: false
            )
        }
        await h.controller.start()
        try await waitUntil { h.controller.status == .synced }

        h.clock.advance(5)
        h.controller.collector.handle(snapshot(.audibleBegan, isAudible: true, clock: h.clock))
        h.clock.advance(8)
        h.auth.setCurrentUID(nil)
        #expect(h.controller.collector.ownerScope == "")
        try await waitUntil {
            let rowsA = try await h.repository.listFinalized(ownerScope: "uid-A")
            return rowsA.count == 1
        }
        let rowA = try #require(try await h.repository.listFinalized(ownerScope: "uid-A").first)
        #expect(rowA.audibleSeconds == 8)

        let anonymousID = UUID()
        try await h.repository.insertOrReplace(
            makeRow(ownerScope: "", state: .finalized, generation: 0, id: anonymousID)
        )

        h.auth.setCurrentUID("uid-B")
        try await waitUntil {
            let claimed = try await h.repository.fetch(
                ownerScope: "uid-B", id: anonymousID.uuidString.lowercased()
            )
            return claimed?.syncedAtMs != nil && h.controller.status == .synced
        }
        let claimed = try #require(try await h.repository.fetch(
            ownerScope: "uid-B", id: anonymousID.uuidString.lowercased()
        ))
        #expect(claimed.ownerScope == "uid-B")
        #expect(claimed.clearGeneration == 3)
        #expect(try await h.repository.fetch(
            ownerScope: "", id: anonymousID.uuidString.lowercased()
        ) == nil)
        let untouchedA = try #require(try await h.repository.fetch(
            ownerScope: "uid-A", id: rowA.id
        ))
        #expect(untouchedA.syncedAtMs == nil, "A's finalized draft is not uploaded under B")
        #expect(try await h.repository.clearGeneration(ownerScope: "uid-B") == 3)

        let bRecords = WireProtocol.records().filter { $0.token == "token-uid-B" }
        #expect(bRecords.count == 2, "bootstrap + one upload")
        let bootstrap = try #require(Self.requestBody(bRecords[0]))
        #expect(bootstrap.expectedClearGeneration == nil)
        #expect(bootstrap.sessions?.isEmpty ?? true)
        let upload = try #require(Self.requestBody(bRecords[1]))
        #expect(upload.expectedClearGeneration == 3)
        #expect(upload.sessions?.map(\.id) == [anonymousID.uuidString.lowercased()])
        #expect(!WireProtocol.records().contains {
            $0.body.range(of: Data(rowA.id.utf8)) != nil
        })
    }

    // MARK: - Toggle

    @Test("Listening Statistics OFF finalizes active draft and pauses uploads; ON resumes collection and drains")
    func toggleOffPausesAndOnDrains() async throws {
        let h = try await makeHarness()
        defer { cleanUp(h); h.auth.setCurrentUID(nil) }
        WireProtocol.reset { record in
            let body = Self.requestBody(record)
            let sessions = body?.sessions ?? []
            let acks = sessions.map {
                ListeningSessionSyncAck(id: $0.id, status: .inserted, serverSeq: 1)
            }
            return Self.syncOutcome(clearGeneration: 1, acks: acks, nextCursor: 1, hasMore: false)
        }
        await h.controller.start()
        try await waitUntil { h.controller.status == .synced }
        let baselineRequests = WireProtocol.count()

        h.clock.advance(2)
        h.controller.collector.handle(snapshot(.audibleBegan, isAudible: true, clock: h.clock))
        h.clock.advance(7)
        await h.controller.setStatisticsEnabled(false)
        #expect(h.controller.status == .paused)
        let offRows = try await h.repository.listFinalized(ownerScope: "uid-A")
        #expect(offRows.count == 1)
        #expect(offRows.first?.audibleSeconds == 7)
        #expect(offRows.first?.syncedAtMs == nil)
        #expect(try await h.repository.isStatisticsEnabled() == false)

        // No uploads happen while OFF, and new snapshots are ignored.
        h.controller.collector.handle(snapshot(.audibleBegan, isAudible: true, clock: h.clock))
        h.clock.advance(5)
        h.controller.collector.handle(snapshot(.paused, isAudible: false, clock: h.clock))
        try await Task.sleep(for: .milliseconds(120))
        #expect(WireProtocol.count() == baselineRequests, "no network requests while paused")
        #expect(try await h.repository.listFinalized(ownerScope: "uid-A").count == 1)

        // Re-enable drains the pending finalized row.
        await h.controller.setStatisticsEnabled(true)
        try await waitUntil {
            let rows = try await h.repository.listFinalized(ownerScope: "uid-A")
            return rows.first?.syncedAtMs != nil && h.controller.status == .synced
        }
        #expect(try await h.repository.isStatisticsEnabled())
        let uploadRecords = WireProtocol.records().filter { record in
            (Self.requestBody(record)?.sessions?.isEmpty == false)
        }
        #expect(uploadRecords.count == 1)
        #expect(Self.requestBody(uploadRecords[0])?.expectedClearGeneration == 1)
    }

    // MARK: - Account deletion

    @Test("Account deletion purges listening rows, pending clear, cursor and generation metadata alongside Moments")
    func accountDeletionPurgesListeningData() async throws {
        let h = try await makeHarness(uid: "uid-A")
        defer { cleanUp(h); h.auth.setCurrentUID(nil) }
        WireProtocol.reset { record in
            if record.method == "DELETE", record.url.path == "/api/v2/me" {
                return .response(body: Data(#"{"deleted":true,"cleanup_status":"completed"}"#.utf8))
            }
            return Self.syncOutcome(clearGeneration: 1)
        }
        let momentsDirectory = h.directory.appendingPathComponent("Moments", isDirectory: true)
        let momentsSync = MomentsSyncController(
            database: h.database, api: h.api, auth: h.auth,
            momentsDirectory: momentsDirectory,
            debounceDelay: .milliseconds(30), retryDelay: .milliseconds(30)
        )
        let listeningSync = ListeningSyncController(
            database: h.database, api: h.api, auth: h.auth,
            configuration: .init(
                checkpointInterval: 30,
                calendar: { var c = Calendar(identifier: .gregorian); c.timeZone = TimeZone(secondsFromGMT: 0)!; return c }(),
                timeZone: TimeZone(secondsFromGMT: 0)!
            ),
            now: { h.clock.wall },
            nowMonotonic: { h.clock.monotonic },
            debounceDelay: .milliseconds(30),
            retryDelay: .milliseconds(30)
        )
        let context = makeContext(
            database: h.database, api: h.api, auth: h.auth,
            momentsSync: momentsSync, listeningSync: listeningSync, directory: h.directory
        )
        let aFinal = UUID()
        let aDraft = UUID()
        let bFinal = UUID()
        try await h.repository.insertOrReplace(
            makeRow(ownerScope: "uid-A", state: .finalized, generation: 4, id: aFinal)
        )
        try await h.repository.insertOrReplace(
            makeRow(ownerScope: "uid-A", state: .draft, generation: 4, id: aDraft)
        )
        try await h.repository.insertOrReplace(
            makeRow(ownerScope: "uid-B", state: .finalized, generation: 2, id: bFinal)
        )
        try await h.repository.setCursor(9, ownerScope: "uid-A")
        try await h.repository.setClearGeneration(4, ownerScope: "uid-A")
        try await h.repository.markGenerationBootstrapped(ownerScope: "uid-A", generation: 4)
        try await h.repository.setSyncStateValue("3", forKey: "listening_clear_epoch:uid-A")
        _ = try await h.repository.beginPendingClear(
            ownerScope: "uid-A", idempotencyKey: UUID().uuidString.lowercased()
        )
        try await h.database.momentRepository().add(
            Moment(
                enclosureURL: "https://example.test/a.mp3", episodeTitle: "Ep",
                showTitle: "Show", startMilliseconds: 1_000, endMilliseconds: 2_000,
                text: "moment"
            ),
            ownerScope: "uid-A"
        )

        let outcome = await AccountDeletionFlow.deleteAccount(
            context: context,
            capturedUID: "uid-A",
            capturedGeneration: h.auth.authGeneration
        )
        #expect(outcome == .deleted)
        #expect(try await h.repository.count(ownerScope: "uid-A") == 0)
        #expect(try await h.repository.fetch(
            ownerScope: "uid-A", id: aFinal.uuidString.lowercased()
        ) == nil)
        #expect(try await h.repository.fetch(
            ownerScope: "uid-A", id: aDraft.uuidString.lowercased()
        ) == nil)
        #expect(try await h.repository.fetch(
            ownerScope: "uid-B", id: bFinal.uuidString.lowercased()
        ) != nil, "other account's rows survive")
        #expect(try await h.repository.pendingClear() == nil)
        for key in [
            "listening_cursor:uid-A",
            "listening_clear_generation:uid-A",
            "listening_bootstrapped:uid-A",
            "listening_clear_epoch:uid-A",
        ] {
            #expect(try await h.database.momentRepository().syncStateValue(forKey: key) == nil,
                    "\(key) purged")
        }
        #expect(try await h.database.momentRepository().listActive(ownerScope: "uid-A").isEmpty)
        #expect(h.auth.currentUID == nil)
        #expect(!WireProtocol.records().contains {
            $0.url.path == "/api/v2/listening/data"
        }, "account deletion purges listening locally; no separate clear request")
        _ = context
    }

    @Test("Pending confirmed deletion recovery purges listening rows for that captured account via the Moments cleanup hook")
    func pendingDeletionRecoveryPurgesListening() async throws {
        let h = try await makeHarness(uid: "uid-A")
        defer { cleanUp(h); h.auth.setCurrentUID(nil) }
        WireProtocol.reset { _ in Self.syncOutcome(clearGeneration: 1) }
        let momentsDirectory = h.directory.appendingPathComponent("Moments", isDirectory: true)
        let momentsSync = MomentsSyncController(
            database: h.database, api: h.api, auth: h.auth,
            momentsDirectory: momentsDirectory,
            debounceDelay: .milliseconds(30), retryDelay: .milliseconds(30)
        )
        let listeningSync = ListeningSyncController(
            database: h.database, api: h.api, auth: h.auth,
            now: { h.clock.wall }, nowMonotonic: { h.clock.monotonic }
        )
        momentsSync.onConfirmedAccountDeletion = { uid in
            try await listeningSync.purgeForConfirmedAccountDeletion(uid: uid)
        }
        let uID = UUID()
        try await h.repository.insertOrReplace(
            makeRow(ownerScope: "uid-A", state: .finalized, generation: 2, id: uID)
        )
        try await h.repository.setCursor(4, ownerScope: "uid-A")
        try await h.database.momentRepository().add(
            Moment(
                enclosureURL: "https://example.test/r.mp3", episodeTitle: "Ep",
                showTitle: "Show", startMilliseconds: 0, endMilliseconds: 100,
                text: "recover"
            ),
            ownerScope: "uid-A"
        )
        try await h.database.momentRepository().setAccountDeletionPhase(
            .confirmedPurging, for: "uid-A"
        )
        try await momentsSync.reconcilePendingAccountDeletions()
        #expect(try await h.repository.count(ownerScope: "uid-A") == 0)
        #expect(try await h.repository.cursor(ownerScope: "uid-A") == 0)
        #expect(try await h.database.momentRepository().listActive(ownerScope: "uid-A").isEmpty)
        #expect(try await h.database.momentRepository().accountDeletionPhase(for: "uid-A") == nil)
    }

    // MARK: - Review round 3 regression

    @Test("Signed-out foreground recovery after a transient pending-clear read error resumes collection with zero network")
    func signedOutForegroundRecoversAfterTransientReadError() async throws {
        let h = try await makeHarness(uid: nil, retryDelay: .seconds(5))
        defer { cleanUp(h); h.auth.setCurrentUID(nil) }
        WireProtocol.reset { _ in Self.syncOutcome(clearGeneration: 0) }
        await h.controller.start()
        try await waitUntil { h.controller.status == .signedOut }

        // Force pendingClear reads to throw (missing value column).
        try await h.database.queue.write { db in
            try db.execute(sql: "ALTER TABLE syncState RENAME TO syncState_backup")
            try db.execute(sql: "CREATE TABLE syncState (key TEXT PRIMARY KEY)")
        }
        h.controller.applicationDidBecomeActive()
        try await waitUntil {
            h.controller.status == .error && h.controller.collector.isFrozen
        }

        // Storage recovers; foreground must clear the gate and resume.
        try await h.database.queue.write { db in
            try db.execute(sql: "DROP TABLE syncState")
            try db.execute(sql: "ALTER TABLE syncState_backup RENAME TO syncState")
        }
        h.controller.applicationDidBecomeActive()
        try await waitUntil {
            h.controller.status == .signedOut && !h.controller.collector.isFrozen
        }

        h.clock.advance(2)
        h.controller.collector.handle(snapshot(.audibleBegan, isAudible: true, clock: h.clock))
        h.clock.advance(8)
        h.controller.collector.handle(
            snapshot(.paused, isAudible: false, clock: h.clock, positionMs: 8_000)
        )
        await h.controller.collector.flush()
        let rows = try await h.repository.listFinalized(ownerScope: "")
        #expect(rows.count == 1)
        #expect(rows.first?.audibleSeconds == 8)
        #expect(WireProtocol.records().isEmpty, "signed-out recovery stays local")
    }

    // MARK: - Review round 2 regressions

    @Test("Offline cold launch binds the collector to the persisted scope generation before writes")
    func offlineColdLaunchBindsPersistedGeneration() async throws {
        let h = try await makeHarness(retryDelay: .seconds(5))
        defer { cleanUp(h); h.auth.setCurrentUID(nil) }
        try await h.repository.markGenerationBootstrapped(ownerScope: "uid-A", generation: 2)
        try await h.repository.setCursor(5, ownerScope: "uid-A")
        WireProtocol.reset { _ in .failure(.notConnectedToInternet) }
        await h.controller.start()
        try await waitUntil { h.controller.status == .offline }
        #expect(h.controller.collector.currentClearGeneration == 2)
        #expect(h.controller.collector.hasBoundScopeGeneration)

        h.clock.advance(2)
        h.controller.collector.handle(snapshot(.audibleBegan, isAudible: true, clock: h.clock))
        h.clock.advance(8)
        h.controller.collector.handle(
            snapshot(.paused, isAudible: false, clock: h.clock, positionMs: 8_000)
        )
        await h.controller.collector.flush()
        let rows = try await h.repository.listFinalized(ownerScope: "uid-A")
        #expect(rows.count == 1)
        #expect(rows.first?.clearGeneration == 2)
        #expect(rows.first?.audibleSeconds == 8)
    }

    @Test("Higher-to-lower UID switch binds A gen 5 → B gen 1; resetting B to 2 wipes only B")
    func higherToLowerUIDSwitchBindsNewScopeGeneration() async throws {
        let h = try await makeHarness(debounceDelay: .seconds(5), retryDelay: .seconds(5))
        defer { cleanUp(h); h.auth.setCurrentUID(nil) }
        try await h.repository.markGenerationBootstrapped(ownerScope: "uid-A", generation: 5)
        let aRowID = UUID()
        try await h.repository.insertOrReplace(
            makeRow(ownerScope: "uid-A", generation: 5, id: aRowID)
        )
        try await h.repository.markGenerationBootstrapped(ownerScope: "uid-B", generation: 1)

        let resetB = LockedBox(false)
        let serverGenB = LockedBox(1)
        WireProtocol.reset { record in
            let body = Self.requestBody(record)
            let sessions = body?.sessions ?? []
            let token = record.token ?? ""
            if token == "token-uid-B" {
                if resetB.get(), body?.expectedClearGeneration == 1 {
                    resetB.set(false)
                    serverGenB.set(2)
                    return Self.syncOutcome(
                        resetRequired: true, clearGeneration: 2,
                        nextCursor: 0, hasMore: true, sessions: []
                    )
                }
                let gen = serverGenB.get()
                let acks = sessions.map {
                    ListeningSessionSyncAck(id: $0.id, status: .inserted, serverSeq: 1)
                }
                return Self.syncOutcome(
                    clearGeneration: gen, acks: acks, nextCursor: 1, hasMore: false
                )
            }
            let acks = sessions.map {
                ListeningSessionSyncAck(id: $0.id, status: .inserted, serverSeq: 1)
            }
            return Self.syncOutcome(
                clearGeneration: 5, acks: acks, nextCursor: 1, hasMore: false
            )
        }
        await h.controller.start()
        try await waitUntil {
            h.controller.status == .synced
                && h.controller.collector.currentClearGeneration == 5
        }

        h.auth.setCurrentUID("uid-B")
        try await waitUntil {
            h.controller.status == .synced
                && h.controller.collector.ownerScope == "uid-B"
        }
        #expect(h.controller.collector.currentClearGeneration == 1)
        #expect(h.controller.collector.hasBoundScopeGeneration)

        h.clock.advance(2)
        h.controller.collector.handle(snapshot(.audibleBegan, isAudible: true, clock: h.clock))
        h.clock.advance(7)
        h.controller.collector.handle(
            snapshot(.paused, isAudible: false, clock: h.clock, positionMs: 7_000)
        )
        await h.controller.collector.flush()
        let bBefore = try await h.repository.listFinalized(ownerScope: "uid-B")
        #expect(bBefore.count == 1)
        #expect(bBefore.first?.clearGeneration == 1, "B must not inherit A's gen 5")

        resetB.set(true)
        h.controller.requestSync()
        try await waitUntil {
            let gen = try await h.repository.clearGeneration(ownerScope: "uid-B")
            return !resetB.get() && gen == 2 && h.controller.status == .synced
        }
        #expect(h.controller.collector.currentClearGeneration == 2)
        #expect(try await h.repository.count(ownerScope: "uid-B") == 0)
        let aRow = try #require(try await h.repository.fetch(
            ownerScope: "uid-A", id: aRowID.uuidString.lowercased()
        ))
        #expect(aRow.clearGeneration == 5)
    }

    @Test("Sign-in resolves an interrupted anonymous clear intent before claiming anonymous rows")
    func signInResolvesInterruptedAnonymousClear() async throws {
        let h = try await makeHarness(
            uid: nil, debounceDelay: .seconds(5), retryDelay: .seconds(5)
        )
        defer { cleanUp(h); h.auth.setCurrentUID(nil) }
        await h.controller.start()
        try await waitUntil { h.controller.status == .signedOut }
        let anonymousID = UUID()
        try await h.repository.insertOrReplace(
            makeRow(ownerScope: "", generation: 0, id: anonymousID)
        )
        _ = try await h.repository.beginPendingClear(
            ownerScope: "", idempotencyKey: UUID().uuidString.lowercased()
        )
        // The claim transaction itself refuses to move rows while an
        // anonymous clear intent is outstanding.
        #expect(try await h.repository.claimAnonymousFinalized(
            ownerScope: "uid-A", clearGeneration: 1, isValid: nil
        ) == 0)
        #expect(try await h.repository.fetch(
            ownerScope: "", id: anonymousID.uuidString.lowercased()
        ) != nil)

        WireProtocol.reset { record in
            let body = Self.requestBody(record)
            let sessions = body?.sessions ?? []
            let acks = sessions.map {
                ListeningSessionSyncAck(id: $0.id, status: .inserted, serverSeq: 1)
            }
            return Self.syncOutcome(
                clearGeneration: 1, acks: acks, nextCursor: 1, hasMore: false
            )
        }
        h.auth.setCurrentUID("uid-A")
        try await waitUntil {
            h.controller.status == .synced
                && h.controller.collector.ownerScope == "uid-A"
        }
        #expect(try await h.repository.pendingClear(ownerScope: "") == nil)
        #expect(try await h.repository.fetch(
            ownerScope: "", id: anonymousID.uuidString.lowercased()
        ) == nil)
        #expect(try await h.repository.count(ownerScope: "uid-A") == 0)
        let bodies = WireProtocol.records().compactMap { Self.requestBody($0) }
        #expect(bodies.allSatisfy { body in
            (body.sessions ?? []).allSatisfy { $0.id != anonymousID.uuidString.lowercased() }
        })
    }

    @Test("Pending-clear DB read failure gates collection/sync and manual clear never reports false success")
    func pendingClearReadFailureGatesAndFailsClosed() async throws {
        let h = try await makeHarness(retryDelay: .seconds(5))
        defer { cleanUp(h); h.auth.setCurrentUID(nil) }
        WireProtocol.reset { record in
            let body = Self.requestBody(record)
            let sessions = body?.sessions ?? []
            let acks = sessions.map {
                ListeningSessionSyncAck(id: $0.id, status: .inserted, serverSeq: 1)
            }
            return Self.syncOutcome(
                clearGeneration: 1, acks: acks, nextCursor: 1, hasMore: false
            )
        }
        await h.controller.start()
        try await waitUntil { h.controller.status == .synced }
        _ = try await h.repository.beginPendingClear(
            ownerScope: "", idempotencyKey: UUID().uuidString.lowercased()
        )
        let baselineRequests = WireProtocol.count()
        try await h.database.queue.write { db in
            try db.execute(sql: "ALTER TABLE syncState RENAME TO syncState_backup")
            // Missing value column makes pending-intent SELECT/read throw.
            try db.execute(sql: "CREATE TABLE syncState (key TEXT PRIMARY KEY)")
        }

        h.controller.requestSync()
        try await waitUntil {
            h.controller.status == .error && h.controller.collector.isFrozen
        }
        try await Task.sleep(for: .milliseconds(80))
        #expect(WireProtocol.count() == baselineRequests, "no sync while pending state is unreadable")

        // Collection is gated too: audible snapshots cannot write/finalize.
        h.clock.advance(2)
        h.controller.collector.handle(snapshot(.audibleBegan, isAudible: true, clock: h.clock))
        h.clock.advance(7)
        h.controller.collector.handle(
            snapshot(.paused, isAudible: false, clock: h.clock, positionMs: 7_000)
        )
        await h.controller.collector.flush()
        #expect(h.controller.collector.isFrozen)

        let manual = await h.controller.clearListeningData()
        #expect(manual == false)
        #expect(h.controller.status == .error)

        try await h.database.queue.write { db in
            try db.execute(sql: "DROP TABLE syncState")
            try db.execute(sql: "ALTER TABLE syncState_backup RENAME TO syncState")
        }
        #expect(try await h.repository.pendingClear(ownerScope: "") != nil)
    }

    // MARK: - Review regressions

    @Test("Concurrent clear triggers are serialized; a duplicate receipt cannot purge sessions recorded after the winning clear")
    func concurrentClearReceiptsPreserveNewSessions() async throws {
        let h = try await makeHarness(retryDelay: .seconds(5))
        defer { cleanUp(h); h.auth.setCurrentUID(nil) }
        let serverGeneration = LockedBox(1)
        let deleteCalls = LockedBox(0)
        let deleteKeys = LockedBox<[String]>([])
        let releaseFirst = DispatchSemaphore(value: 0)
        let firstGateHeld = LockedBox(false)

        WireProtocol.reset { record in
            if record.method == "DELETE", record.url.path == "/api/v2/listening/data" {
                let key = record.headers["Idempotency-Key"] ?? ""
                deleteKeys.update { $0 + [key] }
                let call = deleteCalls.get()
                deleteCalls.set(call + 1)
                serverGeneration.set(5)
                let outcome = WireProtocol.Outcome.response(
                    body: Data(#"{"deleted":true,"clear_generation":5,"deleted_count":1}"#.utf8)
                )
                if call == 0 {
                    firstGateHeld.set(true)
                    return outcome.gated(releaseFirst)
                }
                return outcome
            }
            let body = Self.requestBody(record)
            let sessions = body?.sessions ?? []
            let gen = serverGeneration.get()
            let acks = sessions.map {
                ListeningSessionSyncAck(id: $0.id, status: .inserted, serverSeq: 1)
            }
            return Self.syncOutcome(
                clearGeneration: gen, acks: acks, nextCursor: 1, hasMore: false
            )
        }
        await h.controller.start()
        try await waitUntil { h.controller.status == .synced }
        try await h.repository.insertOrReplace(
            makeRow(ownerScope: "uid-A", generation: 1)
        )

        let firstClear = Task { await h.controller.clearListeningData() }
        try await waitUntil { deleteCalls.get() == 1 && firstGateHeld.get() }
        // Trigger concurrent foreground reconciliation and a manual retry.
        h.controller.applicationDidBecomeActive()
        let secondClear = Task { await h.controller.clearListeningData() }
        try await Task.sleep(for: .milliseconds(120))
        #expect(deleteCalls.get() == 1, "no second DELETE can race the gated clear")

        releaseFirst.signal()
        let firstResult = await firstClear.value
        let secondResult = await secondClear.value
        #expect(firstResult)
        #expect(secondResult)
        #expect(deleteCalls.get() == 1)
        #expect(try await h.repository.pendingClear(ownerScope: "uid-A") == nil)
        #expect(try await h.repository.count(ownerScope: "uid-A") == 0)
        try await waitUntil { h.controller.status == .synced && !h.controller.collector.isFrozen }

        // Record a fresh session after the winning confirmation.
        h.clock.advance(10)
        h.controller.collector.handle(snapshot(.audibleBegan, isAudible: true, clock: h.clock))
        h.clock.advance(8)
        h.controller.collector.handle(
            snapshot(.paused, isAudible: false, clock: h.clock, positionMs: 8_000)
        )
        await h.controller.collector.flush()
        let fresh = try await h.repository.listFinalized(ownerScope: "uid-A")
        #expect(fresh.count == 1)
        #expect(fresh.first?.clearGeneration == 5)
        #expect(fresh.first?.audibleSeconds == 8)

        // A late duplicate confirmation for the same key is rejected by the
        // fenced transaction and preserves the post-clear session.
        let winningKey = try #require(deleteKeys.get().first)
        let duplicate = try await h.repository.commitConfirmedClear(
            ownerScope: "uid-A",
            idempotencyKey: winningKey,
            newClearGeneration: 5,
            cursor: 0,
            isValid: { true }
        )
        #expect(duplicate == nil)
        #expect(try await h.repository.count(ownerScope: "uid-A") == 1)
    }

    @Test("Pending clear intents are per-scope across A timeout, sign-out, signed-out/B clears, and returning A")
    func perScopePendingClearIntentsSurviveOtherScopes() async throws {
        let h = try await makeHarness(retryDelay: .seconds(5))
        defer { cleanUp(h); h.auth.setCurrentUID(nil) }
        let serverGenerationA = LockedBox(1)
        let aDeleteCalls = LockedBox(0)
        let aDeleteKeys = LockedBox<[String]>([])

        WireProtocol.reset { record in
            if record.method == "DELETE", record.url.path == "/api/v2/listening/data" {
                let key = record.headers["Idempotency-Key"] ?? ""
                if record.token == "token-uid-A" {
                    aDeleteKeys.update { $0 + [key] }
                    let call = aDeleteCalls.get()
                    aDeleteCalls.set(call + 1)
                    if call < 2 {
                        return .failure(.timedOut)
                    }
                    serverGenerationA.set(7)
                    return .response(
                        body: Data(#"{"deleted":true,"clear_generation":7,"deleted_count":1}"#.utf8)
                    )
                }
                return .response(
                    body: Data(#"{"deleted":true,"clear_generation":2,"deleted_count":0}"#.utf8)
                )
            }
            let body = Self.requestBody(record)
            let sessions = body?.sessions ?? []
            let gen = record.token == "token-uid-A" ? serverGenerationA.get() : 2
            let acks = sessions.map {
                ListeningSessionSyncAck(id: $0.id, status: .inserted, serverSeq: 1)
            }
            return Self.syncOutcome(
                clearGeneration: gen, acks: acks, nextCursor: 1, hasMore: false
            )
        }
        await h.controller.start()
        try await waitUntil { h.controller.status == .synced }

        try await h.repository.insertOrReplace(
            makeRow(ownerScope: "uid-A", generation: 1)
        )
        let aFirst = await h.controller.clearListeningData()
        #expect(aFirst == false)
        let pendingA = try #require(try await h.repository.pendingClear(ownerScope: "uid-A"))
        let keyA = pendingA.idempotencyKey
        #expect(aDeleteCalls.get() == 2)
        #expect(try await h.repository.pendingClear(ownerScope: "") == nil)

        // Sign out, then clear signed-out local data (zero network).
        h.auth.setCurrentUID(nil)
        try await waitUntil {
            h.controller.status == .signedOut && h.controller.collector.ownerScope == ""
        }
        let recordsBeforeSignedOutClear = WireProtocol.count()
        let signedOutClear = await h.controller.clearListeningData()
        #expect(signedOutClear)
        #expect(WireProtocol.count() == recordsBeforeSignedOutClear, "signed-out clear stays local")
        #expect(try await h.repository.pendingClear(ownerScope: "") == nil)
        #expect(try await h.repository.pendingClear(ownerScope: "uid-A")?.idempotencyKey == keyA)

        // Sign in as B and clear B; A's intent and key remain untouched.
        h.auth.setCurrentUID("uid-B")
        try await waitUntil {
            h.controller.status == .synced && h.controller.collector.ownerScope == "uid-B"
        }
        let bClear = await h.controller.clearListeningData()
        #expect(bClear)
        #expect(try await h.repository.pendingClear(ownerScope: "uid-B") == nil)
        #expect(try await h.repository.pendingClear(ownerScope: "uid-A")?.idempotencyKey == keyA)

        // Sign back in as A: the preserved intent reconciles with the same
        // idempotency key before any new sync.
        h.auth.setCurrentUID("uid-A")
        try await waitUntil {
            let pending = try await h.repository.pendingClear(ownerScope: "uid-A")
            let generation = try await h.repository.clearGeneration(ownerScope: "uid-A")
            return pending == nil && generation == 7 && h.controller.status == .synced
        }
        #expect(aDeleteCalls.get() == 3)
        #expect(aDeleteKeys.get() == [keyA, keyA, keyA])
        #expect(try await h.repository.count(ownerScope: "uid-A") == 0)
    }

    @Test("reset_required drains/fences active collector state and rejects stale-generation writes")
    func resetRequiredFencesActiveCollector() async throws {
        let h = try await makeHarness()
        defer { cleanUp(h); h.auth.setCurrentUID(nil) }
        let shouldReset = LockedBox(false)
        let resetSent = LockedBox(false)
        let serverGeneration = LockedBox(1)
        WireProtocol.reset { record in
            if shouldReset.get(), !resetSent.get() {
                resetSent.set(true)
                serverGeneration.set(2)
                return Self.syncOutcome(
                    resetRequired: true, clearGeneration: 2,
                    serverTimeMs: 1_770_000_300_000, acks: [],
                    nextCursor: 0, hasMore: true, sessions: []
                )
            }
            let body = Self.requestBody(record)
            let sessions = body?.sessions ?? []
            let gen = serverGeneration.get()
            let acks = sessions.map {
                ListeningSessionSyncAck(id: $0.id, status: .inserted, serverSeq: 1)
            }
            return Self.syncOutcome(
                clearGeneration: gen, acks: acks, nextCursor: 1, hasMore: false
            )
        }
        await h.controller.start()
        try await waitUntil { h.controller.status == .synced }

        // Active audible interval with a persisted pre-clear draft checkpoint.
        h.clock.advance(5)
        h.controller.collector.handle(snapshot(.audibleBegan, isAudible: true, clock: h.clock))
        h.clock.advance(31)
        await h.controller.collector.checkpointNow()
        let staleDraft = try #require(try await h.repository.activeDraft(ownerScope: "uid-A"))
        #expect(staleDraft.clearGeneration == 1)

        shouldReset.set(true)
        h.controller.requestSync()
        let resetWallMs = Int64(h.clock.wall.timeIntervalSince1970 * 1_000)
        try await waitUntil {
            let gen = try await h.repository.clearGeneration(ownerScope: "uid-A")
            return resetSent.get() && gen == 2 && h.controller.status == .synced
                && !h.controller.collector.isFrozen
        }
        #expect(try await h.repository.activeDraft(ownerScope: "uid-A") == nil)
        #expect(try await h.repository.count(ownerScope: "uid-A") == 0)
        #expect(h.controller.collector.currentClearGeneration == 2)

        // Post-reset audio starts cleanly at reset time and is the only row.
        h.clock.advance(6)
        h.controller.collector.handle(
            snapshot(.paused, isAudible: false, clock: h.clock, positionMs: 37_000)
        )
        await h.controller.collector.flush()
        let rows = try await h.repository.listFinalized(ownerScope: "uid-A")
        #expect(rows.count == 1)
        let row = try #require(rows.first)
        #expect(row.clearGeneration == 2)
        #expect(row.audibleSeconds == 6)
        #expect(row.startedAtMs >= resetWallMs)

        // Repository fence rejects stale-generation writes.
        let staleRow = makeRow(ownerScope: "uid-A", generation: 1)
        await #expect(throws: ListeningSessionRepositoryError.staleClearGeneration) {
            try await h.repository.insertOrReplace(staleRow)
        }
        #expect(try await h.repository.count(ownerScope: "uid-A") == 1)
    }

    @Test("Returning UID refreshes clear_generation before claiming anonymous rows; reset cannot wipe them")
    func returningUIDRefreshesBeforeClaim() async throws {
        let h = try await makeHarness()
        defer { cleanUp(h); h.auth.setCurrentUID(nil) }
        try await h.repository.markGenerationBootstrapped(ownerScope: "uid-A", generation: 1)
        try await h.repository.setCursor(3, ownerScope: "uid-A")
        let oldAID = UUID()
        try await h.repository.insertOrReplace(
            makeRow(ownerScope: "uid-A", generation: 1, id: oldAID)
        )
        let anonymousID = UUID()
        try await h.repository.insertOrReplace(
            makeRow(ownerScope: "", generation: 0, id: anonymousID)
        )

        WireProtocol.reset { record in
            let body = Self.requestBody(record)
            let sessions = body?.sessions ?? []
            if body?.expectedClearGeneration == 1, (body?.sessions?.isEmpty ?? true) {
                return Self.syncOutcome(
                    resetRequired: true, clearGeneration: 2,
                    nextCursor: 0, hasMore: true, sessions: []
                )
            }
            let acks = sessions.map {
                ListeningSessionSyncAck(id: $0.id, status: .inserted, serverSeq: 1)
            }
            return Self.syncOutcome(
                clearGeneration: 2, acks: acks, nextCursor: 1, hasMore: false
            )
        }
        await h.controller.start()
        try await waitUntil {
            let anonymous = try await h.repository.fetch(
                ownerScope: "", id: anonymousID.uuidString.lowercased()
            )
            let claimed = try await h.repository.fetch(
                ownerScope: "uid-A", id: anonymousID.uuidString.lowercased()
            )
            return anonymous == nil && claimed?.syncedAtMs != nil
                && h.controller.status == .synced
        }
        let claimed = try #require(try await h.repository.fetch(
            ownerScope: "uid-A", id: anonymousID.uuidString.lowercased()
        ))
        #expect(claimed.clearGeneration == 2)
        #expect(try await h.repository.fetch(
            ownerScope: "uid-A", id: oldAID.uuidString.lowercased()
        ) == nil, "older generation A rows are reset-wiped")

        let bodies = WireProtocol.records().compactMap { Self.requestBody($0) }
        let refresh = try #require(bodies.first)
        #expect(refresh.expectedClearGeneration == 1)
        #expect(refresh.sessions?.isEmpty ?? true)
        let uploadIndex = try #require(bodies.firstIndex { !($0.sessions ?? []).isEmpty })
        #expect(uploadIndex > 0)
        let upload = bodies[uploadIndex]
        #expect(upload.expectedClearGeneration == 2)
        #expect(upload.sessions?.map(\.id) == [anonymousID.uuidString.lowercased()])
    }

    @Test("Debounce after a failed bootstrap runs preparation instead of uploading directly")
    func debounceAfterFailedBootstrapDoesNotBypassPreparation() async throws {
        let h = try await makeHarness(
            debounceDelay: .milliseconds(20), retryDelay: .seconds(5)
        )
        defer { cleanUp(h); h.auth.setCurrentUID(nil) }
        let bootstrapFailures = LockedBox(0)
        WireProtocol.reset { record in
            let body = Self.requestBody(record)
            let sessions = body?.sessions ?? []
            if sessions.isEmpty, bootstrapFailures.get() < 2 {
                bootstrapFailures.update { $0 + 1 }
                return .failure(.notConnectedToInternet)
            }
            let acks = sessions.map {
                ListeningSessionSyncAck(id: $0.id, status: .inserted, serverSeq: 1)
            }
            return Self.syncOutcome(
                clearGeneration: 1, acks: acks, nextCursor: 1, hasMore: false
            )
        }
        await h.controller.start()
        try await waitUntil { h.controller.status == .offline }
        let failedRecordCount = WireProtocol.count()
        #expect(failedRecordCount >= 1)
        #expect(try await h.repository.isGenerationBootstrapped(ownerScope: "uid-A") == false)

        h.clock.advance(2)
        h.controller.collector.handle(snapshot(.audibleBegan, isAudible: true, clock: h.clock))
        h.clock.advance(7)
        h.controller.collector.handle(
            snapshot(.paused, isAudible: false, clock: h.clock, positionMs: 7_000)
        )
        await h.controller.collector.flush()
        try await waitUntil {
            let rows = try await h.repository.listFinalized(ownerScope: "uid-A")
            return rows.count == 1 && rows.first?.syncedAtMs != nil
                && h.controller.status == .synced
        }
        let bodies = WireProtocol.records().dropFirst(failedRecordCount).compactMap {
            Self.requestBody($0)
        }
        #expect(bodies.count >= 2)
        let firstSuccess = try #require(bodies.first)
        #expect(firstSuccess.expectedClearGeneration == nil, "bootstrap runs first")
        #expect(firstSuccess.sessions?.isEmpty ?? true)
        let upload = try #require(bodies.first { !($0.sessions ?? []).isEmpty })
        #expect(upload.expectedClearGeneration == 1)
        #expect(try await h.repository.isGenerationBootstrapped(ownerScope: "uid-A"))
    }

    @Test("Same-scope foreground preparation preserves an active 4s + 4s listen across an hour boundary")
    func sameScopeForegroundPreservesActiveInterval() async throws {
        let h = try await makeHarness(
            start: startDate(2026, 3, 10, 10, minute: 59, second: 56)
        )
        defer { cleanUp(h); h.auth.setCurrentUID(nil) }
        WireProtocol.reset { record in
            let body = Self.requestBody(record)
            let sessions = body?.sessions ?? []
            let acks = sessions.map {
                ListeningSessionSyncAck(id: $0.id, status: .inserted, serverSeq: 1)
            }
            return Self.syncOutcome(
                clearGeneration: 1, acks: acks, nextCursor: 1, hasMore: false
            )
        }
        await h.controller.start()
        try await waitUntil { h.controller.status == .synced }
        let baselineRequests = WireProtocol.count()

        h.controller.collector.handle(snapshot(.audibleBegan, isAudible: true, clock: h.clock))
        h.clock.advance(4) // 11:00:00
        h.controller.applicationDidBecomeActive()
        try await waitUntil { WireProtocol.count() > baselineRequests }
        try await waitUntil { h.controller.status == .synced }
        h.clock.advance(4) // 11:00:04
        h.controller.collector.handle(
            snapshot(.paused, isAudible: false, clock: h.clock, positionMs: 8_000)
        )
        await h.controller.collector.flush()
        let rows = try await h.repository.listFinalized(ownerScope: "uid-A")
        #expect(rows.map(\.audibleSeconds) == [4, 4])
        #expect(rows.map(\.localHour) == [10, 11])
        #expect(rows.reduce(0) { $0 + $1.audibleSeconds } == 8)
    }

    @Test("Auth change cancels an in-flight bootstrap so the stale generation never commits")
    func authChangeCancelsInFlightBootstrap() async throws {
        let h = try await makeHarness()
        defer { cleanUp(h); h.auth.setCurrentUID(nil) }
        let gate = DispatchSemaphore(value: 0)
        let aArrived = DispatchSemaphore(value: 0)
        let aArrivedFlag = LockedBox(false)
        WireProtocol.reset { record in
            if record.token == "token-uid-A" {
                let body = try! JSONEncoder().encode(ListeningSessionSyncResponse(
                    resetRequired: false, clearGeneration: 1, serverTimeMs: 1,
                    acks: [], nextCursor: 1, hasMore: false, sessions: []
                ))
                if !aArrivedFlag.get() {
                    aArrivedFlag.set(true)
                    aArrived.signal()
                }
                return WireProtocol.Outcome.response(body: body).gated(gate)
            }
            return Self.syncOutcome(clearGeneration: 3, nextCursor: 1, hasMore: false)
        }
        let startTask = Task { await h.controller.start() }
        let arrived = await Task.detached {
            Self.waitForSignal(aArrived)
        }.value
        #expect(arrived)
        h.auth.setCurrentUID("uid-B")
        gate.signal()
        await startTask.value
        try await waitUntil {
            let genB = try await h.repository.clearGeneration(ownerScope: "uid-B")
            return genB == 3 && h.controller.status == .synced
        }
        let aRecords = WireProtocol.records().filter { $0.token == "token-uid-A" }
        #expect(aRecords.count == 1, "cancelled bootstrap is not retried")
        #expect(try await h.repository.isGenerationBootstrapped(ownerScope: "uid-A") == false)
        #expect(try await h.repository.clearGeneration(ownerScope: "uid-A") == 0)
    }

    @Test("Auth change cancels an in-flight clear and preserves the pending intent and local rows")
    func authChangeCancelsInFlightClear() async throws {
        let h = try await makeHarness(retryDelay: .seconds(5))
        defer { cleanUp(h); h.auth.setCurrentUID(nil) }
        let gate = DispatchSemaphore(value: 0)
        let deleteArrived = DispatchSemaphore(value: 0)
        let deleteArrivedFlag = LockedBox(false)
        WireProtocol.reset { record in
            if record.method == "DELETE", record.url.path == "/api/v2/listening/data" {
                if !deleteArrivedFlag.get() {
                    deleteArrivedFlag.set(true)
                    deleteArrived.signal()
                }
                return WireProtocol.Outcome.response(
                    body: Data(#"{"deleted":true,"clear_generation":5,"deleted_count":1}"#.utf8)
                ).gated(gate)
            }
            return Self.syncOutcome(clearGeneration: 1, nextCursor: 1, hasMore: false)
        }
        await h.controller.start()
        try await waitUntil { h.controller.status == .synced }
        let rowID = UUID()
        try await h.repository.insertOrReplace(
            makeRow(ownerScope: "uid-A", generation: 1, id: rowID)
        )
        let clearTask = Task { await h.controller.clearListeningData() }
        let arrived = await Task.detached {
            Self.waitForSignal(deleteArrived)
        }.value
        #expect(arrived)
        h.auth.setCurrentUID(nil)
        gate.signal()
        let ok = await clearTask.value
        #expect(ok == false)
        #expect(try await h.repository.pendingClear(ownerScope: "uid-A") != nil)
        #expect(try await h.repository.fetch(
            ownerScope: "uid-A", id: rowID.uuidString.lowercased()
        ) != nil)
        try await waitUntil { h.controller.status == .signedOut }
    }

    @Test("Listening Statistics opt-out persistence failure leaves state enabled and returns false")
    func statisticsOptOutPersistenceFailureReverts() async throws {
        let h = try await makeHarness()
        defer { cleanUp(h); h.auth.setCurrentUID(nil) }
        WireProtocol.reset { record in
            let body = Self.requestBody(record)
            let sessions = body?.sessions ?? []
            let acks = sessions.map {
                ListeningSessionSyncAck(id: $0.id, status: .inserted, serverSeq: 1)
            }
            return Self.syncOutcome(
                clearGeneration: 1, acks: acks, nextCursor: 1, hasMore: false
            )
        }
        await h.controller.start()
        try await waitUntil { h.controller.status == .synced }
        try await h.database.queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_stats_insert BEFORE INSERT ON syncState
                WHEN NEW.key = 'listening_statistics_enabled'
                BEGIN SELECT RAISE(ABORT, 'disk full'); END
                """)
            try db.execute(sql: """
                CREATE TRIGGER fail_stats_update BEFORE UPDATE ON syncState
                WHEN NEW.key = 'listening_statistics_enabled'
                BEGIN SELECT RAISE(ABORT, 'disk full'); END
                """)
        }
        let saved = await h.controller.setStatisticsEnabled(false)
        #expect(saved == false)
        #expect(h.controller.statisticsEnabled == true)
        #expect(try await h.repository.isStatisticsEnabled() == true)
        #expect(h.controller.collector.isEnabled == true)
        #expect(SettingsPageModel.listeningStatisticsFailure.isEmpty == false)
    }

    @Test("A finalization during the final count reads leaves status pending instead of publishing stale synced")
    func finalCountReadRacePreservesPending() async throws {
        let h = try await makeHarness(debounceDelay: .seconds(5))
        defer { cleanUp(h); h.auth.setCurrentUID(nil) }
        WireProtocol.reset { record in
            let body = Self.requestBody(record)
            let sessions = body?.sessions ?? []
            let acks = sessions.map {
                ListeningSessionSyncAck(id: $0.id, status: .inserted, serverSeq: 1)
            }
            return Self.syncOutcome(
                clearGeneration: 1, acks: acks, nextCursor: 1, hasMore: false
            )
        }
        await h.controller.start()
        try await waitUntil { h.controller.status == .synced }

        h.controller.collector.handle(
            snapshot(.audibleBegan, isAudible: true, clock: h.clock)
        )
        h.clock.advance(10)

        let fired = LockedBox(false)
        let clock = h.clock
        let collector = h.controller.collector
        h.controller.finalCountReadHookForTesting = { @MainActor in
            guard !fired.get() else { return }
            fired.set(true)
            collector.handle(
                snapshot(.paused, isAudible: false, clock: clock, positionMs: 10_000)
            )
            await collector.flush()
        }

        h.controller.requestSync()
        try await waitUntil { fired.get() }
        try await waitUntil {
            let pending = try await h.repository.pendingCount(ownerScope: "uid-A")
            return pending == 1
        }
        try await Task.sleep(for: .milliseconds(120))
        #expect(h.controller.status == .pending)
    }

    @Test("Auth switch after a reset wipe commit skips stale clear publication and preserves B state")
    func resetWipeAuthSwitchRaceDoesNotMutateNewOwner() async throws {
        let h = try await makeHarness(debounceDelay: .seconds(5))
        defer {
            cleanUp(h)
            h.auth.setCurrentUID(nil)
        }
        try await h.repository.setClearGeneration(3, ownerScope: "uid-B")

        let shouldReset = LockedBox(false)
        let resetSent = LockedBox(false)
        WireProtocol.reset { record in
            let body = Self.requestBody(record)
            let sessions = body?.sessions ?? []
            if record.token == "token-uid-A", shouldReset.get(), !resetSent.get() {
                resetSent.set(true)
                return Self.syncOutcome(
                    resetRequired: true, clearGeneration: 2,
                    serverTimeMs: 1_770_000_300_000, acks: [],
                    nextCursor: 0, hasMore: true, sessions: []
                )
            }
            let gen = record.token == "token-uid-B" ? 3 : 1
            let acks = sessions.map {
                ListeningSessionSyncAck(id: $0.id, status: .inserted, serverSeq: 1)
            }
            return Self.syncOutcome(
                clearGeneration: gen, acks: acks, nextCursor: 1, hasMore: false
            )
        }
        await h.controller.start()
        try await waitUntil { h.controller.status == .synced }

        let clearScopes = LockedBox<[String]>([])
        let observer = NotificationCenter.default.addObserver(
            forName: ListeningSessionRepository.didClearNotification,
            object: nil,
            queue: nil
        ) { note in
            let scope = note.userInfo?["ownerScope"] as? String ?? "<nil>"
            clearScopes.update { $0 + [scope] }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let hookFired = LockedBox(false)
        let bGenerationAfterBind = LockedBox(0)
        let bRevisionAfterSwitch = LockedBox(-1)
        let bDebounceAfterBind = LockedBox(false)
        let auth = h.auth
        let repository = h.repository
        let controller = h.controller
        controller.afterResetApplyHookForTesting = { @MainActor in
            guard !hookFired.get() else { return }
            auth.setCurrentUID("uid-B")
            // The synchronous auth transition already moved collector scope
            // to B; bind B's persisted generation (3) before A's continuation.
            _ = await controller.collector.bindScopeGeneration(3, for: "uid-B")
            bGenerationAfterBind.set(controller.collector.currentClearGeneration)
            bRevisionAfterSwitch.set(controller.clearRevision)
            // Schedule a B debounce task that A's stale continuation must not cancel.
            controller.collector.onFinalized?(
                self.makeRow(ownerScope: "uid-B", generation: 3)
            )
            bDebounceAfterBind.set(controller.hasPendingDebounceForTesting)
            hookFired.set(true)
        }

        shouldReset.set(true)
        controller.requestSync()
        try await waitUntil(timeout: .seconds(4)) { hookFired.get() }
        try await waitUntil(timeout: .seconds(4)) {
            let gen = try await repository.clearGeneration(ownerScope: "uid-A")
            return gen == 2
        }
        try await Task.sleep(for: .milliseconds(150))

        #expect(bGenerationAfterBind.get() == 3)
        #expect(bDebounceAfterBind.get() == true)
        #expect(controller.ownerScopeForTesting == "uid-B")
        #expect(controller.collector.ownerScope == "uid-B")
        #expect(controller.collector.currentClearGeneration == 3,
                "A's stale reset generation must not overwrite B's collector generation")
        #expect(controller.clearRevision == bRevisionAfterSwitch.get(),
                "A's stale reset must not bump B's UI clear revision")
        #expect(controller.hasPendingDebounceForTesting,
                "A's stale reset must not cancel B's debounce")
        #expect(!clearScopes.get().contains("uid-B"),
                "no clear notification may be mislabeled for B: \(clearScopes.get())")
        #expect(clearScopes.get().contains("uid-A"),
                "repository still publishes the owner-scoped A wipe: \(clearScopes.get())")
    }

    // MARK: - UIContext helper

    private func makeContext(
        database: AppDatabase,
        api: APIClient,
        auth: AuthController,
        momentsSync: MomentsSyncController,
        listeningSync: ListeningSyncController,
        directory: URL
    ) -> UIContext {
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
            database: database, api: api, paths: paths, playback: playback,
            cacheStore: cache, sleepTimer: SleepTimerController(),
            subtitles: subtitles, translations: translations,
            settingsBox: SettingsBox(settings), auth: auth,
            purchases: RevenueCatController(),
            momentsSync: momentsSync,
            listeningSync: listeningSync
        )
    }
}

@MainActor
private final class SilentEngine: PlaybackEngine {
    var events: (@MainActor (PlaybackEngineEvent) -> Void)?
    var hasItem = false
    var rate: Float = 1
    var positionMilliseconds: Int64 = 0
    var durationMilliseconds: Int64? = 60_000
    var bufferedMilliseconds: Int64 = 60_000
    func load(url: URL, initialPositionMilliseconds: Int64) {
        hasItem = true
        events?(.loadingChanged(false))
    }
    func playImmediately() { events?(.playingChanged(true)) }
    func pause() { events?(.playingChanged(false)) }
    func unload() { hasItem = false }
    func seek(toMilliseconds: Int64) { positionMilliseconds = toMilliseconds }
    func setDesiredSpeed(_ speed: Float) { rate = speed }
}

private actor SilentCache: EpisodeCaching {
    func cachedFile(for url: String) async -> URL? { nil }
    func startDownload(
        url: String,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async -> Task<URL, Error> {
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
