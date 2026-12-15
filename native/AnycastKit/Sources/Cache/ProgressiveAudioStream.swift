import Foundation
import Darwin

public enum PlaybackAudioSource: Sendable {
    case file(CachedAudioFile)
    case progressive(ProgressiveAudioHandle)
    case direct(URL)
    case invalid
}

/// All mutable producer state lives on the session's serial I/O queue. Readers use
/// pread on the pinned inode and never move the writer's cursor.
public final class ProgressiveAudioHandle: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    public let id = UUID()
    public let originalURL: URL
    static let processPrefix = UUID().uuidString + "-"
    let staging: URL
    private let io = DispatchQueue(label: "anycast.audio.spool")
    private var writer: FileHandle?
    private var reader: FileHandle?
    private var response: HTTPURLResponse?
    private var continuation: CheckedContinuation<Outcome, Error>?
    private var transfer: URLSessionDataTask?
    private var cancelled = false
    private var state = Snapshot()
    private var observers: [UUID: @Sendable (Snapshot) -> Void] = [:]
    private var progress: [@Sendable (Double?) -> Void] = []
    private var fraction: Double?
    private var committed = false
    private var probe = Data()
    private var format: Format?
    private let invalid = EpisodeCacheStore.DownloadError.storageFailure

    struct Snapshot: Sendable {
        var uti: String?
        var length: Int64 = 0
        var written: Int64 = 0
        var complete = false
        var error: Error?
    }

    struct Outcome: Sendable {
        let response: HTTPURLResponse
        let suffix: String
    }

    init(url: URL, directory: URL) {
        originalURL = url
        staging = directory.appending(path: ".staging/\(Self.processPrefix)\(id).part")
    }

    // Bound by the cache actor before a handle escapes its reservation.
    private let lock = NSLock()
    private var result: Task<URL, Error>?
    func bind(_ task: Task<URL, Error>) { lock.withLock { result = task } }

    public func awaitCommit() async throws -> CachedAudioFile {
        guard let task = lock.withLock({ result }), let file = try await CachedAudioFile(url: task.value) else {
            throw invalid
        }
        return file
    }

    func observe(_ callback: @escaping @Sendable (Snapshot) -> Void) -> UUID {
        let token = UUID()
        io.async {
            self.observers[token] = callback
            callback(self.state)
        }
        return token
    }

    func detach(_ token: UUID) { io.async { self.observers[token] = nil } }

    public func onProgress(_ callback: @escaping @Sendable (Double?) -> Void) {
        io.async {
            if !self.committed { self.progress.append(callback) }
            callback(self.fraction)
        }
    }

    func finishCommit() {
        io.sync {
            committed = true
            fraction = 1
            progress.forEach { $0(1) }
            progress.removeAll()
        }
    }

    private func publish() { observers.values.forEach { $0(state) } }

    func read(offset: Int64, count: Int) throws -> Data {
        guard let reader, offset >= 0, count > 0, count <= 128 * 1024 else { throw invalid }
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { bytes in
            var cursor = 0
            while cursor < count {
                let n = pread(reader.fileDescriptor, bytes.baseAddress! + cursor, count - cursor, offset + Int64(cursor))
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { throw invalid }
                cursor += n
            }
        }
        return data
    }

    // A commit can win the gap between the playback lookup and the producer's own lookup.
    // Publish a complete readable resource even if the loader has already attached.
    func adopt(_ url: URL, expectedLength: Int64?) throws {
        try io.sync {
            let file = try FileHandle(forReadingFrom: url)
            var info = stat()
            guard fstat(file.fileDescriptor, &info) == 0, info.st_size > 0,
                  expectedLength == nil || expectedLength == info.st_size,
                  let format = Format(rawValue: url.pathExtension.lowercased()) else { throw invalid }
            reader = file
            state = Snapshot(uti: format.uti, length: info.st_size, written: info.st_size, complete: true)
            publish()
        }
    }

    func run(configuration: URLSessionConfiguration, request: URLRequest) async throws -> Outcome {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                io.async {
                    self.continuation = continuation
                    do {
                        guard !self.cancelled else { throw CancellationError() }
                        let fd = open(self.staging.path, O_CREAT | O_EXCL | O_WRONLY, 0o600)
                        guard fd >= 0 else { throw self.invalid }
                        self.writer = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
                        self.reader = try FileHandle(forReadingFrom: self.staging)
                        let queue = OperationQueue()
                        queue.maxConcurrentOperationCount = 1
                        queue.underlyingQueue = self.io
                        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: queue)
                        self.transfer = session.dataTask(with: request)
                        self.transfer?.resume()
                        session.finishTasksAndInvalidate()
                    } catch { self.fail(error) }
                }
            }
        } onCancel: {
            self.io.async {
                self.cancelled = true
                self.fail(CancellationError())
            }
        }
    }

    func failBeforeEOF(_ error: Error) {
        io.async { if !self.state.complete { self.fail(error) } }
    }

    private func fail(_ error: Error) {
        transfer?.cancel()
        transfer = nil
        writer = nil
        state.error = error
        publish()
        continuation?.resume(throwing: error)
        continuation = nil
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                           completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse, http.value(forHTTPHeaderField: "Content-Range") == nil else {
            completionHandler(.cancel)
            fail(invalid)
            return
        }
        self.response = http
        if http.statusCode == 304 {
            completionHandler(.allow)
            return
        }
        guard http.statusCode == 200 else {
            completionHandler(.cancel)
            fail(EpisodeCacheStore.DownloadError.httpStatus(http.statusCode))
            return
        }
        let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
        let raw = http.value(forHTTPHeaderField: "Content-Length")?.trimmingCharacters(in: .whitespaces)
        let length = raw.map { Int64($0) ?? -1 } ?? http.expectedContentLength
        if encoding == "" || encoding == "identity", length > 0,
           raw?.utf8.allSatisfy({ (48...57).contains($0) }) != false,
           http.expectedContentLength < 0 || length == http.expectedContentLength,
           http.value(forHTTPHeaderField: "Transfer-Encoding") == nil {
            state.length = length
        } else {
            // A manual download can still validate at EOF, but AVPlayer needs a fixed byte timeline.
            state.error = invalid
            publish()
        }
        completionHandler(.allow)
    }

    public func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard let writer, let response, continuation != nil else { return }
        do {
            if state.length > 0, Int64(data.count) > state.length - state.written { throw invalid }
            try writer.write(contentsOf: data)
            state.written += Int64(data.count)
            if format == nil {
                // Skip arbitrarily long leading whitespace without retaining it. Keep partial BOM bytes across chunks.
                var bytes = data[...]
                while !bytes.isEmpty && probe.count < 16 {
                    let byte = bytes.removeFirst()
                    if probe.isEmpty && (byte == 32 || (9...13).contains(byte)) { continue }
                    probe.append(byte)
                    if probe.elementsEqual([0xef, 0xbb, 0xbf]) { probe.removeAll(keepingCapacity: true) }
                }
                guard probe.count >= 16 || state.written == state.length else { return }
                try resolveFormat(response)
            }
            publish()
            if state.length > 0 {
                let value = min(0.999, Double(state.written) / Double(state.length))
                if fraction == nil || value - (fraction ?? 0) >= 0.001 {
                    fraction = value
                    progress.forEach { $0(value) }
                }
            }
        } catch { fail(error) }
    }

    public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let continuation else { return }
        transfer = nil
        do {
            if let error { throw error }
            try writer?.close()
            writer = nil
            guard let response, let reader else { throw invalid }
            if response.statusCode == 200 {
                if format == nil { try resolveFormat(response) }
                var info = stat()
                guard fstat(reader.fileDescriptor, &info) == 0, info.st_size == state.written,
                      try EpisodeCacheStore.validateDownload(response: response, file: staging) == state.written
                else { throw invalid }
                state.complete = true
            } else { state.error = invalid }
            publish()
            self.continuation = nil
            continuation.resume(returning: Outcome(response: response, suffix: format?.suffix ?? ""))
        } catch { fail(error) }
    }

    private enum Format: String {
        case mp3, mp4, m4a, aac, wav, flac, aiff, caf
        var suffix: String { "." + rawValue }
        var uti: String {
            switch self {
            case .mp3: "public.mp3"
            case .mp4, .m4a: "public.mpeg-4-audio"
            case .aac: "public.aac-audio"
            case .wav: "com.microsoft.waveform-audio"
            case .flac: "org.xiph.flac"
            case .aiff: "public.aiff-audio"
            case .caf: "com.apple.coreaudio-format"
            }
        }
    }

    private func resolveFormat(_ response: HTTPURLResponse) throws {
        let mime = response.mimeType?.lowercased() ?? ""
        let text = String(decoding: probe, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !probe.isEmpty, !text.hasPrefix("<"), !text.hasPrefix("#EXTM3U") else { throw invalid }
        if mime == "video/mp4" || mime == "application/mp4" {
            format = .mp4
        } else if mime == "application/octet-stream" || mime == "binary/octet-stream" || mime.isEmpty {
            let ext = response.url?.pathExtension.lowercased() ?? ""
            if probe.starts(with: "ID3".utf8) { format = .mp3 }
            else if probe.count >= 2, probe[0] == 255, probe[1] & 0xe0 == 0xe0 {
                format = probe[1] & 0xf6 == 0xf0 ? .aac : .mp3
            } else if probe.count >= 12, probe[4..<8].elementsEqual("ftyp".utf8),
                      ["M4A ", "M4B ", "mp42", "isom", "mp41", "iso2", "dash", "qt  "].contains(String(decoding: probe[8..<12], as: UTF8.self)) {
                format = ext == "mp4" ? .mp4 : .m4a
            } else if probe.starts(with: "RIFF".utf8), probe.dropFirst(8).starts(with: "WAVE".utf8) { format = .wav }
            else if probe.starts(with: "fLaC".utf8) { format = .flac }
        } else if mime.hasPrefix("audio/") {
            format = Format(rawValue: String(EpisodeCacheStore.fileExtension(forContentType: mime).dropFirst()))
        }
        guard let format else { throw invalid }
        state.uti = format.uti
    }
}
