import AVFoundation
import Accelerate
import Foundation

public enum SubbandFingerprint {
    public static let algorithm = "pcm-subband-32-v1"
    static let sampleRate = 16_000
    static let windowSamples = 16_384
    static let hopSamples = 4_000
    static let minFrames = 16
    static let maxFrames = 200_000

    static func decode(_ payload: V2AudioAlignmentPayload, revision: String) throws -> [UInt32] {
        let count = payload.frameCount
        guard payload.algorithm == algorithm, payload.version == 1, payload.transcriptRevision == revision,
            payload.sampleRate == sampleRate, payload.windowSamples == windowSamples, payload.hopSamples == hopSamples,
            (minFrames...maxFrames).contains(count), payload.framesBase64.utf8.count == (count * 4 + 2) / 3 * 4,
            let data = Data(base64Encoded: payload.framesBase64), data.count == count * 4,
            data.base64EncodedString() == payload.framesBase64
        else { throw APIClient.APIError.invalidJSON }
        return data.withUnsafeBytes { bytes in
            (0..<count).map { UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self)) }
        }
    }
}

enum AudioSubbandExtractor {
    enum Failure: Error { case invalidAudio }

    static func extractFull(fileURL: URL) throws -> (startSeconds: Double, words: [UInt32]) {
        try extract(fileURL: fileURL, range: nil)
    }

    static func extractSlice(fileURL: URL, startSeconds: Double, durationSeconds: Double) throws -> (
        startSeconds: Double, words: [UInt32]
    ) {
        let range = CMTimeRange(
            start: CMTime(seconds: startSeconds, preferredTimescale: 16000),
            duration: CMTime(seconds: durationSeconds, preferredTimescale: 16000))
        return try extract(fileURL: fileURL, range: range)
    }

    private static func extract(fileURL: URL, range: CMTimeRange?) throws -> (startSeconds: Double, words: [UInt32]) {
        try Task.checkCancellation()
        guard fileURL.isFileURL else { throw Failure.invalidAudio }
        let size = SubbandFingerprint.windowSamples
        let hop = SubbandFingerprint.hopSamples
        let asset = AVURLAsset(url: fileURL)
        let reader = try AVAssetReader(asset: asset)
        guard let track = asset.tracks(withMediaType: .audio).first else { throw Failure.invalidAudio }
        if let range { reader.timeRange = range }
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: SubbandFingerprint.sampleRate,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true, AVLinearPCMIsNonInterleaved: false,
            ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw Failure.invalidAudio }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? Failure.invalidAudio }
        guard let setup = vDSP_create_fftsetup(14, FFTRadix(kFFTRadix2)) else { throw Failure.invalidAudio }
        defer { vDSP_destroy_fftsetup(setup) }
        var window = [Float](repeating: 0, count: size)
        var scratch = window
        vDSP_hann_window(&window, vDSP_Length(size), Int32(vDSP_HANN_DENORM))
        let edges = (0...33).map { Int((300 * Double(size) / 16000 * pow(4000.0 / 300, Double($0) / 33)).rounded()) }
        var real = [Float](repeating: 0, count: size / 2)
        var imag = real
        var pcm = [Float]()
        var words = [UInt32]()
        var previous = [Float]()
        var firstPTS: Double?
        while let buffer = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            if firstPTS == nil { firstPTS = CMSampleBufferGetPresentationTimeStamp(buffer).seconds }
            guard let data = CMSampleBufferGetDataBuffer(buffer) else { throw Failure.invalidAudio }
            let bytes = CMBlockBufferGetDataLength(data)
            let start = pcm.count
            guard bytes > 0, bytes % 4 == 0 else { throw Failure.invalidAudio }
            pcm.append(contentsOf: repeatElement(0, count: bytes / 4))
            let status = pcm.withUnsafeMutableBytes { raw in
                CMBlockBufferCopyDataBytes(
                    data, atOffset: 0, dataLength: bytes, destination: raw.baseAddress! + start * 4)
            }
            guard status == 0 else { throw Failure.invalidAudio }
            var cursor = 0
            while cursor + size <= pcm.count {
                pcm.withUnsafeBufferPointer {
                    vDSP_vmul($0.baseAddress! + cursor, 1, window, 1, &scratch, 1, vDSP_Length(size))
                }
                real.withUnsafeMutableBufferPointer { realBuffer in
                    imag.withUnsafeMutableBufferPointer { imagBuffer in
                        var split = DSPSplitComplex(realp: realBuffer.baseAddress!, imagp: imagBuffer.baseAddress!)
                        scratch.withUnsafeBytes {
                            vDSP_ctoz($0.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, 8192)
                        }
                        vDSP_fft_zrip(setup, &split, 1, 14, FFTDirection(FFT_FORWARD))
                        vDSP_zvmags(&split, 1, &scratch, 1, 8192)
                    }
                }
                var bands = [Float]()
                bands.reserveCapacity(33)
                scratch.withUnsafeBufferPointer { powers in
                    for band in 0..<33 {
                        var power: Float = 0
                        let count = edges[band + 1] - edges[band]
                        vDSP_sve(powers.baseAddress! + edges[band], 1, &power, vDSP_Length(count))
                        bands.append(logf(max(power, 1e-8)))
                    }
                }
                if !previous.isEmpty {
                    var word: UInt32 = 0
                    for band in 0..<32 where bands[band] - bands[band + 1] > previous[band] - previous[band + 1] {
                        word |= 1 << band
                    }
                    guard words.count < SubbandFingerprint.maxFrames else { throw Failure.invalidAudio }
                    words.append(word)
                }
                previous = bands
                cursor += hop
            }
            if cursor > 0 { pcm.removeFirst(cursor) }
        }
        guard reader.status == .completed else { throw reader.error ?? Failure.invalidAudio }
        guard let firstPTS, firstPTS.isFinite else { throw Failure.invalidAudio }
        return (firstPTS, words)
    }

}
