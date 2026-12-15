import CryptoKit
import AVFoundation
import Foundation
import Testing
@testable import AnycastKit

struct AudioAlignmentTests {
    @Test func timeline() throws {
        let map = AudioTimeMap(spans: [
            .init(transcriptStartMs: 0, transcriptEndMs: 10000, localStartMs: 3000, localEndMs: 13000),
            .init(transcriptStartMs: 10000, transcriptEndMs: 15000, localStartMs: 20000, localEndMs: 25000),
            .init(transcriptStartMs: 19000, transcriptEndMs: 24000, localStartMs: 25000, localEndMs: 30000),
            .init(transcriptStartMs: 25000, transcriptEndMs: 30000, localStartMs: 32000, localEndMs: 37000)
        ], localDurationMs: 40000)
        #expect(map.gaps.map(\.placement) == [.leading, .between, .trailing])
        #expect(map.localToTranscript(13000) == .untranscribedGap(gapIndex: 1))
        #expect(map.localToTranscript(20000) == .transcript(milliseconds: 10000))
        #expect(map.localToTranscript(31000) == .transcript(milliseconds: 24500))
        #expect(map.transcriptToLocal(17000) == 25000)
        #expect(map.transcriptToLocal(-9000) == 0)
        #expect(map.transcriptToLocal(90000) == 40000)
        for milliseconds in [100, 10000, 14999, 19000, 24000, 27777] {
            #expect(map.localToTranscript(map.transcriptToLocal(milliseconds)) == .transcript(milliseconds: milliseconds))
        }
        let seeks = stride(from: 0, through: 40000, by: 50).map(map.transcriptToLocal)
        #expect(seeks == seeks.sorted())
        let positions = stride(from: 0, through: 40000, by: 50).compactMap { time -> Int? in
            if case .transcript(let value) = map.localToTranscript(time) { return value }
            return nil
        }
        #expect(positions == positions.sorted())
        let decoded = try JSONDecoder().decode(AudioTimeMap.self, from: JSONEncoder().encode(map))
        #expect(decoded == map)
    }

    @Test func optionalDescriptor() throws {
        let revision = String(repeating: "a", count: 64)
        let payload = V2TranscriptPayload(detectedLanguage: "en", duration: 120, segments: [], transcriptRevision: revision)
        let original = try JSONEncoder().encode(payload)
        var object = try #require(JSONSerialization.jsonObject(with: original) as? [String: Any])
        func decode() throws -> V2TranscriptPayload {
            try JSONDecoder().decode(V2TranscriptPayload.self, from: JSONSerialization.data(withJSONObject: object))
        }
        #expect(try decode().audioAlignment == nil)
        object["audio_alignment"] = "invalid"
        #expect(try decode().audioAlignment == nil)
        for algorithm in ["unknown", "pcm-subband-32-v1"] {
            object["audio_alignment"] = ["version": 1, "algorithm": algorithm, "transcript_revision": revision,
                                          "sha256": revision, "byte_length": 999] as [String: Any]
            let decoded = try decode()
            #expect((decoded.audioAlignment != nil) == (algorithm == "pcm-subband-32-v1"))
        }
    }

    @Test func littleEndian() throws {
        let bytes = Data((0..<64).map(UInt8.init))
        let payload = V2AudioAlignmentPayload(version: 1, algorithm: "pcm-subband-32-v1", transcriptRevision: "revision",
            sampleRate: 16000, windowSamples: 16384, hopSamples: 4000, frameCount: 16, framesBase64: bytes.base64EncodedString())
        #expect(try SubbandFingerprint.decode(payload, revision: "revision").first == 0x03020100)
        #expect(throws: APIClient.APIError.self) { try SubbandFingerprint.decode(payload, revision: "wrong") }
    }

