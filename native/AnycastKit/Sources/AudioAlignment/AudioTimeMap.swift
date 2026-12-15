import Foundation

public struct AudioTimeMap: Sendable, Equatable, Codable {
    public struct AnchorSpan: Sendable, Equatable, Codable {
        public let transcriptStartMs: Int
        public let transcriptEndMs: Int
        public let localStartMs: Int
        public let localEndMs: Int

        public init(transcriptStartMs: Int, transcriptEndMs: Int, localStartMs: Int, localEndMs: Int) {
            self.transcriptStartMs = transcriptStartMs
            self.transcriptEndMs = transcriptEndMs
            self.localStartMs = localStartMs
            self.localEndMs = localEndMs
        }
    }

    public struct UntranscribedGap: Sendable, Equatable, Codable {
        public enum Placement: String, Sendable, Codable { case leading, between, trailing }
        public let id: Int
        public let localStartMs: Int
        public let localEndMs: Int
        public let transcriptAnchorMs: Int
        public let placement: Placement
    }

    public enum PlaybackMapping: Equatable, Sendable {
        case transcript(milliseconds: Int)
        case untranscribedGap(gapIndex: Int)
    }

    public static let identity = AudioTimeMap(spans: [], localDurationMs: 0)
    public let spans: [AnchorSpan]
    public let localDurationMs: Int
    public let gaps: [UntranscribedGap]
    public var isIdentity: Bool { spans.isEmpty }

    public init(spans: [AnchorSpan], localDurationMs: Int) {
        var gaps: [UntranscribedGap] = []
        var localEnd = 0
        var transcriptEnd = 0
        for span in spans {
            guard span.localStartMs >= localEnd, span.transcriptStartMs >= transcriptEnd,
                span.localEndMs <= localDurationMs, span.localEndMs > span.localStartMs,
                span.transcriptEndMs > span.transcriptStartMs,
                span.localEndMs - span.localStartMs == span.transcriptEndMs - span.transcriptStartMs
            else {
                self = .identity
                return
            }
            if span.localStartMs - localEnd >= 3000 {
                gaps.append(
                    .init(
                        id: gaps.count, localStartMs: localEnd, localEndMs: span.localStartMs,
                        transcriptAnchorMs: transcriptEnd, placement: localEnd == 0 ? .leading : .between))
            }
            localEnd = span.localEndMs
            transcriptEnd = span.transcriptEndMs
        }
        if !spans.isEmpty, localDurationMs - localEnd >= 3000 {
            gaps.append(
                .init(
                    id: gaps.count, localStartMs: localEnd, localEndMs: localDurationMs,
                    transcriptAnchorMs: transcriptEnd, placement: .trailing))
        }
        self.spans = spans
        self.localDurationMs = max(0, localDurationMs)
        self.gaps = gaps
    }

    private enum CodingKeys: CodingKey { case spans, localDurationMs }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            spans: try values.decode([AnchorSpan].self, forKey: .spans),
            localDurationMs: try values.decode(Int.self, forKey: .localDurationMs))
    }

    public func localToTranscript(_ localMs: Int) -> PlaybackMapping {
        if let gap = gaps.first(where: { $0.localStartMs <= localMs && localMs < $0.localEndMs }) {
            return .untranscribedGap(gapIndex: gap.id)
        }
        return .transcript(milliseconds: convert(localMs, toLocal: false))
    }

    public func transcriptToLocal(_ transcriptMs: Int) -> Int {
        isIdentity ? transcriptMs : min(localDurationMs, convert(transcriptMs, toLocal: true))
    }

    /// Transcript intervals (`>= 3 s`) present in the server transcript that
    /// have no matching audio in the local playback file (for example a
    /// server-only pre-roll or mid-roll ad). Empty for `.identity`.
    public func transcriptOnlyRanges(transcriptEndMs: Int) -> [Range<Int>] {
        guard !spans.isEmpty else { return [] }
        var ranges: [Range<Int>] = []
        var cursor = 0
        for span in spans {
            if span.transcriptStartMs - cursor >= 3000 {
                ranges.append(cursor..<span.transcriptStartMs)
            }
            cursor = span.transcriptEndMs
        }
        if transcriptEndMs - cursor >= 3000 {
            ranges.append(cursor..<Int.max)
        }
        return ranges
    }

    public func includesTranscriptLine(startMs: Int, endMs: Int?, excluding ranges: [Range<Int>]) -> Bool {
        guard !ranges.isEmpty else { return true }
        if let endMs, endMs > startMs {
            let midpoint = startMs + (endMs - startMs) / 2
            return !ranges.contains { $0.contains(midpoint) }
        }
        return !ranges.contains { range in
            let lower = range.lowerBound == 0 ? 0 : range.lowerBound + 500
            let upper = range.upperBound == Int.max ? Int.max : range.upperBound - 500
            return lower < upper && startMs >= lower && startMs < upper
        }
    }

    private func convert(_ time: Int, toLocal: Bool) -> Int {
        guard !isIdentity else { return time }
        var previous: (source: Int, target: Int)?
        for span in spans {
            let start = toLocal ? span.transcriptStartMs : span.localStartMs
            let end = toLocal ? span.transcriptEndMs : span.localEndMs
            let target = toLocal ? span.localStartMs : span.transcriptStartMs
            if time < start {
                guard let previous else { return time <= start - target ? 0 : target + (time - start) }
                let progress = Double(time - previous.source) / Double(start - previous.source)
                return previous.target + Int((progress * Double(target - previous.target)).rounded())
            }
            if time < end { return target + (time - start) }
            previous = (end, toLocal ? span.localEndMs : span.transcriptEndMs)
        }
        guard let previous else { return time }
        return previous.target + min(Int.max - previous.target, time - previous.source)
    }
}
