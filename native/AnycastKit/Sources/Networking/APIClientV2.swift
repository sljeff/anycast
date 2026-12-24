import CryptoKit
import Foundation

// MARK: - V2 Error Envelope

public struct V2Error: Error, Equatable, Sendable {
    public let status: Int
    public let code: String
    public let message: String
    public let retryable: Bool
    public let retryAfterSeconds: Int?

    public init(
        status: Int,
        code: String,
        message: String,
        retryable: Bool = false,
        retryAfterSeconds: Int? = nil
    ) {
        self.status = status
        self.code = code
        self.message = message
        self.retryable = retryable
        self.retryAfterSeconds = retryAfterSeconds
    }

    public var isUnauthorized: Bool {
        status == 401 || code == "UNAUTHORIZED"
    }

    public var isQuotaExceededFree: Bool {
        code == "QUOTA_EXCEEDED_FREE"
    }

    public var isQuotaExceededPlus: Bool {
        code == "QUOTA_EXCEEDED_PLUS"
    }

    /// Maps into the shared UI error-signal type used by existing flows.
    public func toErrorSignal() -> APIClient.ErrorSignal {
        if isUnauthorized {
            return .loginRequired
        }
        if !message.isEmpty {
            return .errorMessage(message)
        }
        return .errorBody(status: status, body: code)
    }
}

private struct V2ErrorEnvelopeDTO: Decodable {
    struct Inner: Decodable {
        let code: String
        let message: String
        let retryable: Bool?
    }
    let error: Inner
}

// MARK: - V2 Share (/api/v2/shares)

/// `POST /api/v2/shares` response: `{"key": …, "url": …, "target_url": …}`.
/// The client returns the server's `url` as-is and never assembles the short
/// link host itself; `key`/`target_url` are decoded only for completeness.
private struct V2ShareResponseDTO: Decodable {
    let key: String?
    let url: String?
    let targetURL: String?

    enum CodingKeys: String, CodingKey {
        case key, url
        case targetURL = "target_url"
    }
}

// MARK: - V2 Account & Quota (/api/v2/me)

public struct V2Quota: Codable, Equatable, Sendable {
    public enum Window: String, Codable, Equatable, Sendable {
        case monthly
        case lifetime
    }

    public let unit: String
    public let window: Window
    public let total: Int
    public let used: Int
    public let remaining: Int
    public let resetAt: String?

    enum CodingKeys: String, CodingKey {
        case unit, window, total, used, remaining
        case resetAt = "reset_at"
    }

    public init(
        unit: String = "episode",
        window: Window,
        total: Int,
        used: Int,
        remaining: Int,
        resetAt: String? = nil
    ) {
        self.unit = unit
        self.window = window
        self.total = total
        self.used = used
        self.remaining = remaining
        self.resetAt = resetAt
    }

    /// Parses the server's UTC ISO-8601 `reset_at` timestamp, if present.
    public var resetAtDate: Date? {
        guard let resetAt, !resetAt.isEmpty else { return nil }
        return V2ISO8601.parse(resetAt)
    }
}

public struct V2MeProfile: Codable, Equatable, Sendable {
    public enum Plan: String, Codable, Equatable, Sendable {
        case free
        case plus
    }

    public let uid: String
    public let plan: Plan
    public let plusExpiredAt: String?
    public let quota: V2Quota

    enum CodingKeys: String, CodingKey {
        case uid, plan, quota
        case plusExpiredAt = "plus_expired_at"
    }

    public init(uid: String, plan: Plan, plusExpiredAt: String?, quota: V2Quota) {
        self.uid = uid
        self.plan = plan
        self.plusExpiredAt = plusExpiredAt
        self.quota = quota
    }

    public var plusExpiredAtDate: Date? {
        guard let plusExpiredAt, !plusExpiredAt.isEmpty else { return nil }
        return V2ISO8601.parse(plusExpiredAt)
    }
}

public enum V2MeResult: Equatable, Sendable {
    case profile(V2MeProfile)
    case error(V2Error)
}

public enum V2DeleteResult: Equatable, Sendable {
    case deleted(cleanupStatus: String)
    case error(V2Error)
}

private struct V2DeleteResponseDTO: Decodable {
    let deleted: Bool
    let cleanupStatus: String

    enum CodingKeys: String, CodingKey {
        case deleted
        case cleanupStatus = "cleanup_status"
    }
}

// MARK: - V2 Transcription (/api/v2/transcripts)

public enum V2TranscriptGranularity: String, Codable, Equatable, Sendable {
    case word
    case line
}

public struct V2TranscriptWord: Codable, Equatable, Sendable {
    public let w: String
    public let s: Double
    public let e: Double
    public let p: String?
    public let lp: String?

    public init(w: String, s: Double, e: Double, p: String? = nil, lp: String? = nil) {
        self.w = w
        self.s = s
        self.e = e
        self.p = p
        self.lp = lp
    }
}

public struct V2TranscriptSegment: Codable, Equatable, Sendable {
    public let id: Int?
    public let start: Double
    public let end: Double
    public let text: String
    public let paragraphId: Int?
    public let words: [V2TranscriptWord]?

    enum CodingKeys: String, CodingKey {
        case id, start, end, text, words
        case paragraphId = "paragraph_id"
    }

    public init(
        id: Int? = nil,
        start: Double,
        end: Double,
        text: String,
        paragraphId: Int? = nil,
        words: [V2TranscriptWord]? = nil
    ) {
        self.id = id
        self.start = start
        self.end = end
        self.text = text
        self.paragraphId = paragraphId
        self.words = words
    }

    public var asSubtitleSegment: SubtitleSegment {
        SubtitleSegment(start: start, end: end, text: text)
    }
}

public struct V2TranscriptParagraph: Codable, Equatable, Sendable {
    public let id: Int
    public let start: Double
    public let end: Double
    public let segmentIds: [Int]
    public let text: String

    enum CodingKeys: String, CodingKey {
        case id, start, end, text
        case segmentIds = "segment_ids"
    }

    public init(id: Int, start: Double, end: Double, segmentIds: [Int], text: String) {
        self.id = id
        self.start = start
        self.end = end
        self.segmentIds = segmentIds
        self.text = text
    }
}

public struct V2AudioAlignmentDescriptor: Codable, Equatable, Sendable {
    public let version: Int
    public let algorithm: String
    public let transcriptRevision: String
    public let sha256: String
    public let byteLength: Int

    enum CodingKeys: String, CodingKey {
        case version, algorithm, sha256
        case transcriptRevision = "transcript_revision"
        case byteLength = "byte_length"
    }

    func isValid(for revision: String?) -> Bool {
        version == 1 && algorithm == SubbandFingerprint.algorithm && transcriptRevision == revision
            && (1...1_200_000).contains(byteLength) && [transcriptRevision, sha256].allSatisfy { digest in
                digest.utf8.count == 64 && digest.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
            }
    }
}

public struct V2AudioAlignmentPayload: Codable, Equatable, Sendable {
    public let version: Int
    public let algorithm: String
    public let transcriptRevision: String
    public let sampleRate: Int
    public let windowSamples: Int
    public let hopSamples: Int
    public let frameCount: Int
    public let framesBase64: String

