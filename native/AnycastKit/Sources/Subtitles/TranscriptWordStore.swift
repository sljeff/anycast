import Foundation
import zlib

/// File-backed gzipped JSON store for V2 word-level + paragraph transcripts
/// (`Application Support/Transcripts/<sha256>.json.gz`).
///
/// Storing the heavy word arrays outside SQLite keeps `anycast.db` compact
/// while preserving rollback-journal compatibility for legacy rows. Relative
/// filenames are stored in `subtitle.wordPayloadPath` so container UUID
/// changes across upgrades never break existing files.
public struct TranscriptWordStore: Sendable {

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    /// Writes `payload` as a standard RFC-1952 `.json.gz` file and returns the
    /// relative filename (`<episodeKey>.json.gz`) to store in SQLite.
    @concurrent
    public func save(_ payload: V2TranscriptPayload, forEnclosureURL url: String) async throws -> String {
        let key = APIClient.episodeKey(forEnclosureURL: url)
        let filename = "\(key).json.gz"
        let targetURL = directory.appendingPathComponent(filename)

        let rawJSON = try JSONEncoder().encode(payload)
        let compressed = try GzipCodec.compress(rawJSON)

        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try compressed.write(to: targetURL, options: .atomic)
        return filename
    }

    /// Loads and decodes the stored `.json.gz` payload for `relativePath`.
    /// Missing or unreadable files return `nil` so callers degrade cleanly to
    /// the line-level `subtitle` column.
    @concurrent
    public func load(relativePath: String) async -> V2TranscriptPayload? {
        guard let targetURL = safeURL(forRelativePath: relativePath),
              let compressed = try? Data(contentsOf: targetURL),
              let rawJSON = try? GzipCodec.decompress(compressed)
        else { return nil }
        return try? JSONDecoder().decode(V2TranscriptPayload.self, from: rawJSON)
    }

    /// Removes the `.json.gz` file if present; no-op when absent.
    @concurrent
    public func remove(relativePath: String) async {
        guard let targetURL = safeURL(forRelativePath: relativePath) else { return }
        try? FileManager.default.removeItem(at: targetURL)
    }

    /// Guards against path traversal if a database row carries an unexpected value.
    private func safeURL(forRelativePath relativePath: String) -> URL? {
        let trimmed = relativePath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              trimmed != ".",
              trimmed != ".."
        else { return nil }
        return directory.appendingPathComponent(trimmed)
    }
}

/// Minimal RFC-1952 gzip codec over Apple's built-in `zlib`.
enum GzipCodec {
    enum CodecError: Error {
        case initFailed(Int32)
        case processFailed(Int32)
    }

    static func compress(_ input: Data) throws -> Data {
        var stream = z_stream()
        let initStatus = deflateInit2_(
            &stream,
            Z_DEFAULT_COMPRESSION,
            Z_DEFLATED,
            MAX_WBITS + 16, // gzip header + trailer
            MAX_MEM_LEVEL,
            Z_DEFAULT_STRATEGY,
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else { throw CodecError.initFailed(initStatus) }
        defer { deflateEnd(&stream) }

        let chunkSize = 16_384
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        return try input.withUnsafeBytes { rawBuffer in
            stream.next_in = UnsafeMutablePointer<Bytef>(
                mutating: rawBuffer.bindMemory(to: Bytef.self).baseAddress
            )
            stream.avail_in = uInt(input.count)

            var status: Int32 = Z_OK
            repeat {
                let written = buffer.withUnsafeMutableBytes { outBuffer -> Int in
                    stream.next_out = outBuffer.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(chunkSize)
                    status = deflate(&stream, Z_FINISH)
                    return chunkSize - Int(stream.avail_out)
                }
                if written > 0 {
                    output.append(buffer, count: written)
                }
            } while status == Z_OK

            guard status == Z_STREAM_END else {
                throw CodecError.processFailed(status)
            }
            return output
        }
    }

    static func decompress(_ input: Data) throws -> Data {
        guard !input.isEmpty else { return Data() }
        var stream = z_stream()
        let initStatus = inflateInit2_(
            &stream,
            MAX_WBITS + 32, // auto-detect gzip or zlib header
            ZLIB_VERSION,
            Int32(MemoryLayout<z_stream>.size)
        )
        guard initStatus == Z_OK else { throw CodecError.initFailed(initStatus) }
        defer { inflateEnd(&stream) }

        let chunkSize = 16_384
        var output = Data()
        var buffer = [UInt8](repeating: 0, count: chunkSize)

        return try input.withUnsafeBytes { rawBuffer in
            stream.next_in = UnsafeMutablePointer<Bytef>(
                mutating: rawBuffer.bindMemory(to: Bytef.self).baseAddress
            )
            stream.avail_in = uInt(input.count)

            var status: Int32 = Z_OK
            repeat {
                let written = buffer.withUnsafeMutableBytes { outBuffer -> Int in
                    stream.next_out = outBuffer.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(chunkSize)
                    status = inflate(&stream, Z_NO_FLUSH)
                    return chunkSize - Int(stream.avail_out)
                }
                if written > 0 {
                    output.append(buffer, count: written)
                }
            } while status == Z_OK

            guard status == Z_STREAM_END else {
                throw CodecError.processFailed(status)
            }
            return output
        }
    }
}