    @Test func shiftedAndUnrelated() {
        var seed: UInt32 = 42
        func words(_ count: Int) -> [UInt32] {
            (0..<count).map { _ in
                seed = seed &* 1664525 &+ 1013904223
                return seed
            }
        }
        let reference = words(400)
        func match(_ playback: [UInt32]) -> AudioTimeMap {
            SubbandAlignmentMatcher.match(reference: reference, playback: playback, referenceDurationSeconds: 101,
                                           playbackDurationSeconds: Double(playback.count) / 4 + 1)
        }
        #expect(match(reference).isIdentity)
        #expect(match(words(400)).isIdentity)
        #expect(match(Array(reference.prefix(48)) + words(352)).isIdentity)
        let shared = words(100)
        let first = words(900) + shared + words(1400)
        let second = words(1200) + shared + words(1100)
        let unrelated = SubbandAlignmentMatcher.match(reference: first, playback: second,
                                                       referenceDurationSeconds: 600, playbackDurationSeconds: 600)
        #expect(unrelated.isIdentity)
        let delayed = SubbandAlignmentMatcher.match(reference: reference, playback: reference, playbackStartSeconds: 4.125,
                                                    referenceDurationSeconds: 101, playbackDurationSeconds: 105.125)
        #expect(delayed.transcriptToLocal(20000) == 24125)
        let inserted = match(words(40) + reference)
        for time in [5000, 20000, 80000] {
            #expect(inserted.transcriptToLocal(time) == time + 10000)
        }
        let replacement = match(Array(reference.prefix(160)) + words(80) + Array(reference.suffix(160)))
        #expect(replacement.gaps.map(\.placement) == [.between])
        #expect(replacement.transcriptToLocal(80000) == 80000)
    }

    @Test func halfHopPCM() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        func write(_ name: String, prefix: Int) throws -> URL {
            let url = directory.appending(path: name + ".wav")
            let file = try AVAudioFile(forWriting: url, settings: format.settings)
            let count = 16000 * 45 + prefix
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
            buffer.frameLength = buffer.frameCapacity
            let samples = try #require(buffer.floatChannelData?[0])
            var seed: UInt32 = 5
            for index in 0..<count {
                if index < prefix { samples[index] = 0; continue }
                seed = seed &* 1664525 &+ 1013904223
                samples[index] = Float(seed) / Float(UInt32.max) - 0.5
            }
            try file.write(from: buffer)
            return url
        }
        let original = try write("original", prefix: 0)
        let shifted = try write("shifted", prefix: 162000)
        let reference = try AudioSubbandExtractor.extractFull(fileURL: original).words
        let playback = try AudioSubbandExtractor.extractFull(fileURL: shifted).words
        let map = SubbandAlignmentMatcher.match(reference: reference, playback: playback,
                                               referenceDurationSeconds: 45, playbackDurationSeconds: 55.125)
        for time in [5000, 20000, 35000] {
            #expect(abs(map.transcriptToLocal(time) - (time + 10125)) <= 300)
        }
        #expect(try SubbandAlignmentMatcher.spotCheckAligned(reference: reference, fileURL: original,
                                                            referenceDurationSeconds: 45, playbackDurationSeconds: 45))
    }
}

extension AudioAlignmentTests {
    @Test func multiToneChirpGoldenWords() throws {
        let expected: [UInt32] = [
        0x8001fffd, 0x007fd76a, 0x03f0006a, 0x1ffb6995, 0x7825dffd, 0xf000966a, 0xfffb6895,
        0x01ffff95, 0xf004976a, 0x7fda000a, 0x0fff6995, 0xc004976a, 0xf800126a, 0x7fc00095,
        0x57ffc005, 0xa4bb7bfc, 0xc54b5538, 0x9bcca4ba, 0xf9136b96, 0x7a395d2a, 0x07359445,
        0x21f45d55, 0xdc8ffa92, 0xa081b396, 0x39b02d31, 0xcf1f0000, 0x31c00aff
        ]
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 128000))
        buffer.frameLength = buffer.frameCapacity
        let samples = try #require(buffer.floatChannelData?[0])
        for index in 0..<128000 {
            let time = Double(index) / 16000
            var value = 0.0
            for tone in 0..<7 {
                let base = Double(250 + 113 * tone) * time
                let sweep = Double(1200 + 71 * tone) * time * time
                value += sin(2 * Double.pi * (base + sweep))
            }
            let phase = Double(index % 5683) / 16000
            samples[index] = Float(value) / 8 + Float(sin(2 * Double.pi * 6500 * phase * phase)) / 8
        }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
        let actual = try AudioSubbandExtractor.extractFull(fileURL: url).words
        #expect(actual.count == expected.count)
        let errors = zip(actual, expected).reduce(0) { $0 + ($1.0 ^ $1.1).nonzeroBitCount }
        #expect(Double(errors) / Double(expected.count * 32) < 0.005)
    }
}