    enum CodingKeys: String, CodingKey {
        case version, algorithm
        case transcriptRevision = "transcript_revision"
        case sampleRate = "sample_rate"
        case windowSamples = "window_samples"
        case hopSamples = "hop_samples"
        case frameCount = "frame_count"
        case framesBase64 = "frames_base64"
    }
}

public struct V2TranscriptPayload: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let engine: String
    public let modelRevision: String?
    public let granularity: V2TranscriptGranularity
    public let transcriptMode: String?
    public let language: String?
    public let detectedLanguage: String
    public let duration: Double
    public let paragraphs: [V2TranscriptParagraph]?
    public let segments: [V2TranscriptSegment]

    public let transcriptRevision: String?
    public let audioAlignment: V2AudioAlignmentDescriptor?

    enum CodingKeys: String, CodingKey {
        case transcriptRevision = "transcript_revision"
        case audioAlignment = "audio_alignment"
        case engine, granularity, language, duration, paragraphs, segments
        case schemaVersion = "schema_version"
        case modelRevision = "model_revision"
        case transcriptMode = "transcript_mode"
        case detectedLanguage = "detected_language"
    }

    public init(
        schemaVersion: Int = 1,
        engine: String = "cohere-transcribe-2.0",
        modelRevision: String? = nil,
        granularity: V2TranscriptGranularity = .word,
        transcriptMode: String? = "verbatim",
        language: String? = nil,
        detectedLanguage: String,
        duration: Double,
        paragraphs: [V2TranscriptParagraph]? = nil,
        segments: [V2TranscriptSegment],
        transcriptRevision: String? = nil,
        audioAlignment: V2AudioAlignmentDescriptor? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.engine = engine
        self.modelRevision = modelRevision
        self.granularity = granularity
        self.transcriptMode = transcriptMode
        self.language = language
        self.detectedLanguage = detectedLanguage
        self.duration = duration
        self.paragraphs = paragraphs
        self.segments = segments
        self.transcriptRevision = transcriptRevision
        self.audioAlignment = audioAlignment?.isValid(for: transcriptRevision) == true ? audioAlignment : nil
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            schemaVersion: values.decode(Int.self, forKey: .schemaVersion),
            engine: values.decode(String.self, forKey: .engine),
            modelRevision: values.decodeIfPresent(String.self, forKey: .modelRevision),
            granularity: values.decode(V2TranscriptGranularity.self, forKey: .granularity),
            transcriptMode: values.decodeIfPresent(String.self, forKey: .transcriptMode),
            language: values.decodeIfPresent(String.self, forKey: .language),
            detectedLanguage: values.decode(String.self, forKey: .detectedLanguage),
            duration: values.decode(Double.self, forKey: .duration),
            paragraphs: values.decodeIfPresent([V2TranscriptParagraph].self, forKey: .paragraphs),
            segments: values.decode([V2TranscriptSegment].self, forKey: .segments),
            transcriptRevision: try? values.decode(String.self, forKey: .transcriptRevision),
            audioAlignment: try? values.decode(V2AudioAlignmentDescriptor.self, forKey: .audioAlignment)
        )
    }

    /// Stripped line-level segments written into the SQLite `subtitle` TEXT
    /// column for compatibility with LRC rendering, export, and legacy readers.
    public var subtitleSegments: [SubtitleSegment] {
        segments.map(\.asSubtitleSegment)
    }

    /// Best non-empty language code for persistence.
    public var resolvedLanguage: String? {
        let candidate = detectedLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        if !candidate.isEmpty { return candidate }
        let fallback = language?.trimmingCharacters(in: .whitespacesAndNewlines)
        return (fallback?.isEmpty == false) ? fallback : nil
    }
}

public struct V2TranscriptMeta: Codable, Equatable, Sendable {
    public let engine: String
    public let granularity: V2TranscriptGranularity
    public let detectedLanguage: String
    public let duration: Double
    public let segmentCount: Int
    public let wordCount: Int?

    enum CodingKeys: String, CodingKey {
        case engine, granularity, duration
        case detectedLanguage = "detected_language"
        case segmentCount = "segment_count"
        case wordCount = "word_count"
    }
}

public struct V2TranscriptJobError: Codable, Equatable, Sendable {
    public let code: String
    public let message: String
    public let retryable: Bool

    public init(code: String, message: String, retryable: Bool) {
        self.code = code
        self.message = message
        self.retryable = retryable
    }
}

public enum V2TranscriptFields: String, Sendable {
    case status
    case full
}

public struct V2TranscriptResponse: Equatable, Sendable {
    public let status: String
    public let episodeKey: String?
    public let jobId: String?
    public let pollAfterMs: Int?
    public let meta: V2TranscriptMeta?
    public let data: V2TranscriptPayload?
    public let jobError: V2TranscriptJobError?
    public let etag: String?
    public let notModified: Bool
    public let error: V2Error?

    public init(
        status: String,
        episodeKey: String? = nil,
        jobId: String? = nil,
        pollAfterMs: Int? = nil,
        meta: V2TranscriptMeta? = nil,
        data: V2TranscriptPayload? = nil,
        jobError: V2TranscriptJobError? = nil,
        etag: String? = nil,
        notModified: Bool = false,
        error: V2Error? = nil
    ) {
        self.status = status
        self.episodeKey = episodeKey
        self.jobId = jobId
        self.pollAfterMs = pollAfterMs
        self.meta = meta
        self.data = data
        self.jobError = jobError
        self.etag = etag
        self.notModified = notModified
        self.error = error
    }
}

private struct V2TranscriptResponseDTO: Decodable {
    let status: String
    let episodeKey: String?
    let jobId: String?
    let pollAfterMs: Int?
    let meta: V2TranscriptMeta?
    let data: V2TranscriptPayload?
    let error: V2TranscriptJobError?

    enum CodingKeys: String, CodingKey {
        case status, meta, data, error
        case episodeKey = "episode_key"
        case jobId = "job_id"
        case pollAfterMs = "poll_after_ms"
    }
}

// MARK: - V2 Translation (/api/v2/translations)

/// One translated line. `id` matches `V2TranscriptSegment.id` when the source
/// transcript is V2; it is nil on rows written from a legacy V1 transcript.
public struct V2TranslationSegment: Codable, Equatable, Sendable {
    public let id: Int?
    public let start: Double
    public let end: Double
    public let text: String

    public init(id: Int? = nil, start: Double, end: Double, text: String) {
        self.id = id
        self.start = start
        self.end = end
        self.text = text
    }

    /// JSON encoding for the `translation` TEXT column. Key order follows the
    /// backend payload (`id`, `start`, `end`, `text`); doubles keep Dart's
    /// trailing `.0` and non-ASCII stays raw UTF-8, matching
    /// `SubtitleSegment.encode` so a rolled-back build can still read the row.
    public static func encode(_ segments: [V2TranslationSegment]) -> String {
        let parts = segments.map { segment -> String in
            var fields: [String] = []
            if let id = segment.id {
                fields.append("\"id\":\(id)")
            }
            fields.append("\"start\":\(jsonDouble(segment.start))")
            fields.append("\"end\":\(jsonDouble(segment.end))")
            fields.append("\"text\":\(jsonString(segment.text))")
            return "{\(fields.joined(separator: ","))}"
        }
        return "[\(parts.joined(separator: ","))]"
    }

