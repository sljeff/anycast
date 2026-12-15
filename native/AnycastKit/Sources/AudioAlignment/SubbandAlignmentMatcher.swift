import Foundation

enum SubbandAlignmentMatcher {
    static func spotCheckAligned(
        reference: [UInt32], fileURL: URL, referenceDurationSeconds: Double,
        playbackDurationSeconds: Double
    ) throws -> Bool {
        let duration = min(referenceDurationSeconds, playbackDurationSeconds)
        for fraction in [0.1, 0.3, 0.5, 0.7, 0.9] {
            let start = (duration * fraction * 4).rounded() / 4
            let slice = try AudioSubbandExtractor.extractSlice(
                fileURL: fileURL, startSeconds: start, durationSeconds: 6)
            guard slice.words.filter({ $0 != 0 }).count >= 12,
                let center = Int(exactly: (slice.startSeconds * 4).rounded()), (0...reference.count).contains(center)
            else { continue }
            var best = Int.max
            for delta in -2...2 {
                let index = center + delta
                guard index >= 0, index + slice.words.count <= reference.count else { continue }
                let region = reference[index..<(index + slice.words.count)]
                guard region.filter({ $0 != 0 }).count >= 12 else { continue }
                let cost = zip(region, slice.words).reduce(0) { $0 + ($1.0 ^ $1.1).nonzeroBitCount }
                best = min(best, cost)
            }
            guard best != Int.max else { continue }
            if best > slice.words.count * 8 { return false }
        }
        return true
    }

    static func match(
        reference: [UInt32], playback: [UInt32], playbackStartSeconds: Double = 0, referenceDurationSeconds: Double,
        playbackDurationSeconds: Double
    ) -> AudioTimeMap {
        guard let duration = Int(exactly: (playbackDurationSeconds * 1000).rounded()), duration > 0, duration <= 100_000_000,
            let origin = Int(exactly: (playbackStartSeconds * 1000).rounded()), (-duration...duration).contains(origin),
            referenceDurationSeconds.isFinite, referenceDurationSeconds > 0
        else { return .identity }
        let spans = chain(reference, playback).compactMap { run -> AudioTimeMap.AnchorSpan? in
            let offset = run.shift * 250 + origin
            let start = max(run.start * 250, -offset)
            let end = min(run.end * 250, duration - offset)
            guard end > start else { return nil }
            return .init(
                transcriptStartMs: start, transcriptEndMs: end, localStartMs: start + offset, localEndMs: end + offset)
        }
        let coverage = spans.reduce(0) { $0 + $1.transcriptEndMs - $1.transcriptStartMs }
        let minDurationMs = min(referenceDurationSeconds, playbackDurationSeconds) * 1000
        let requiredCoverageMs = min(minDurationMs * 0.5, max(15_000, minDurationMs * 0.25))
        guard Double(coverage) >= requiredCoverageMs else {
            return .identity
        }
        let map = AudioTimeMap(spans: spans, localDurationMs: duration)
        if spans.count == 1, map.gaps.isEmpty, abs(spans[0].localStartMs - spans[0].transcriptStartMs) <= 500 {
            return .identity
        }
        return map
    }

    private struct Run {
        var start: Int, end: Int, shift: Int
        var length: Int { end - start }
    }
    private static func chain(_ ref: [UInt32], _ play: [UInt32]) -> [Run] {
        guard min(ref.count, play.count) >= 16 else { return [] }
        var remainingCandidates = 8_000_000
        var anchors = [Run]()
        for index in stride(from: 0, through: ref.count - 16, by: 8) {
            if Task.isCancelled { return [] }
            var best = 150
            var shift = 0
            guard ref[index..<index + 16].filter({ $0 != 0 }).count >= 12 else { continue }
            func evaluate(_ target: Int) {
                guard target >= 0 && target <= play.count - 16 else { return }
                var cost = 0
                for frame in 0..<16 {
                    cost += (ref[index + frame] ^ play[target + frame]).nonzeroBitCount
                    if cost >= best { break }
                }
                if cost < best {
                    best = cost
                    shift = target - index
                }
            }
            if let last = anchors.last {
                for delta in -1...1 { evaluate(index + last.shift + delta) }
            }
            if best >= 130 {
                remainingCandidates -= play.count - 15
                guard remainingCandidates >= 0 else { return [] }
                for target in 0...play.count - 16 { evaluate(target) }
            }
            if best == 150 { continue }
            anchors.append(Run(start: index, end: index + 16, shift: shift))
        }
        var groups = [[Run]]()
        for anchor in anchors {
            if let slot = groups.lastIndex(where: { group in
                anchor.start <= group.last!.end + 24 && abs(anchor.shift - group[0].shift) <= 1
            }) {
                groups[slot].append(anchor)
            } else {
                groups.append([anchor])
            }
        }
        var runs = [Run]()
        for group in groups where group.count >= 5 {
            let shift = group.map { $0.shift }.sorted()[group.count / 2]
            func boundary(_ center: Int, _ direction: Int) -> Int {
                var peak = 0
                var score = 0
                var edge = center
                for step in -12...128 {
                    let index = center + direction * step
                    guard ref.indices.contains(index), play.indices.contains(index + shift) else { continue }
                    score += 11 - (ref[index] ^ play[index + shift]).nonzeroBitCount
                    if peak - score > 48 { break }
                    if score > peak {
                        peak = score
                        edge = index
                    }
                }
                if direction < 0 && (edge == 0 || edge + shift == 0) { return edge }
                return edge + 3 + (direction == 1 ? 1 : 0)
            }
            let start = boundary(group.first!.start, -1)
            let end = boundary(group.last!.end, 1)
            runs.append(Run(start: start, end: end, shift: shift))
        }
        runs.sort { $0.start < $1.start }
        var scores = runs.map { $0.length }
        var parents = runs.map { _ in -1 }
        for next in runs.indices {
            if Task.isCancelled { return [] }
            for prev in 0..<next
            where runs[prev].end <= runs[next].start + 8
                && runs[prev].end + runs[prev].shift <= runs[next].start + runs[next].shift + 8
            {
                if scores[prev] + runs[next].length > scores[next] {
                    parents[next] = prev
                    scores[next] = scores[prev] + runs[next].length
                }
            }
        }
        var chain = [Run]()
        var cursor = scores.indices.max(by: { scores[$0] < scores[$1] }) ?? -1
        while cursor >= 0 {
            chain.append(runs[cursor])
            cursor = parents[cursor]
        }
        chain.reverse()
        for index in chain.indices.dropFirst() {
            let gap = max(0, chain[index - 1].shift - chain[index].shift)
            let overlap = chain[index - 1].end + gap - chain[index].start
            if overlap > 0 {
                chain[index - 1].end -= overlap / 2
                chain[index].start += overlap - overlap / 2
            }
        }
        return chain
    }
}