private struct Recording {
    let directory: URL
    let rate = 16_000

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    func signal(seconds: Int, seed: UInt32) -> [Float] {
        var state = seed
        var samples = [Float](repeating: 0, count: seconds * rate)
        for start in stride(from: 0, to: samples.count, by: 2000) {
            for _ in 0..<5 {
                state = state &* 1664525 &+ 1013904223
                let frequency = Double(310 + state % 3600)
                for index in 0..<2000 {
                    let phase = Double(index) * Double.pi / 2000
                    samples[start + index] += Float(sin(phase) * sin(frequency * phase / 4)) / 6
                }
            }
        }
        return samples
    }

    func write(_ samples: [Float], aac: Bool = false) throws -> URL {
        let url = directory.appending(path: UUID().uuidString + (aac ? ".m4a" : ".wav"))
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1))
        let settings: [String: Any] = aac ? [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: rate,
            AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 48000] : format.settings
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)))
        buffer.frameLength = buffer.frameCapacity
        let destination = try #require(buffer.floatChannelData?[0])
        destination.update(from: samples, count: samples.count)
        try file.write(from: buffer)
        return url
    }

    func swap() throws -> (reference: URL, playback: URL) {
        let intro = signal(seconds: 5, seed: 63)
        let mid = signal(seconds: 10, seed: 17)
        let body = signal(seconds: 40, seed: 123)
        let post = signal(seconds: 15, seed: 71)
        return try (write(intro + mid + body + post), write(intro + post + body + mid))
    }

    func compare(_ referenceURL: URL, _ playbackURL: URL, seconds: Double, local: Double) throws -> (Bool, AudioTimeMap) {
        let reference = try AudioSubbandExtractor.extractFull(fileURL: referenceURL).words
        let aligned = try SubbandAlignmentMatcher.spotCheckAligned(reference: reference, fileURL: playbackURL,
            referenceDurationSeconds: seconds, playbackDurationSeconds: local)
        let playback = try AudioSubbandExtractor.extractFull(fileURL: playbackURL)
        let map = SubbandAlignmentMatcher.match(reference: reference, playback: playback.words,
            playbackStartSeconds: playback.startSeconds, referenceDurationSeconds: seconds, playbackDurationSeconds: local)
        return (aligned, map)
    }
}

extension AudioAlignmentTests {
    @Test func insertedAdsAreNotSpokenTranscript() throws {
        let recording = try Recording()
        defer { try? FileManager.default.removeItem(at: recording.directory) }
        let body = recording.signal(seconds: 60, seed: 42)
        let first = recording.signal(seconds: 10, seed: 10) + body.prefix(25 * recording.rate)
        let second = recording.signal(seconds: 12, seed: 12) + body.suffix(35 * recording.rate)
        let local = Array(first) + Array(second) + recording.signal(seconds: 8, seed: 8)
        let (aligned, map) = try recording.compare(recording.write(body), recording.write(local), seconds: 60, local: 90)
        #expect(!aligned)
        for (original, played) in [(5000, 15000), (20000, 30000), (30000, 52000), (55000, 77000)] {
            #expect(abs(map.transcriptToLocal(original) - played) <= 500)
            guard case .transcript(let actual) = map.localToTranscript(played) else {
                Issue.record("Spoken content was replaced by an ad marker")
                continue
            }
            #expect(abs(actual - original) <= 500)
        }
        for (index, time) in [5000, 41000, 86000].enumerated() {
            #expect(map.localToTranscript(time) == .untranscribedGap(gapIndex: index))
        }
    }

