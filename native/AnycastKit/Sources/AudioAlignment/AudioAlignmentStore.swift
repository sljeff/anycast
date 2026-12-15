import Foundation

public actor AudioAlignmentStore {
    public static let shared = AudioAlignmentStore()
    private let directory: URL
    private var maps: [String: AudioTimeMap] = [:]
    private var recentReference: (key: String, words: [UInt32])?

    init(directory: URL = URL.cachesDirectory.appending(path: "audio-alignment")) {
        self.directory = directory
    }

    private func save<Value: Encodable>(_ value: Value, key: String) {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(value).write(to: directory.appending(path: key), options: .atomic)
    }

    private func load<Value: Decodable>(_ type: Value.Type, key: String) -> Value? {
        guard let data = try? Data(contentsOf: directory.appending(path: key)), data.count <= 1_200_000 else {
            return nil
        }
        return try? JSONDecoder().decode(type, from: data)
    }

    public struct Request: Equatable, Sendable {
        public let file: CachedAudioFile
        public let sessionID: UUID
        let descriptor: V2AudioAlignmentDescriptor
        let episodeKey: String
        let referenceDuration: Double
        let localDuration: Double

        public init?(enclosure: String, payload: V2TranscriptPayload, session: PlaybackService.MediaSession) {
            guard enclosure == session.enclosureURL, let file = session.file,
                let duration = session.durationMilliseconds, duration > 0,
                let descriptor = payload.audioAlignment, descriptor.isValid(for: payload.transcriptRevision),
                payload.duration.isFinite, payload.duration > 0
            else { return nil }
            self.file = file
            sessionID = session.id
            self.descriptor = descriptor
            episodeKey = APIClient.episodeKey(forEnclosureURL: enclosure)
            referenceDuration = payload.duration
            localDuration = Double(duration) / 1000
        }

        var referenceKey: String { episodeKey + "-" + descriptor.transcriptRevision }
        var mapKey: String { APIClient.episodeKey(forEnclosureURL: referenceKey + file.identity + "|" + String((localDuration * 1000).rounded())) }
    }

    public func resolve(_ request: Request, api: APIClient) async throws -> AudioTimeMap {
        try Task.checkCancellation()
        guard request.file.isCurrent else { throw CancellationError() }
        let key = request.mapKey
        if let cached = maps[key] { return cached }
        if let cached = load(AudioTimeMap.self, key: key) {
            remember(cached, key: key)
            return cached
        }
        let reference = try await words(for: request, api: api)
        try Task.checkCancellation()
        guard request.file.isCurrent else { throw CancellationError() }
        let map = try await Self.align(request, reference: reference)
        try Task.checkCancellation()
        guard request.file.isCurrent else { throw CancellationError() }
        return map
    }

    nonisolated private static func align(_ request: Request, reference: [UInt32]) async throws -> AudioTimeMap {
        let url = request.file.url
        if abs(request.localDuration - request.referenceDuration) <= 3,
            try SubbandAlignmentMatcher.spotCheckAligned(
                reference: reference, fileURL: url,
                referenceDurationSeconds: request.referenceDuration, playbackDurationSeconds: request.localDuration)
        {
            return .identity
        }
        let playback = try AudioSubbandExtractor.extractFull(fileURL: url)
        try Task.checkCancellation()
        return SubbandAlignmentMatcher.match(
            reference: reference, playback: playback.words, playbackStartSeconds: playback.startSeconds,
            referenceDurationSeconds: request.referenceDuration, playbackDurationSeconds: request.localDuration)
    }

    private func remember(_ map: AudioTimeMap, key: String) {
        if maps.count >= 32 { maps.removeAll() }
        maps[key] = map
    }

    public func store(_ map: AudioTimeMap, for request: Request) {
        let key = request.mapKey
        guard !Task.isCancelled, maps[key] == nil, request.file.isCurrent else { return }
        remember(map, key: key)
        save(map, key: key)
    }

    private func words(for request: Request, api: APIClient) async throws -> [UInt32] {
        let key = request.referenceKey
        if let recentReference, recentReference.key == key { return recentReference.words }
        let revision = request.descriptor.transcriptRevision
        if let payload = load(V2AudioAlignmentPayload.self, key: key),
            let words = try? SubbandFingerprint.decode(payload, revision: revision)
        {
            recentReference = (key, words)
            return words
        }
        let payload = try await api.fetchTranscriptAlignment(
            episodeKey: request.episodeKey, revision: revision, descriptor: request.descriptor)
        try Task.checkCancellation()
        let words = try SubbandFingerprint.decode(payload, revision: revision)
        recentReference = (key, words)
        save(payload, key: key)
        return words
    }
}