    private static func jsonDouble(_ value: Double) -> String {
        guard value.isFinite else { return "0.0" }
        if value == value.rounded(), abs(value) < 1e15 {
            return String(format: "%.1f", value)
        }
        return String(value)
    }

    private static func jsonString(_ value: String) -> String {
        var out = "\""
        for scalar in value.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if scalar.value < 0x20 {
                    out += String(format: "\\u%04x", scalar.value)
                } else {
                    out.unicodeScalars.append(scalar)
                }
            }
        }
        return out + "\""
    }
}

public struct V2TranslationProgress: Codable, Equatable, Sendable {
    public let completedChunks: Int
    public let totalChunks: Int

    enum CodingKeys: String, CodingKey {
        case completedChunks = "completed_chunks"
        case totalChunks = "total_chunks"
    }

    public init(completedChunks: Int, totalChunks: Int) {
        self.completedChunks = completedChunks
        self.totalChunks = totalChunks
    }
}

public struct V2TranslationMeta: Codable, Equatable, Sendable {
    public let sourceEngine: String
    public let targetLanguage: String
    public let model: String
    public let promptVersion: Int
    public let segmentCount: Int

    enum CodingKeys: String, CodingKey {
        case model
        case sourceEngine = "source_engine"
        case targetLanguage = "target_language"
        case promptVersion = "prompt_version"
        case segmentCount = "segment_count"
    }

    public init(
        sourceEngine: String,
        targetLanguage: String,
        model: String,
        promptVersion: Int,
        segmentCount: Int
    ) {
        self.sourceEngine = sourceEngine
        self.targetLanguage = targetLanguage
        self.model = model
        self.promptVersion = promptVersion
        self.segmentCount = segmentCount
    }
}

public struct V2TranslationPayload: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let episodeKey: String
    public let sourceEngine: String
    public let sourceLanguage: String
    public let targetLanguage: String
    public let model: String
    public let promptVersion: Int
    public let segmentCount: Int
    public let segments: [V2TranslationSegment]

    enum CodingKeys: String, CodingKey {
        case model, segments
        case schemaVersion = "schema_version"
        case episodeKey = "episode_key"
        case sourceEngine = "source_engine"
        case sourceLanguage = "source_language"
        case targetLanguage = "target_language"
        case promptVersion = "prompt_version"
        case segmentCount = "segment_count"
    }

    public init(
        schemaVersion: Int = 1,
        episodeKey: String,
        sourceEngine: String,
        sourceLanguage: String,
        targetLanguage: String,
        model: String,
        promptVersion: Int,
        segmentCount: Int,
        segments: [V2TranslationSegment]
    ) {
        self.schemaVersion = schemaVersion
        self.episodeKey = episodeKey
        self.sourceEngine = sourceEngine
        self.sourceLanguage = sourceLanguage
        self.targetLanguage = targetLanguage
        self.model = model
        self.promptVersion = promptVersion
        self.segmentCount = segmentCount
        self.segments = segments
    }
}

public struct V2TranslationResponse: Equatable, Sendable {
    public let status: String
    public let episodeKey: String?
    public let language: String?
    /// True when the server detected the source already is the target
    /// language; `data` then carries a passthrough payload that must NOT be
    /// persisted again.
    public let sameLanguage: Bool
    public let pollAfterMs: Int?
    public let progress: V2TranslationProgress?
    public let meta: V2TranslationMeta?
    public let data: V2TranslationPayload?
    public let jobError: V2TranscriptJobError?
    public let etag: String?
    public let notModified: Bool
    public let error: V2Error?

    public init(
        status: String,
        episodeKey: String? = nil,
        language: String? = nil,
        sameLanguage: Bool = false,
        pollAfterMs: Int? = nil,
        progress: V2TranslationProgress? = nil,
        meta: V2TranslationMeta? = nil,
        data: V2TranslationPayload? = nil,
        jobError: V2TranscriptJobError? = nil,
        etag: String? = nil,
        notModified: Bool = false,
        error: V2Error? = nil
    ) {
        self.status = status
        self.episodeKey = episodeKey
        self.language = language
        self.sameLanguage = sameLanguage
        self.pollAfterMs = pollAfterMs
        self.progress = progress
        self.meta = meta
        self.data = data
        self.jobError = jobError
        self.etag = etag
        self.notModified = notModified
        self.error = error
    }
}

private struct V2TranslationResponseDTO: Decodable {
    let status: String
    let episodeKey: String?
    let language: String?
    let sameLanguage: Bool?
    let pollAfterMs: Int?
    let progress: V2TranslationProgress?
    let meta: V2TranslationMeta?
    let data: V2TranslationPayload?
    let error: V2TranscriptJobError?

    enum CodingKeys: String, CodingKey {
        case status, language, progress, meta, data, error
        case episodeKey = "episode_key"
        case sameLanguage = "same_language"
        case pollAfterMs = "poll_after_ms"
    }
}

// MARK: - V2 Summaries (/api/v2/summaries)

public struct V2SummaryChapter: Codable, Equatable, Sendable {
    public let title: String
    public let summary: String
    public let startSeconds: Int
    public let endSeconds: Int

    enum CodingKeys: String, CodingKey {
        case title, summary
        case startSeconds = "start_s"
        case endSeconds = "end_s"
    }

    public init(title: String, summary: String, startSeconds: Int, endSeconds: Int) {
        self.title = title
        self.summary = summary
        self.startSeconds = startSeconds
        self.endSeconds = endSeconds
    }
}

public struct V2SummaryTakeaway: Codable, Equatable, Sendable {
    public let title: String
    public let detail: String
    public let timestampSeconds: Int?

    enum CodingKeys: String, CodingKey {
        case title, detail
        case timestampSeconds = "timestamp_s"
    }

    public init(title: String, detail: String, timestampSeconds: Int? = nil) {
        self.title = title
        self.detail = detail
        self.timestampSeconds = timestampSeconds
    }
}

public struct V2SummaryQuote: Codable, Equatable, Sendable {
    public let text: String
    /// The quote in the transcript's source language when the summary was
    /// generated cross-language; nil for same-language summaries.
    public let originalText: String?
    public let timestampSeconds: Int?

    enum CodingKeys: String, CodingKey {
        case text
        case originalText = "original_text"
        case timestampSeconds = "timestamp_s"
    }

    public init(text: String, originalText: String? = nil, timestampSeconds: Int? = nil) {
        self.text = text
        self.originalText = originalText
        self.timestampSeconds = timestampSeconds
    }
}