    @Test func equalDurationRecycledAds() throws {
        let recording = try Recording()
        defer { try? FileManager.default.removeItem(at: recording.directory) }
        let pair = try recording.swap()
        let (aligned, map) = try recording.compare(pair.reference, pair.playback, seconds: 70, local: 70)
        #expect(!aligned)
        for time in [22000, 30000, 50000] { #expect(abs(map.transcriptToLocal(time) - time - 5000) <= 500) }
        #expect(map.localToTranscript(7000) == .untranscribedGap(gapIndex: 0))
        #expect(map.localToTranscript(65000) == .untranscribedGap(gapIndex: 1))
    }

    @Test func lossyAACStillFollowsTranscript() throws {
        let recording = try Recording()
        defer { try? FileManager.default.removeItem(at: recording.directory) }
        let signal = recording.signal(seconds: 40, seed: 928)
        let referenceURL = try recording.write(signal)
        let (aligned, map) = try recording.compare(referenceURL, recording.write(signal, aac: true),
                                                   seconds: 40, local: 40)
        #expect(aligned)
        #expect(map.isIdentity)
        let ad = recording.signal(seconds: 10, seed: 314)
        let (shiftedAligned, shiftedMap) = try recording.compare(referenceURL, recording.write(ad + signal, aac: true),
                                                                 seconds: 40, local: 50)
        #expect(!shiftedAligned)
        for time in [5000, 20000, 35000] {
            #expect(abs(shiftedMap.transcriptToLocal(time) - (time + 10000)) <= 500)
        }
    }

    @Test func reorderedSegmentsRetainMonotonicBody() throws {
        let recording = try Recording()
        defer { try? FileManager.default.removeItem(at: recording.directory) }
        let intro = recording.signal(seconds: 15, seed: 101)
        let blockA = recording.signal(seconds: 20, seed: 202)
        let blockB = recording.signal(seconds: 25, seed: 303)
        let tail = recording.signal(seconds: 60, seed: 404)
        let (aligned, map) = try recording.compare(
            recording.write(intro + blockA + blockB + tail),
            recording.write(intro + blockB + blockA + tail),
            seconds: 120, local: 120)
        #expect(!aligned)
        #expect(!map.isIdentity)
        for (original, played) in [(5000, 5000), (45000, 25000), (70000, 70000), (105000, 105000)] {
            #expect(abs(map.transcriptToLocal(original) - played) <= 500)
            guard case .transcript(let actual) = map.localToTranscript(played) else {
                Issue.record("Kept spoken content at \(played)ms was replaced by a gap")
                continue
            }
            #expect(abs(actual - original) <= 500)
        }
        guard case .untranscribedGap = map.localToTranscript(50000) else {
            Issue.record("Displaced reordered block should surface as an untranscribed gap")
            return
        }
    }

    @Test func differentPrerollAdsInBothTranscriptAndPlayback() throws {
        let recording = try Recording()
        defer { try? FileManager.default.removeItem(at: recording.directory) }
        let refAd1 = recording.signal(seconds: 20, seed: 11)
        let localAd1 = recording.signal(seconds: 30, seed: 22)
        let body1 = recording.signal(seconds: 40, seed: 33)
        let refAd2 = recording.signal(seconds: 15, seed: 44)
        let localAd2 = recording.signal(seconds: 25, seed: 55)
        let body2 = recording.signal(seconds: 40, seed: 66)
        let (aligned, map) = try recording.compare(
            recording.write(refAd1 + body1 + refAd2 + body2),
            recording.write(localAd1 + body1 + localAd2 + body2),
            seconds: 115, local: 135)
        #expect(!aligned)
        for (original, played) in [(30000, 40000), (50000, 60000), (85000, 105000), (105000, 125000)] {
            #expect(abs(map.transcriptToLocal(original) - played) <= 500)
            guard case .transcript(let actual) = map.localToTranscript(played) else {
                Issue.record("Spoken body at \(played)ms was replaced by a gap")
                continue
            }
            #expect(abs(actual - original) <= 500)
        }
        #expect(map.localToTranscript(15000) == .untranscribedGap(gapIndex: 0))
        #expect(map.localToTranscript(82000) == .untranscribedGap(gapIndex: 1))
    }
}

extension V2ContractTests {
    @Test func alignmentCacheAndAutomaticEscalation() async throws {
        let recording = try Recording()
        defer { try? FileManager.default.removeItem(at: recording.directory) }
        let pair = try recording.swap()
        let reference = try AudioSubbandExtractor.extractFull(fileURL: pair.reference).words
        let revision = String(repeating: "b", count: 64)
        let sidecar = V2AudioAlignmentPayload(version: 1, algorithm: "pcm-subband-32-v1", transcriptRevision: revision,
            sampleRate: 16000, windowSamples: 16384, hopSamples: 4000, frameCount: reference.count,
            framesBase64: reference.withUnsafeBytes { Data($0).base64EncodedString() })
        let body = try JSONEncoder().encode(sidecar)
        let descriptor = V2AudioAlignmentDescriptor(version: 1, algorithm: sidecar.algorithm, transcriptRevision: revision,
            sha256: SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined(), byteLength: body.count)
        let payload = V2TranscriptPayload(detectedLanguage: "en", duration: 70, segments: [], transcriptRevision: revision,
                                          audioAlignment: descriptor)
        let enclosure = "https://example.invalid/episode.wav"
        func request(_ url: URL, duration: Int64 = 70000) throws -> AudioAlignmentStore.Request {
            let session = PlaybackService.MediaSession(id: UUID(), enclosureURL: enclosure, source: url,
                                                        file: CachedAudioFile(url: url), durationMilliseconds: duration)
            return try #require(AudioAlignmentStore.Request(enclosure: enclosure, payload: payload, session: session))
        }
        let api = APIClient(client: HTTPClient(protocolClasses: [StreamProtocol.self]), tokenProvider: { "listener" })
        let cache = recording.directory.appending(path: "cache")
        let store = AudioAlignmentStore(directory: cache)
        let normal = try request(pair.reference)
        StreamProtocol.reset { _ in .response(status: 404, headers: [:], chunks: []) }
        await #expect(throws: V2Error.self) { try await store.resolve(normal, api: api) }
        var tamperedFrames = Array(sidecar.framesBase64)
        tamperedFrames[0] = tamperedFrames[0] == "A" ? "B" : "A"
        let tamperedSidecar = V2AudioAlignmentPayload(version: sidecar.version, algorithm: sidecar.algorithm,
            transcriptRevision: sidecar.transcriptRevision, sampleRate: sidecar.sampleRate,
            windowSamples: sidecar.windowSamples, hopSamples: sidecar.hopSamples,
            frameCount: sidecar.frameCount, framesBase64: String(tamperedFrames))
        let tamperedBody = try JSONEncoder().encode(tamperedSidecar)
        #expect(tamperedBody.count == body.count)
        StreamProtocol.reset { _ in .response(status: 200, headers: [:], chunks: [tamperedBody]) }
        await #expect(throws: APIClient.APIError.invalidJSON) { try await store.resolve(normal, api: api) }
        StreamProtocol.reset { _ in .response(status: 200, headers: [:], chunks: [body]) }
        let initial = try await store.resolve(normal, api: api)
        #expect(initial.isIdentity)
        #expect(StreamProtocol.requests().count == 1)
        await store.store(initial, for: normal)
        StreamProtocol.reset { _ in .failure(.notConnectedToInternet) }
        let reopened = AudioAlignmentStore(directory: cache)
        #expect(try await reopened.resolve(normal, api: api).isIdentity)
        try FileManager.default.removeItem(at: pair.reference)
        try FileManager.default.copyItem(at: pair.playback, to: pair.reference)
        let changed = try request(pair.reference)
        let shifted = try await reopened.resolve(changed, api: api)
        #expect(abs(shifted.transcriptToLocal(30000) - 35000) <= 500)
        await reopened.store(shifted, for: changed)
        let extended = try await reopened.resolve(request(pair.reference, duration: 76000), api: api)
        #expect(extended.localDurationMs == 76000)
        #expect(StreamProtocol.requests().isEmpty)
        let fresh = AudioAlignmentStore(directory: recording.directory.appending(path: "fresh"))
        StreamProtocol.reset { _ in .response(status: 200, headers: [:], chunks: [body]) }
        let automatic = try await fresh.resolve(changed, api: api)
        #expect(abs(automatic.transcriptToLocal(30000) - 35000) <= 500)
        #expect(StreamProtocol.requests().count == 1)
    }
}
