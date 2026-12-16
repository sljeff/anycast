import Foundation

// MARK: - /api/v2/listening

extension APIClient {

    /// Maximum sessions carried by one listening sync request.
    public static let listeningSyncMaxSessions = ListeningSessionLimits.maxBatchSessions
    /// Strict upper bound on the raw request body bytes.
    public static let listeningSyncMaxBodyBytes = ListeningSessionLimits.maxBatchBodyBytes

    /// Encodes the exact wire body for a listening sync request. Optional
    /// fields are omitted when nil; `expected_clear_generation` is required
    /// whenever `sessions` is non-empty.
    public static func encodeListeningSyncRequest(
        cursor: Int64? = nil,
        expectedClearGeneration: Int? = nil,
        sessions: [ListeningSessionWirePayload]?
    ) throws -> Data {
        if let sessions, !sessions.isEmpty, expectedClearGeneration == nil {
            throw APIError.invalidBatch
        }
        if let cursor, cursor < 0 {
            throw APIError.invalidBatch
        }
        if let expectedClearGeneration, expectedClearGeneration < 0 {
            throw APIError.invalidBatch
        }
        if let sessions {
            guard sessions.count <= listeningSyncMaxSessions else {
                throw APIError.invalidBatch
            }
            for session in sessions {
                do {
                    try session.validate()
                } catch {
                    throw APIError.invalidBatch
                }
            }
        }
        return try JSONEncoder().encode(
            ListeningSessionSyncRequest(
                cursor: cursor,
                expectedClearGeneration: expectedClearGeneration,
                sessions: sessions
            )
        )
    }

    /// POST /api/v2/listening/sync — uploads one batch of finalized sessions
    /// and pulls pages after `cursor`. Non-2xx responses surface as `V2Error`
    /// (401, 409 ACCOUNT_DELETING, 413, ...).
    public func syncListeningV2(
        expectedUID: String,
        expectedGeneration: UInt64,
        cursor: Int64?,
        expectedClearGeneration: Int?,
        sessions: [ListeningSessionWirePayload]
    ) async throws -> ListeningSessionSyncResponse {
        let body: Data
        do {
            body = try Self.encodeListeningSyncRequest(
                cursor: cursor,
                expectedClearGeneration: expectedClearGeneration,
                sessions: sessions
            )
        } catch let error as V2Error {
            throw error
        } catch {
            throw APIError.invalidBatch
        }
        guard body.count <= Self.listeningSyncMaxBodyBytes else {
            throw V2Error(
                status: 413,
                code: "PAYLOAD_TOO_LARGE",
                message: "Listening sync payload exceeds the maximum request size",
                retryable: false
            )
        }
        let url = v2Host.appendingPathComponent("api/v2/listening/sync")
        let response = try await authorizedV2Send(
            expectedUID: expectedUID,
            expectedGeneration: expectedGeneration,
            url: url,
            method: .POST,
            body: body,
            timeout: 20,
            maxAttempts: 2
        )
        guard response.is2xx else {
            throw Self.decodeV2Error(from: response)
        }
        do {
            return try JSONDecoder().decode(ListeningSessionSyncResponse.self, from: response.body)
        } catch {
            throw APIError.invalidJSON
        }
    }

    /// Convenience overload using the captured generation provider.
    public func syncListeningV2(
        expectedUID: String,
        cursor: Int64? = nil,
        expectedClearGeneration: Int? = nil,
        sessions: [ListeningSessionWirePayload] = []
    ) async throws -> ListeningSessionSyncResponse {
        try await syncListeningV2(
            expectedUID: expectedUID,
            expectedGeneration: pinnedGenerationProvider?() ?? 0,
            cursor: cursor,
            expectedClearGeneration: expectedClearGeneration,
            sessions: sessions
        )
    }

    /// DELETE /api/v2/listening/data with an idempotency key pinned to the
    /// captured account UID and immutable auth generation.
    public func clearListeningDataV2(
        expectedUID: String,
        expectedGeneration: UInt64,
        idempotencyKey: String
    ) async throws -> ListeningSessionClearResponse {
        guard Self.isValidIdempotencyKey(idempotencyKey) else {
            throw APIError.invalidBatch
        }
        let url = v2Host.appendingPathComponent("api/v2/listening/data")
        let response = try await authorizedV2Send(
            expectedUID: expectedUID,
            expectedGeneration: expectedGeneration,
            url: url,
            method: .DELETE,
            extraHeaders: ["Idempotency-Key": idempotencyKey],
            timeout: 20,
            maxAttempts: 2
        )
        guard response.status == 200 else {
            throw Self.decodeV2Error(from: response)
        }
        do {
            return try JSONDecoder().decode(ListeningSessionClearResponse.self, from: response.body)
        } catch {
            throw APIError.invalidJSON
        }
    }

    /// Convenience overload using the captured generation provider.
    public func clearListeningDataV2(
        expectedUID: String,
        idempotencyKey: String
    ) async throws -> ListeningSessionClearResponse {
        try await clearListeningDataV2(
            expectedUID: expectedUID,
            expectedGeneration: pinnedGenerationProvider?() ?? 0,
            idempotencyKey: idempotencyKey
        )
    }

    public static func isValidIdempotencyKey(_ key: String) -> Bool {
        guard !key.isEmpty, key.utf8.count <= ListeningSessionLimits.maxIdempotencyKeyBytes else {
            return false
        }
        return key.unicodeScalars.allSatisfy { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F
        }
    }
}