public struct V2SummaryPayload: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let episodeKey: String
    public let language: String
    public let sourceLanguage: String
    public let model: String
    public let promptVersion: Int
    public let generatedAt: String
    public let tldr: String
    public let overview: String
    public let chapters: [V2SummaryChapter]
    public let takeaways: [V2SummaryTakeaway]
    public let quotes: [V2SummaryQuote]

    enum CodingKeys: String, CodingKey {
        case language, model, tldr, overview, chapters, takeaways, quotes
        case schemaVersion = "schema_version"
        case episodeKey = "episode_key"
        case sourceLanguage = "source_language"
        case promptVersion = "prompt_version"
        case generatedAt = "generated_at"
    }

    public init(
        schemaVersion: Int = 1,
        episodeKey: String,
        language: String,
        sourceLanguage: String,
        model: String,
        promptVersion: Int,
        generatedAt: String,
        tldr: String,
        overview: String,
        chapters: [V2SummaryChapter],
        takeaways: [V2SummaryTakeaway],
        quotes: [V2SummaryQuote]
    ) {
        self.schemaVersion = schemaVersion
        self.episodeKey = episodeKey
        self.language = language
        self.sourceLanguage = sourceLanguage
        self.model = model
        self.promptVersion = promptVersion
        self.generatedAt = generatedAt
        self.tldr = tldr
        self.overview = overview
        self.chapters = chapters
        self.takeaways = takeaways
        self.quotes = quotes
    }
}

public struct V2SummaryResponse: Equatable, Sendable {
    /// `succeeded`, `processing`, `missing`, or `failed`.
    public let status: String
    public let episodeKey: String?
    public let language: String?
    public let pollAfterMs: Int?
    public let data: V2SummaryPayload?
    public let jobError: V2TranscriptJobError?
    public let etag: String?
    public let notModified: Bool
    public let error: V2Error?

    public init(
        status: String,
        episodeKey: String? = nil,
        language: String? = nil,
        pollAfterMs: Int? = nil,
        data: V2SummaryPayload? = nil,
        jobError: V2TranscriptJobError? = nil,
        etag: String? = nil,
        notModified: Bool = false,
        error: V2Error? = nil
    ) {
        self.status = status
        self.episodeKey = episodeKey
        self.language = language
        self.pollAfterMs = pollAfterMs
        self.data = data
        self.jobError = jobError
        self.etag = etag
        self.notModified = notModified
        self.error = error
    }
}

private struct V2SummaryResponseDTO: Decodable {
    let status: String
    let episodeKey: String?
    let language: String?
    let pollAfterMs: Int?
    let data: V2SummaryPayload?
    let error: V2TranscriptJobError?

    enum CodingKeys: String, CodingKey {
        case status, language, data, error
        case episodeKey = "episode_key"
        case pollAfterMs = "poll_after_ms"
    }
}

// MARK: - V2 Streaming Chat (/api/v2/subtitles/chat)

public struct V2ChatMessage: Codable, Equatable, Sendable {
    public enum Role: String, Codable, Equatable, Sendable {
        case user
        case assistant
    }

    public let role: Role
    public let content: String

    public init(role: Role, content: String) {
        self.role = role
        self.content = content
    }
}

public enum V2ChatStreamEvent: Equatable, Sendable {
    case delta(String)
    case finish(kind: String, finishReason: String?)
}

private struct V2ChatSSEFrameDTO: Decodable {
    let delta: String?
    let finish: String?
    let finishReason: String?

    enum CodingKeys: String, CodingKey {
        case delta, finish
        case finishReason = "finish_reason"
    }
}

// MARK: - Helpers

enum V2ISO8601 {
    static func parse(_ raw: String) -> Date? {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: raw) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: raw)
    }
}

/// Incremental UTF-8 SSE line decoder that extracts `data:` payloads while
/// tolerating multi-byte characters split across transport chunks.
public struct V2SSEDecoder: Sendable {
    private var buffer = Data()

    public init() {}

    /// Feeds one byte and returns a decoded `data:` payload string when a full
    /// line completes, or nil while still accumulating.
    public mutating func feed(_ byte: UInt8) -> String? {
        if byte == 0x0A { // '\n'
            if buffer.last == 0x0D { // strip '\r'
                buffer.removeLast()
            }
            let line = String(decoding: buffer, as: UTF8.self)
            buffer.removeAll(keepingCapacity: true)
            return Self.extractDataPayload(fromLine: line)
        }
        buffer.append(byte)
        return nil
    }

    /// Flushes any trailing unterminated line at EOF.
    public mutating func flush() -> String? {
        guard !buffer.isEmpty else { return nil }
        if buffer.last == 0x0D {
            buffer.removeLast()
        }
        let line = String(decoding: buffer, as: UTF8.self)
        buffer.removeAll(keepingCapacity: false)
        return Self.extractDataPayload(fromLine: line)
    }

    static func extractDataPayload(fromLine line: String) -> String? {
        guard line.hasPrefix("data:") else { return nil }
        var rest = line.dropFirst(5)
        if rest.first == " " {
            rest = rest.dropFirst()
        }
        return String(rest)
    }
}

// MARK: - APIClient V2 methods

extension APIClient {

    /// Deterministic 64-char lowercase SHA-256 hex matching the backend's
    /// `sha256Hex(enclosureUrl.trim())`.
    public static func episodeKey(forEnclosureURL url: String) -> String {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = SHA256.hash(data: Data(trimmed.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Decodes a V2 JSON error envelope, falling back to plain-text status info.
    public static func decodeV2Error(from response: HTTPClient.Response) -> V2Error {
        decodeV2Error(
            status: response.status,
            body: response.body,
            retryAfterHeader: response.header("Retry-After")
        )
    }

    public static func decodeV2Error(
        status: Int,
        body: Data,
        retryAfterHeader: String? = nil
    ) -> V2Error {
        let retryAfter = retryAfterHeader.flatMap { raw -> Int? in
            guard let seconds = Int(raw.trimmingCharacters(in: .whitespaces)) else { return nil }
            return min(max(seconds, 0), 86_400)
        }
        if let dto = try? JSONDecoder().decode(V2ErrorEnvelopeDTO.self, from: body) {
            return V2Error(
                status: status,
                code: dto.error.code,
                message: dto.error.message,
                retryable: dto.error.retryable ?? (status >= 500 || status == 429),
                retryAfterSeconds: retryAfter
            )
        }
        let fallbackCode = status == 401 ? "UNAUTHORIZED" : "HTTP_\(status)"
        let fallbackMessage = String(decoding: body, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return V2Error(
            status: status,
            code: fallbackCode,
            message: fallbackMessage,
            retryable: status >= 500 || status == 429,
            retryAfterSeconds: retryAfter
        )
    }

    /// Authenticated V2 request with 1x silent token refresh retry on HTTP 401.
    func authorizedV2Send(
        url: URL,
        method: HTTPClient.HTTPMethod = .GET,
        body: Data? = nil,
        extraHeaders: [String: String] = [:],
        timeout: TimeInterval = 15,
        maxAttempts: Int = 2
    ) async throws -> HTTPClient.Response {
        let token: String
        do {
            guard let value = try await tokenProvider() else {
                return HTTPClient.Response(
                    status: 401,
                    body: Data(#"{"error":{"code":"UNAUTHORIZED","message":"Authentication required","retryable":false}}"#.utf8)
                )
            }
            token = value
        } catch {
            throw APIError.credentialUnavailable
        }

        func makeRequest(token: String) -> HTTPClient.Request {
            var headers = extraHeaders
            headers["Authorization"] = "Bearer \(token)"
            if body != nil {
                headers["Content-Type"] = "application/json"
            }
            return HTTPClient.Request(
                url: url,
                method: method,
                headers: headers,
                body: body,
                timeout: timeout
            )
        }

        let first = try await client.send(makeRequest(token: token), maxAttempts: maxAttempts)
        if first.status == 401,
           let forceRefreshTokenProvider,
           let refreshed = try? await forceRefreshTokenProvider(),
           !refreshed.isEmpty {
            return try await client.sendOnce(makeRequest(token: refreshed))
        }
        return first
    }

    /// Resolve the optional credential for public feed endpoints. Signed-out
    /// callers (nil/empty UID) never touch a token provider and send no
    /// Authorization header. A missing or failed token also falls back to the
    /// anonymous route; an account mismatch still propagates so a switch
    /// cancels stale work.
    func v2TokenForPublicRequest(
        expectedUID: String?,
        expectedGeneration: UInt64
    ) async throws -> String? {
        guard let uid = expectedUID, !uid.isEmpty else { return nil }
        if let pinnedTokenProvider {
            do {
                let token = try await pinnedTokenProvider(uid, expectedGeneration, false)
                return token?.isEmpty == false ? token : nil
            } catch let error as APIError where error == .uidMismatch {
                throw error
            } catch {
                return nil
            }
        }
        do {
            let token = try await tokenProvider()
            return token?.isEmpty == false ? token : nil
        } catch let error as APIError where error == .uidMismatch {
            throw error
        } catch {
            return nil
        }
    }

    /// UID-pinned variant of `authorizedV2Send`: credentials come only from
    /// the single pinned provider closure, which captures the exact active
    /// user object and re-verifies uid/session/generation after token fetches
    /// for both the initial send and the 401 refresh retry.
    func authorizedV2Send(
        expectedUID: String,
        expectedGeneration: UInt64,
        url: URL,
        method: HTTPClient.HTTPMethod = .GET,
        body: Data? = nil,
        extraHeaders: [String: String] = [:],
        timeout: TimeInterval = 15,
        maxAttempts: Int = 2
    ) async throws -> HTTPClient.Response {
        guard let pinnedTokenProvider else { throw APIError.uidMismatch }
        let token: String
        do {
            guard let value = try await pinnedTokenProvider(
                expectedUID, expectedGeneration, false
            ) else {
                return HTTPClient.Response(
                    status: 401,
                    body: Data(#"{"error":{"code":"UNAUTHORIZED","message":"Authentication required","retryable":false}}"#.utf8)
                )
            }
            token = value
        } catch let error as APIError where error == .uidMismatch {
            throw error
        } catch {
            throw APIError.credentialUnavailable
        }

        func makeRequest(token: String) -> HTTPClient.Request {
            var headers = extraHeaders
            headers["Authorization"] = "Bearer \(token)"
            if body != nil {
                headers["Content-Type"] = "application/json"
            }
            return HTTPClient.Request(
                url: url,
                method: method,
                headers: headers,
                body: body,
                timeout: timeout
            )
        }

        let provider = pinnedTokenProvider
        let expectedUIDValue = expectedUID
        let expectedGenerationValue = expectedGeneration
        let first = try await client.send(
            makeRequest(token: token),
            maxAttempts: maxAttempts,
            prepareAttempt: { attempt in
                if attempt == 1 {
                    return HTTPClient.Request(
                        url: url,
                        method: method,
                        headers: {
                            var headers = extraHeaders
                            headers["Authorization"] = "Bearer \(token)"
                            if body != nil { headers["Content-Type"] = "application/json" }
                            return headers
                        }(),
                        body: body,
                        timeout: timeout
                    )
                }
                try Task.checkCancellation()
                // Re-validate the immutable (UID, authGeneration) pin before
                // every transport retry; a sign-out or A→B→A switch during
                // backoff aborts instead of resending a stale request.
                let retryToken: String
                do {
                    guard let value = try await provider(
                        expectedUIDValue, expectedGenerationValue, false
                    ), !value.isEmpty else {
                        throw APIError.uidMismatch
                    }
                    retryToken = value
                } catch let error as APIError where error == .uidMismatch {
                    throw error
                } catch {
                    throw APIError.credentialUnavailable
                }
                return HTTPClient.Request(
                    url: url,
                    method: method,
                    headers: {
                        var headers = extraHeaders
                        headers["Authorization"] = "Bearer \(retryToken)"
                        if body != nil { headers["Content-Type"] = "application/json" }
                        return headers
                    }(),
                    body: body,
                    timeout: timeout
                )
            }
        )
        if first.status == 401 {
            let refreshed: String?
            do {
                // The original immutable generation pins the refresh too, so
                // an A→B→A switch between send and refresh cannot reuse a new
                // A session for the old request.
                refreshed = try await pinnedTokenProvider(
                    expectedUID, expectedGeneration, true
                )
            } catch let error as APIError where error == .uidMismatch {
                throw error
            } catch {
                throw APIError.credentialUnavailable
            }
            guard let refreshed, !refreshed.isEmpty else { return first }
            return try await client.sendOnce(makeRequest(token: refreshed))
        }
        return first
    }

    /// Compatibility overload for callers that do not supply a captured
    /// generation. New deletion/sync paths always pass the immutable value.
    func authorizedV2Send(
        expectedUID: String,
        url: URL,
        method: HTTPClient.HTTPMethod = .GET,
        body: Data? = nil,
        extraHeaders: [String: String] = [:],
        timeout: TimeInterval = 15,
        maxAttempts: Int = 2
    ) async throws -> HTTPClient.Response {
        try await authorizedV2Send(
            expectedUID: expectedUID,
            expectedGeneration: pinnedGenerationProvider?() ?? 0,
            url: url,
            method: method,
            body: body,
            extraHeaders: extraHeaders,
            timeout: timeout,
            maxAttempts: maxAttempts
        )
    }

    /// Authenticated V2 streaming request with 1x silent token refresh retry on 401.
    func authorizedV2Stream(
        url: URL,
        method: HTTPClient.HTTPMethod = .POST,
        body: Data,
        timeout: TimeInterval = 75
    ) async throws -> HTTPClient.StreamResponse {
        guard let token = try await tokenProvider() else {
            throw V2Error(status: 401, code: "UNAUTHORIZED", message: "Authentication required")
        }

        func makeRequest(token: String) -> HTTPClient.Request {
            HTTPClient.Request(
                url: url,
                method: method,
                headers: [
                    "Authorization": "Bearer \(token)",
                    "Content-Type": "application/json",
                    "Accept": "text/event-stream",
                ],
                body: body,
                timeout: timeout
            )
        }

        let first = try await client.stream(makeRequest(token: token))
        if first.status == 401,
           let forceRefreshTokenProvider,
           let refreshed = try? await forceRefreshTokenProvider(),
           !refreshed.isEmpty {
            return try await client.stream(makeRequest(token: refreshed))
        }
        return first
    }

    // MARK: - /api/v2/shares (no auth)

    /// POST /api/v2/shares — resolves the canonical short link for a channel.
    /// Unauthenticated; 3 s timeout, 3 total attempts (1 + 2 retries). ANY
    /// failure (transport, non-2xx, malformed body, unusable `url`) → nil so
    /// callers degrade to `ShareURL.channel(...)`.
    public func createChannelShareV2(rssFeedURL: String) async -> URL? {
        guard SharePrivacyFilter.isPublicShareableURL(rssFeedURL) else { return nil }
        return await createShareV2([
            "type": "channel",
            "rss_feed_url": rssFeedURL,
        ])
    }

    /// POST /api/v2/shares — resolves the canonical short link for an episode.
    /// Same transport contract as `createChannelShareV2(rssFeedURL:)`; nil
    /// degrades to `ShareURL.player(...)`.
    ///
    /// `startSeconds` is the canonical transcript-coordinate start offset;
    /// `start_s` is emitted only when it falls within `1...86400`. Passing
    /// `nil` preserves every existing two-argument caller and omits `start_s`.
    public func createEpisodeShareV2(
        rssFeedURL: String,
        enclosureURL: String,
        startSeconds: Int? = nil
    ) async -> URL? {
        // Centralized privacy gate: every caller (including legacy two-argument
        // callers) must skip public short-link creation for private or
        // tokenized feeds and otherwise fall back to `https://anycast.website`.
        guard SharePrivacyFilter.allowsPublicShare(
            rssFeedURL: rssFeedURL, enclosureURL: enclosureURL
        ) else { return nil }
        var payload: [String: Any] = [
            "type": "episode",
            "rss_feed_url": rssFeedURL,
            "enclosure_url": enclosureURL,
        ]
        if let startSeconds, (1...86400).contains(startSeconds) {
            payload["start_s"] = startSeconds
        }
        return await createShareV2(payload)
    }

    private func createShareV2(_ payload: [String: Any]) async -> URL? {
        guard let body = try? jsonBody(payload) else { return nil }
        let request = HTTPClient.Request(
            url: v2Host.appendingPathComponent("api/v2/shares"),
            method: .POST,
            headers: ["Content-Type": "application/json"],
            body: body,
            timeout: 3
        )
        guard let response = try? await client.send(request, maxAttempts: 3),
              response.is2xx,
              let dto = try? JSONDecoder().decode(V2ShareResponseDTO.self, from: response.body),
              let url = Self.validShareURL(dto.url)
        else { return nil }
        return url
    }

    /// The server-supplied short link, accepted only as an absolute http(s)
    /// URL on an approved Anycast public share host; anything else is a failed
    /// share so callers use the generic `https://anycast.website` fallback.
    private static func validShareURL(_ raw: String?) -> URL? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              SharePrivacyFilter.isApprovedPublicShareDestination(trimmed),
              let url = URL(string: trimmed)
        else { return nil }
        return url
    }

    // MARK: - /api/v2/moments/sync

    /// Maximum upserts carried by one sync request.
    public static let momentSyncMaxUpserts = 40
    /// Strict upper bound on the raw request body bytes.
    public static let momentSyncMaxBodyBytes = 262_144

    /// Encodes the exact wire body for a sync request. Optional fields are
    /// emitted as explicit `null` values.
    public static func encodeMomentSyncRequest(
        cursor: Int,
        upserts: [V2MomentUpsert]
    ) throws -> Data {
        try JSONEncoder().encode(V2MomentSyncRequest(cursor: cursor, upserts: upserts))
    }

    /// POST /api/v2/moments/sync — uploads one batch of local upserts and
    /// pulls changes after `cursor`. The 40-upsert cap and raw body size limit
    /// are enforced before a request is emitted; non-2xx responses surface as
    /// `V2Error` (401, 409 ACCOUNT_DELETING, 413 PAYLOAD_TOO_LARGE, ...).
    public func syncMomentsV2(
        expectedUID: String,
        expectedGeneration: UInt64,
        cursor: Int,
        upserts: [V2MomentUpsert]
    ) async throws -> V2MomentSyncResponse {
        guard cursor >= 0 else { throw APIError.invalidBatch }
        guard upserts.count <= Self.momentSyncMaxUpserts else {
            throw APIError.invalidBatch
        }
        let body = try Self.encodeMomentSyncRequest(cursor: cursor, upserts: upserts)
        guard body.count <= Self.momentSyncMaxBodyBytes else {
            throw V2Error(
                status: 413,
                code: "PAYLOAD_TOO_LARGE",
                message: "Moment sync payload exceeds the maximum request size",
                retryable: false
            )
        }
        let url = v2Host.appendingPathComponent("api/v2/moments/sync")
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
            return try JSONDecoder().decode(V2MomentSyncResponse.self, from: response.body)
        } catch {
            throw APIError.invalidJSON
        }
    }

    /// Compatibility overload preserving the original public signature.
    public func syncMomentsV2(
        expectedUID: String,
        cursor: Int,
        upserts: [V2MomentUpsert]
    ) async throws -> V2MomentSyncResponse {
        try await syncMomentsV2(
            expectedUID: expectedUID,
            expectedGeneration: pinnedGenerationProvider?() ?? 0,
            cursor: cursor,
            upserts: upserts
        )
    }

    // MARK: - /api/v2/me

    /// GET /api/v2/me — returns the signed-in user's plan and V2 quota summary
    /// (Plus: 100/calendar month UTC, Free: 10/lifetime).
    public func getMeV2() async throws -> V2MeResult {
        let url = v2Host.appendingPathComponent("api/v2/me")
        let response = try await authorizedV2Send(url: url, method: .GET, timeout: 10)
        guard response.is2xx else {
            return .error(Self.decodeV2Error(from: response))
        }
        do {
            let profile = try JSONDecoder().decode(V2MeProfile.self, from: response.body)
            return .profile(profile)
        } catch {
            throw APIError.invalidJSON
        }
    }

    /// DELETE /api/v2/me — deletes the signed-in user's account data
    /// (recording remote compensation if needed).
    public func deleteMeV2() async throws -> V2DeleteResult {
        let url = v2Host.appendingPathComponent("api/v2/me")
        let response = try await authorizedV2Send(url: url, method: .DELETE, timeout: 15, maxAttempts: 1)
        guard response.is2xx else {
            return .error(Self.decodeV2Error(from: response))
        }
        guard let dto = try? JSONDecoder().decode(V2DeleteResponseDTO.self, from: response.body),
              dto.deleted else {
            throw APIError.invalidJSON
        }
        return .deleted(cleanupStatus: dto.cleanupStatus)
    }

    /// DELETE /api/v2/me pinned to the captured account UID and immutable
    /// auth generation. Both the initial request and a 401 refresh validate
    /// that exact generation.
    public func deleteMeV2(
        expectedUID: String,
        expectedGeneration: UInt64
    ) async throws -> V2DeleteResult {
        let url = v2Host.appendingPathComponent("api/v2/me")
        let response = try await authorizedV2Send(
            expectedUID: expectedUID,
            expectedGeneration: expectedGeneration,
            url: url,
            method: .DELETE,
            timeout: 15,
            maxAttempts: 1
        )
        guard response.is2xx else {
            return .error(Self.decodeV2Error(from: response))
        }
        guard let dto = try? JSONDecoder().decode(V2DeleteResponseDTO.self, from: response.body),
              dto.deleted else {
            throw APIError.invalidJSON
        }
        return .deleted(cleanupStatus: dto.cleanupStatus)
    }

    public func deleteMeV2(expectedUID: String) async throws -> V2DeleteResult {
        try await deleteMeV2(
            expectedUID: expectedUID,
            expectedGeneration: pinnedGenerationProvider?() ?? 0
        )
    }

    // MARK: - /api/v2/transcripts

    /// POST /api/v2/transcripts — idempotently unlocks an episode for the user
    /// and returns either the cached transcript (`succeeded` + `data`) or a
    /// queued/processing job handle with `poll_after_ms`.
    public func createTranscriptV2(
        enclosureURL: String,
        languageHint: String? = nil,
        transcriptMode: String = "verbatim"
    ) async throws -> V2TranscriptResponse {
        var payload: [String: Any] = [
            "enclosure_url": enclosureURL,
            "transcript_mode": transcriptMode,
        ]
        if let languageHint, !languageHint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            payload["language_hint"] = languageHint
        }
        let body = try jsonBody(payload)
        let url = v2Host.appendingPathComponent("api/v2/transcripts")
        let response = try await authorizedV2Send(
            url: url, method: .POST, body: body, timeout: 20, maxAttempts: 2
        )
        guard response.is2xx else {
            return V2TranscriptResponse(status: "failed", error: Self.decodeV2Error(from: response))
        }
        return try Self.decodeTranscriptResponse(response)
    }

    /// GET /api/v2/transcripts/{key}?fields=status|full — polls job status or
    /// fetches the full word-level transcript payload.
    public func getTranscriptV2(
        episodeKey: String,
        fields: V2TranscriptFields = .status,
        ifNoneMatch: String? = nil
    ) async throws -> V2TranscriptResponse {
        guard var components = URLComponents(
            url: v2Host.appendingPathComponent("api/v2/transcripts/\(episodeKey)"),
            resolvingAgainstBaseURL: false
        ) else {
            throw APIError.invalidRequestURL
        }
        components.queryItems = [URLQueryItem(name: "fields", value: fields.rawValue)]
        guard let url = components.url else {
            throw APIError.invalidRequestURL
        }

        var headers: [String: String] = [:]
        if let ifNoneMatch {
            headers["If-None-Match"] = ifNoneMatch
        }

        let response = try await authorizedV2Send(
            url: url,
            method: .GET,
            extraHeaders: headers,
            timeout: fields == .full ? 30 : 10,
            maxAttempts: 2
        )
        if response.status == 304 {
            return V2TranscriptResponse(
                status: "succeeded",
                episodeKey: episodeKey,
                etag: response.header("ETag") ?? ifNoneMatch,
                notModified: true
            )
        }
        guard response.is2xx else {
            return V2TranscriptResponse(
                status: "failed",
                episodeKey: episodeKey,
                error: Self.decodeV2Error(from: response)
            )
        }
        return try Self.decodeTranscriptResponse(response)
    }

    public func fetchTranscriptAlignment(
        episodeKey: String, revision: String, descriptor: V2AudioAlignmentDescriptor? = nil
    ) async throws -> V2AudioAlignmentPayload {
        var components = URLComponents(
            url: v2Host.appendingPathComponent("api/v2/transcripts/\(episodeKey)"), resolvingAgainstBaseURL: false
        )
        components?.queryItems = [URLQueryItem(name: "fields", value: "alignment"), URLQueryItem(name: "revision", value: revision)]
        guard let url = components?.url else { throw APIError.invalidRequestURL }
        let response = try await authorizedV2Send(url: url, method: .GET, extraHeaders: [:], timeout: 30, maxAttempts: 2)
        guard response.status == 200 else { throw Self.decodeV2Error(from: response) }
        guard response.body.count <= 1_200_000 else { throw APIError.invalidJSON }
        if let descriptor {
            guard descriptor.isValid(for: revision), response.body.count == descriptor.byteLength,
                  SHA256.hash(data: response.body).map({ String(format: "%02x", $0) }).joined() == descriptor.sha256
            else { throw APIError.invalidJSON }
        }
        let payload = try JSONDecoder().decode(V2AudioAlignmentPayload.self, from: response.body)
        guard payload.transcriptRevision == revision else { throw APIError.invalidJSON }
        return payload
    }

    private static func decodeTranscriptResponse(_ response: HTTPClient.Response) throws -> V2TranscriptResponse {
        guard let dto = try? JSONDecoder().decode(V2TranscriptResponseDTO.self, from: response.body) else {
            throw APIError.invalidJSON
        }
        return V2TranscriptResponse(
            status: dto.status,
            episodeKey: dto.episodeKey,
            jobId: dto.jobId,
            pollAfterMs: dto.pollAfterMs,
            meta: dto.meta,
            data: dto.data,
            jobError: dto.error,
            etag: response.header("ETag"),
            notModified: false,
            error: nil
        )
    }

    // MARK: - /api/v2/translations

    /// POST /api/v2/translations — checks the cached/same-language answer or
    /// starts a chunked async job. `200` returns `succeeded` with `data`;
    /// `202` returns `queued`/`processing` with `progress` and `poll_after_ms`.
    /// Non-2xx becomes `status: "failed"` carrying the decoded envelope so the
    /// poller can branch on `error.retryable` without presenting dialogs.
    public func createTranslationV2(
        enclosureURL: String,
        language: String
    ) async throws -> V2TranslationResponse {
        let body = try jsonBody([
            "enclosure_url": enclosureURL,
            "language": language,
        ])
        let url = v2Host.appendingPathComponent("api/v2/translations")
        let response = try await authorizedV2Send(
            url: url, method: .POST, body: body, timeout: 30
        )
        guard response.is2xx else {
            return V2TranslationResponse(
                status: "failed",
                episodeKey: Self.episodeKey(forEnclosureURL: enclosureURL),
                language: language,
                error: Self.decodeV2Error(from: response)
            )
        }
        return try Self.decodeTranslationResponse(response)
    }

    /// GET /api/v2/translations/{key}/{language}?fields=status|full — polls a
    /// job (in-progress jobs answer HTTP 200, not 202) and drives the server's
    /// continuation lease, so this same call both reports progress and keeps a
    /// long episode moving. `304` on `fields=full` carries the cached ETag.
    public func getTranslationV2(
        episodeKey: String,
        language: String,
        fields: V2TranscriptFields = .full,
        ifNoneMatch: String? = nil
    ) async throws -> V2TranslationResponse {
        guard var components = URLComponents(
            url: v2Host.appendingPathComponent("api/v2/translations/\(episodeKey)/\(language)"),
            resolvingAgainstBaseURL: false
        ) else {
            throw APIError.invalidRequestURL
        }
        components.queryItems = [URLQueryItem(name: "fields", value: fields.rawValue)]
        guard let url = components.url else { throw APIError.invalidRequestURL }

        var headers: [String: String] = [:]
        if let ifNoneMatch {
            headers["If-None-Match"] = ifNoneMatch
        }

        let response = try await authorizedV2Send(
            url: url,
            method: .GET,
            extraHeaders: headers,
            timeout: fields == .full ? 30 : 10,
            maxAttempts: 2
        )
        if response.status == 304 {
            return V2TranslationResponse(
                status: "succeeded",
                episodeKey: episodeKey,
                language: language,
                etag: response.header("ETag") ?? ifNoneMatch,
                notModified: true
            )
        }
        guard response.is2xx else {
            return V2TranslationResponse(
                status: "failed",
                episodeKey: episodeKey,
                language: language,
                error: Self.decodeV2Error(from: response)
            )
        }
        return try Self.decodeTranslationResponse(response)
    }

    private static func decodeTranslationResponse(
        _ response: HTTPClient.Response
    ) throws -> V2TranslationResponse {
        guard let dto = try? JSONDecoder().decode(V2TranslationResponseDTO.self, from: response.body) else {
            throw APIError.invalidJSON
        }
        return V2TranslationResponse(
            status: dto.status,
            episodeKey: dto.episodeKey,
            language: dto.language,
            sameLanguage: dto.sameLanguage ?? false,
            pollAfterMs: dto.pollAfterMs,
            progress: dto.progress,
            meta: dto.meta,
            data: dto.data,
            jobError: dto.error,
            etag: response.header("ETag"),
            notModified: false,
            error: nil
        )
    }

    // MARK: - /api/v2/summaries

    /// POST /api/v2/summaries — returns a cached summary immediately, the
    /// fast-sync result (backend waits up to 22 s), or a `processing` handle
    /// with `poll_after_ms`. Non-2xx becomes `status: "failed"` carrying the
    /// decoded envelope so callers can show clean copy without dialogs.
    public func createSummaryV2(
        enclosureURL: String,
        language: String
    ) async throws -> V2SummaryResponse {
        let body = try jsonBody([
            "enclosure_url": enclosureURL,
            "language": language,
        ])
        let url = v2Host.appendingPathComponent("api/v2/summaries")
        // One attempt: the backend's fast path can run up to ~22 s, and a
        // transport retry would double-POST against the 30/h summary limit.
        // (The 401 silent-refresh path still uses a single refreshed send.)
        let response = try await authorizedV2Send(
            url: url, method: .POST, body: body, timeout: 35, maxAttempts: 1
        )
        guard response.is2xx else {
            return V2SummaryResponse(
                status: "failed",
                episodeKey: Self.episodeKey(forEnclosureURL: enclosureURL),
                language: language,
                error: Self.decodeV2Error(from: response)
            )
        }
        return try Self.decodeSummaryResponse(response)
    }

    /// GET /api/v2/summaries/{key}/{language} — polls a running generation or
    /// fetches the finished payload. `304` on a matching ETag means the cached
    /// summary is unchanged.
    public func getSummaryV2(
        episodeKey: String,
        language: String,
        ifNoneMatch: String? = nil
    ) async throws -> V2SummaryResponse {
        let url = v2Host.appendingPathComponent("api/v2/summaries/\(episodeKey)/\(language)")
        var headers: [String: String] = [:]
        if let ifNoneMatch {
            headers["If-None-Match"] = ifNoneMatch
        }
        let response = try await authorizedV2Send(
            url: url,
            method: .GET,
            extraHeaders: headers,
            timeout: 15,
            maxAttempts: 2
        )
        if response.status == 304 {
            return V2SummaryResponse(
                status: "succeeded",
                episodeKey: episodeKey,
                language: language,
                etag: response.header("ETag") ?? ifNoneMatch,
                notModified: true
            )
        }
        guard response.is2xx else {
            return V2SummaryResponse(
                status: "failed",
                episodeKey: episodeKey,
                language: language,
                error: Self.decodeV2Error(from: response)
            )
        }
        return try Self.decodeSummaryResponse(response)
    }

    private static func decodeSummaryResponse(
        _ response: HTTPClient.Response
    ) throws -> V2SummaryResponse {
        guard let dto = try? JSONDecoder().decode(V2SummaryResponseDTO.self, from: response.body) else {
            throw APIError.invalidJSON
        }
        return V2SummaryResponse(
            status: dto.status,
            episodeKey: dto.episodeKey,
            language: dto.language,
            pollAfterMs: dto.pollAfterMs,
            data: dto.data,
            jobError: dto.error,
            etag: response.header("ETag"),
            notModified: false,
            error: nil
        )
    }

    // MARK: - /api/v2/subtitles/chat (SSE)

    /// POST /api/v2/subtitles/chat — streams SSE deltas (`delta` → `finish` →
    /// `[DONE]`). Pre-stream HTTP errors throw `V2Error`; transport errors
    /// throw `HTTPClient.ClientError`. Cancelling the calling `Task` aborts
    /// the underlying URLSession byte stream immediately.
    public func streamChatV2(
        enclosureURL: String,
        messages: [V2ChatMessage],
        onEvent: @escaping @Sendable (V2ChatStreamEvent) async -> Void
    ) async throws {
        struct RequestDTO: Encodable {
            let enclosureUrl: String
            let messages: [V2ChatMessage]

            enum CodingKeys: String, CodingKey {
                case messages
                case enclosureUrl = "enclosure_url"
            }
        }
        let body = try JSONEncoder().encode(
            RequestDTO(enclosureUrl: enclosureURL, messages: messages)
        )
        let url = v2Host.appendingPathComponent("api/v2/subtitles/chat")
        let stream = try await authorizedV2Stream(url: url, method: .POST, body: body, timeout: 75)

        if !stream.is2xx {
            var errorBody = Data()
            do {
                for try await byte in stream.bytes {
                    errorBody.append(byte)
                    if errorBody.count >= 65_536 { break }
                }
            } catch let error as URLError where error.code == .cancelled {
                throw HTTPClient.ClientError.cancelled
            } catch is CancellationError {
                throw HTTPClient.ClientError.cancelled
            } catch {
                // Best-effort body read; fall back to status code.
            }
            throw Self.decodeV2Error(
                status: stream.status,
                body: errorBody,
                retryAfterHeader: stream.header("Retry-After")
            )
        }

        var decoder = V2SSEDecoder()
        let jsonDecoder = JSONDecoder()

        do {
            for try await byte in stream.bytes {
                try Task.checkCancellation()
                guard let payload = decoder.feed(byte) else { continue }
                if payload == "[DONE]" { return }
                if let event = Self.parseChatSSEPayload(payload, decoder: jsonDecoder) {
                    await onEvent(event)
                }
            }
            if let trailing = decoder.flush(), trailing != "[DONE]",
               let event = Self.parseChatSSEPayload(trailing, decoder: jsonDecoder) {
                await onEvent(event)
            }
        } catch let error as URLError {
            if error.code == .cancelled {
                throw HTTPClient.ClientError.cancelled
            }
            throw HTTPClient.ClientError.network(error)
        } catch is CancellationError {
            throw HTTPClient.ClientError.cancelled
        }
    }

    private static func parseChatSSEPayload(
        _ payload: String,
        decoder: JSONDecoder
    ) -> V2ChatStreamEvent? {
        guard let data = payload.data(using: .utf8),
              let frame = try? decoder.decode(V2ChatSSEFrameDTO.self, from: data)
        else { return nil }
        if let delta = frame.delta {
            return .delta(delta)
        }
        if let finish = frame.finish {
            return .finish(kind: finish, finishReason: frame.finishReason)
        }
        return nil
    }
}
