import Foundation

/// The audio download cache, porting the semantics of the Flutter fork of
/// flutter_cache_manager_plus (docs/migration/01 §4.1, 05 §2.4/§5.5):
///
/// - Files live at `<Container>/Library/Caches/anycast_episode/` under
///   `UUIDv1 + mime-extension` names; the URL→file mapping lives ONLY in
///   `Library/Application Support/anycast_episode.db` (same schema, same
///   millisecond `touched`/`validTill` calibers — a rolled-back Flutter
///   build must keep recognizing what we write).
/// - LRU by OBJECT COUNT (default 10), not bytes. Cleanup is scheduled after
///   cache reads with a 10 s minimum interval, at most 100 rows per round:
///   ① rows beyond the capacity, oldest-`touched` first, and only when
///   untouched for more than one day; ② rows whose `validTill` has passed.
/// - No pause/resume for downloads (the fork had none); removing an entry
///   cancels an in-flight download, which is strictly no worse.
/// - `validTill` comes from HTTP cache headers (Date + Cache-Control
///   max-age) when present — the observed real-device value follows the
///   origin's `max-age`, not the 30-day default — else from the 30-day
///   stale period.
public actor EpisodeCacheStore {

    public struct Configuration: Sendable {
        public var cacheKey: String = "anycast_episode"
        /// 30 days (fork `_config_io.dart` default stalePeriod).
        public var stalePeriodMilliseconds: Int64 = 30 * 86_400_000
        /// Only capacity-evict rows untouched for more than one day.
        public var touchGraceMilliseconds: Int64 = 86_400_000
        /// Minimum spacing between cleanup rounds (fork cache_store).
        public var cleanupMinimumIntervalMilliseconds: Int64 = 10_000
        /// Rows per cleanup round (fork limit).
        public var cleanupBatchLimit = 100

        public init() {}
    }

    public enum DownloadError: Error, Equatable {
        case httpStatus(Int)
        case storageFailure
    }

    // MARK: - Dependencies

    private let meta: CacheMetaDatabase
    private let directory: URL
    private let sessionConfiguration: URLSessionConfiguration
    private let nowMilliseconds: @Sendable () -> Int64
    private let maxObjects: @Sendable () async -> Int
    private let configuration: Configuration

    private var inFlight: [String: Task<URL, Error>] = [:]
    private var automaticURL: String?
    private var protectedURL: String?
    private var retiringDownload: Task<URL, Error>?
    private var downloadGenerations: [String: UUID] = [:]

    public func cachedAudioFile(for url: String) async -> CachedAudioFile? {
        guard let file = await cachedFile(for: url) else { return nil }
        return CachedAudioFile(url: file)
    }

    private var lastCleanupAt: Int64 = 0  // epoch-ms zero: first read always schedules
    private var cleanupTask: Task<Void, Never>?

    public init(
        meta: CacheMetaDatabase,
        directory: URL,
        maxObjects: @escaping @Sendable () async -> Int,
        nowMilliseconds: @escaping @Sendable () -> Int64 = { Int64(Date().timeIntervalSince1970 * 1000) },
        protocolClasses: [AnyClass]? = nil,
        configuration: Configuration = Configuration()
    ) {
        self.meta = meta
        self.directory = directory
        self.maxObjects = maxObjects
        self.nowMilliseconds = nowMilliseconds
        self.configuration = configuration

        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        if let protocolClasses {
            configuration.protocolClasses = protocolClasses
        }
        self.sessionConfiguration = configuration
    }

    // MARK: - Read path (play: cache hit → local file)

    /// Cache lookup for playback (autoSet's `getFileFromCache`): on a hit,
    /// `touched` is refreshed (the LRU heartbeat). A missing file is a plain
    /// miss, never an error. The fork scheduled a cleanup round after EVERY
    /// database read, hit or miss (01 §4.1) — same here.
    public func cachedFile(for url: String) async -> URL? {
        defer { scheduleCleanup() }
        guard let row = await meta.entry(forURL: url) else { return nil }
        guard let name = row.relativePath else { return nil }
        let fileURL = directory.appendingPathComponent(name, isDirectory: false)
        guard Self.validCachedFile(fileURL, row: row) else { return nil }

        if let id = row._id {
            await meta.updateTouched(_id: id, toMilliseconds: nowMilliseconds())
        }
        return fileURL
    }

    /// URLs that currently resolve to a local file (startup state for the
    /// queue cards — CacheController.onInit equivalent). Reads the whole
    /// index, so it schedules a cleanup round like any other read.
    public func cachedURLs() async -> [String] {
        var urls: [String] = []
        for row in await meta.allRows() {
            guard let url = row.url, let name = row.relativePath else { continue }
            if Self.validCachedFile(directory.appendingPathComponent(name), row: row) {
                urls.append(url)
            }
        }
        scheduleCleanup()
        return urls
    }

    // MARK: - Download path (manual download + play-to-cache)

    @discardableResult
    public func startDownload(
        url: String,
        onProgress: @escaping @Sendable (Double?) -> Void = { _ in }
    ) -> Task<URL, Error> {
        if automaticURL == url { automaticURL = nil }
        return download(url: url, onProgress: onProgress)
    }

    public func selectPlayback(url: String?) async {
        protectedURL = url
        guard let previous = automaticURL, previous != url else { return }
        automaticURL = nil
        retiringDownload = inFlight.removeValue(forKey: previous)
        retiringDownload?.cancel()
        downloadGenerations[previous] = nil
    }

    public func automaticDownload(url: String, onProgress: @escaping @Sendable (Double?) -> Void) async -> Task<URL, Error> {
        guard protectedURL == url else { return Task { throw CancellationError() } }
        if let existing = inFlight[url] { return existing }
        automaticURL = url
        return download(url: url, after: retiringDownload, onProgress: onProgress)
    }

    private func download(url: String, after previous: Task<URL, Error>? = nil,
                          onProgress: @escaping @Sendable (Double?) -> Void) -> Task<URL, Error> {
        if let existing = inFlight[url] {
            return existing
        }
        let generation = UUID()
        downloadGenerations[url] = generation
        let task = Task { [weak self] in
            guard let self else { throw DownloadError.storageFailure }
            return try await self.performDownload(url: url, generation: generation, after: previous, onProgress: onProgress)
        }
        inFlight[url] = task
        return task
    }

    private func finished(url: String, generation: UUID) {
        guard downloadGenerations[url] == generation else { return }
        if automaticURL == url { automaticURL = nil }
        inFlight[url] = nil
        downloadGenerations[url] = nil
    }

    private func checkDownload(url: String, generation: UUID) throws {
        try Task.checkCancellation()
        guard downloadGenerations[url] == generation else { throw CancellationError() }
    }

    /// The download itself: a `URLSessionDownloadTask` (streamed to disk by
    /// the system — no whole-file memory footprint), moved into place on
    /// completion, indexed in the meta DB, then cleanup is scheduled.
    private func performDownload(
        url: String,
        generation: UUID,
        after previous: Task<URL, Error>?,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async throws -> URL {
        defer { finished(url: url, generation: generation) }
        _ = await previous?.result
        try checkDownload(url: url, generation: generation)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let existingRow = await meta.entry(forURL: url)

        guard let requestURL = URL(string: url) else {
            throw DownloadError.storageFailure
        }
        try checkDownload(url: url, generation: generation)
        var request = URLRequest(url: requestURL)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let row = existingRow, let name = row.relativePath,
           Self.validCachedFile(directory.appendingPathComponent(name), row: row) {
            if protectedURL == url { return directory.appendingPathComponent(name) }
            if let eTag = row.eTag { request.setValue(eTag, forHTTPHeaderField: "If-None-Match") }
        }

        let outcome = try await Self.runDownload(
            configuration: sessionConfiguration,
            request: request,
            onProgress: onProgress
        )

        defer { try? FileManager.default.removeItem(at: outcome.fileLocation) }
        try checkDownload(url: url, generation: generation)

        guard let length = try Self.validateDownload(response: outcome.response, file: outcome.fileLocation) else {
            guard var row = existingRow, let name = row.relativePath else { throw DownloadError.httpStatus(304) }
            let fileURL = directory.appendingPathComponent(name, isDirectory: false)
            guard Self.validCachedFile(fileURL, row: row) else { throw DownloadError.httpStatus(304) }
            row.touched = nowMilliseconds()
            row.validTill = Self.validTill(response: outcome.response, now: nowMilliseconds(),
                                          stalePeriod: configuration.stalePeriodMilliseconds)
            await meta.upsert(row: row)
            try checkDownload(url: url, generation: generation)
            onProgress(1)
            scheduleCleanup()
            return fileURL
        }

        let contentType = outcome.response.value(forHTTPHeaderField: "Content-Type")
        let fileName = UUIDv1.generate(nowMilliseconds: nowMilliseconds()) + Self.fileExtension(forContentType: contentType)
        let finalURL = directory.appendingPathComponent(fileName, isDirectory: false)

        try checkDownload(url: url, generation: generation)

        try? FileManager.default.removeItem(at: finalURL)
        do {
            try FileManager.default.moveItem(at: outcome.fileLocation, to: finalURL)
        } catch {
            throw DownloadError.storageFailure
        }

        await meta.upsert(row: CacheMetaDatabase.CacheObjectRow(
            _id: nil,
            url: url,
            key: url,
            relativePath: fileName,
            eTag: outcome.response.value(forHTTPHeaderField: "ETag"),
            validTill: Self.validTill(response: outcome.response, now: nowMilliseconds(),
                                      stalePeriod: configuration.stalePeriodMilliseconds),
            touched: nowMilliseconds(),
            length: length
        ))
        do {
            guard await meta.entry(forURL: url)?.relativePath == fileName else { throw DownloadError.storageFailure }
            try checkDownload(url: url, generation: generation)
        } catch {
            try? FileManager.default.removeItem(at: finalURL)
            await meta.delete(url: url, matching: fileName)
            throw error
        }
        if let old = existingRow?.relativePath, old != fileName {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(old))
        }
        onProgress(1)
        scheduleCleanup()
        return finalURL
    }

    static func validateDownload(response: HTTPURLResponse, file: URL) throws -> Int64? {
        guard response.value(forHTTPHeaderField: "Content-Range") == nil else { throw DownloadError.storageFailure }
        if response.statusCode == 304 { return nil }
        guard response.statusCode == 200 else { throw DownloadError.httpStatus(response.statusCode) }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.int64Value, size > 0 else {
            throw DownloadError.storageFailure
        }
        let encoding = response.value(forHTTPHeaderField: "Content-Encoding")?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isIdentityEncoded = encoding == nil || encoding == "" || encoding == "identity"
        if isIdentityEncoded {
            if let rawLength = response.value(forHTTPHeaderField: "Content-Length") {
                let trimmed = rawLength.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, trimmed.utf8.allSatisfy({ (48...57).contains($0) }),
                      let expected = Int64(trimmed), expected > 0, expected == size else {
                    throw DownloadError.storageFailure
                }
            }
            if response.expectedContentLength >= 0, response.expectedContentLength != size {
                throw DownloadError.storageFailure
            }
        }
        return size
    }

    private static func validCachedFile(_ file: URL, row: CacheMetaDatabase.CacheObjectRow) -> Bool {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: file.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = (attributes[.size] as? NSNumber)?.int64Value, size > 0 else { return false }
        if let expected = row.length {
            return expected > 0 && size == expected
        }
        return true
    }

    /// One download through the system streaming path. The delegate moves
    /// the system's temporary file somewhere stable before the continuation
    /// resumes (iOS deletes it otherwise).
    private struct DownloadOutcome: Sendable {
        var response: HTTPURLResponse
        var fileLocation: URL
    }

    private static func runDownload(
        configuration: URLSessionConfiguration,
        request: URLRequest,
        onProgress: @escaping @Sendable (Double?) -> Void
    ) async throws -> DownloadOutcome {
        let cancellation = DownloadCancellation()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let delegate = DownloadDelegate(continuation: continuation, onProgress: onProgress)
                let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
                delegate.finish = { [weak session] in session?.finishTasksAndInvalidate() }
                let task = session.downloadTask(with: request)
                cancellation.start(task)
            }
        } onCancel: {
            cancellation.cancel()
        }
    }

    private final class DownloadCancellation: @unchecked Sendable {
        private let lock = NSLock()
        private var task: URLSessionTask?
        private var cancelled = false

        func start(_ download: URLSessionTask) {
            lock.withLock {
                task = download
                if cancelled { download.cancel() } else { download.resume() }
            }
        }

        func cancel() {
            lock.withLock {
                cancelled = true
                task?.cancel()
            }
        }
    }

    private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        let continuation: CheckedContinuation<DownloadOutcome, any Error>
        let onProgress: @Sendable (Double?) -> Void
        var finish: (() -> Void)?

        init(continuation: CheckedContinuation<DownloadOutcome, any Error>,
             onProgress: @escaping @Sendable (Double?) -> Void) {
            self.continuation = continuation
            self.onProgress = onProgress
        }

        private func done(_ resume: () -> Void) {
            resume()
            finish?()
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didWriteData bytesWritten: Int64,
            totalBytesWritten: Int64,
            totalBytesExpectedToWrite: Int64
        ) {
            guard totalBytesExpectedToWrite > 0 else { return }
            onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didFinishDownloadingTo location: URL
        ) {
            // Park the file outside the system's cleanup scope.
            let parked = FileManager.default.temporaryDirectory
                .appendingPathComponent("anycast-dl-\(UUID().uuidString)")
            do {
                try? FileManager.default.removeItem(at: parked)
                try FileManager.default.moveItem(at: location, to: parked)
            } catch {
                done { continuation.resume(throwing: DownloadError.storageFailure) }
                return
            }
            guard let response = downloadTask.response as? HTTPURLResponse else {
                try? FileManager.default.removeItem(at: parked)
                done { continuation.resume(throwing: DownloadError.storageFailure) }
                return
            }
            done { continuation.resume(returning: DownloadOutcome(response: response, fileLocation: parked)) }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
            guard let error else { return } // success path resumed in didFinishDownloadingTo
            done { continuation.resume(throwing: error) }
        }
    }

    // MARK: - Removal (K3 cascade: deleting a queue entry deletes its cache)

    /// Cancels any in-flight download for `url`, deletes the file and the
    /// meta row.
    public func remove(url: String) async {
        inFlight[url]?.cancel()
        if automaticURL == url {
            retiringDownload = inFlight[url]
            automaticURL = nil
        }
        inFlight[url] = nil
        downloadGenerations[url] = nil
        if let row = await meta.entry(forURL: url), let name = row.relativePath {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            await meta.delete(url: url, matching: name)
        } else if inFlight[url] == nil {
            await meta.delete(forURL: url)
        }
    }

    public func discard(url: String, file: CachedAudioFile) async {
        guard let row = await meta.entry(forURL: url), let name = row.relativePath,
              directory.appendingPathComponent(name) == file.url, file.isCurrent else { return }
        try? FileManager.default.removeItem(at: file.url)
        await meta.delete(url: url, matching: name)
    }

    // MARK: - Settings: space used and clearing

    /// Bytes the cached audio files take on disk (files the index points at
    /// and that still exist).
    public func cachedBytes() async -> Int64 {
        var total: Int64 = 0
        for row in await meta.allRows() {
            guard let name = row.relativePath else { continue }
            let path = directory.appendingPathComponent(name).path
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { continue }
            total += (attributes[.size] as? NSNumber)?.int64Value ?? 0
        }
        return total
    }

    /// Deletes every cached audio file and its index row except those whose
    /// URL is in `keeping` and any download still in flight. Cached audio is
    /// reconstructible (the episode downloads again when played). Returns
    /// how many entries were removed.
    @discardableResult
    public func clearCached(keeping urls: Set<String>) async -> Int {
        var removed = 0
        for row in await meta.allRows() {
            if let url = row.url, urls.contains(url) || protectedURL == url || inFlight[url] != nil { continue }
            await deleteRow(row)
            removed += 1
        }
        return removed
    }

    // MARK: - LRU cleanup (fork cache_store semantics)

    private func scheduleCleanup() {
        let now = nowMilliseconds()
        guard now - lastCleanupAt >= configuration.cleanupMinimumIntervalMilliseconds else { return }
        lastCleanupAt = now
        cleanupTask = Task { await self.cleanupOnce() }
    }

    /// One cleanup round — public so tests (and a future settings UI) can
    /// force it deterministically.
    public func cleanupOnce() async {
        let now = nowMilliseconds()
        let capacity = await maxObjects()
        var deletedIDs = Set<Int64>()

        // ① Over capacity: drop the OLDEST (count − capacity) rows — in
        //   touched-ASC order that is the list's HEAD. `suffix` here would
        //   evict the newest; that inversion survived the first review.
        let ordered = await meta.rowsOrderedByTouched()
        if ordered.count > capacity {
            let overflowCount = ordered.count - capacity
            let candidates = ordered.prefix(overflowCount)
                .filter { row in
                    guard let touched = row.touched else { return false }
                    return now - touched > configuration.touchGraceMilliseconds
                }
                .prefix(configuration.cleanupBatchLimit)
            for row in candidates {
                await deleteRow(row)
                if let id = row._id { deletedIDs.insert(id) }
            }
        }

        // ② Past validTill (the 30-day stale period, or the origin's own
        //   max-age): the same per-round cap applies.
        let stale = await meta.allRows()
            .filter { row in
                guard let validTill = row.validTill else { return false }
                return validTill < now
            }
            .filter { row in
                row._id.map { !deletedIDs.contains($0) } ?? true
            }
            .prefix(configuration.cleanupBatchLimit)
        for row in stale {
            await deleteRow(row)
        }
    }

    private func deleteRow(_ row: CacheMetaDatabase.CacheObjectRow) async {
        if let url = row.url {
            guard protectedURL != url, inFlight[url] == nil else { return }
        }
        if let name = row.relativePath {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
        if let url = row.url, let name = row.relativePath {
            await meta.delete(url: url, matching: name)
        } else if let id = row._id {
            await meta.delete(_id: id)
        } else if let url = row.url {
            await meta.delete(forURL: url)
        }
    }

    // MARK: - Name / expiry helpers

    /// `validTill` from HTTP cache headers when the origin states a max-age
    /// (the real-device fixture follows `Cache-Control: max-age=604800`),
    /// else `now + stalePeriod`.
    static func validTill(response: HTTPURLResponse, now: Int64, stalePeriod: Int64) -> Int64 {
        let maxAgeMilliseconds: Int64? = response.value(forHTTPHeaderField: "Cache-Control")?
            .split(separator: ",")
            .compactMap { part -> Int64? in
                let trimmed = part.trimmingCharacters(in: .whitespaces)
                guard trimmed.lowercased().hasPrefix("max-age=") else { return nil }
                return Int64(trimmed.dropFirst("max-age=".count)) .map { $0 * 1000 }
            }
            .first
        guard let maxAge = maxAgeMilliseconds else { return now + stalePeriod }
        if let date = response.value(forHTTPHeaderField: "Date").flatMap({ Self.parseHTTPDate($0) }) {
            return date + maxAge
        }
        return now + maxAge
    }

    static func parseHTTPDate(_ string: String) -> Int64? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        guard let date = formatter.date(from: string) else { return nil }
        return Int64(date.timeIntervalSince1970 * 1000)
    }

    /// Content-Type → extension (fork mime_converter): known audio types by
    /// table, `application/octet-stream` → `.bin`, anything else falls back
    /// to `.<subtype>` (observed on real data: an `.m4a` URL served as
    /// audio/mp4 is stored as `.mp4`).
    static func fileExtension(forContentType contentType: String?) -> String {
        guard let contentType,
              let mime = contentType.split(separator: ";").first?
                  .trimmingCharacters(in: .whitespaces).lowercased(),
              !mime.isEmpty
        else { return ".bin" }
        let known: [String: String] = [
            "audio/mpeg": ".mp3",
            "audio/mp3": ".mp3",
            "audio/mp4": ".mp4",
            "audio/x-m4a": ".m4a",
            "audio/m4a": ".m4a",
            "audio/aac": ".aac",
            "audio/aacp": ".aac",
            "audio/x-aac": ".aac",
            "audio/ogg": ".ogg",
            "audio/opus": ".opus",
            "audio/wav": ".wav",
            "audio/x-wav": ".wav",
            "audio/x-mpegurl": ".m3u8",
            "video/mp4": ".mp4",
        ]
        if let ext = known[mime] { return ext }
        if mime == "application/octet-stream" { return ".bin" }
        let subType = mime.split(separator: "/").last.map { ".\($0)" } ?? ".bin"
        return subType
    }
}

// MARK: - UUID v1

/// Time-based UUID generation matching the fork's file-name convention
/// (`Uuid().v1()`). The values themselves are opaque — everything resolves
/// through the meta DB — but the shape stays v1 (version nibble 1,
/// RFC-4122 variant) so natively-written names are indistinguishable from
/// the shipped app's.
enum UUIDv1 {
    /// 100-ns intervals between 1582-10-15 (Gregorian start) and 1970-01-01.
    private static let gregorianOffset: Int64 = 0x01B2_1DD2_1381_4000

    static func generate(nowMilliseconds: Int64, node: UInt64? = nil) -> String {
        let ticks = nowMilliseconds * 10_000 + gregorianOffset
        let timeLow = UInt32(truncatingIfNeeded: ticks & 0xFFFF_FFFF)
        let timeMid = UInt16(truncatingIfNeeded: (ticks >> 32) & 0xFFFF)
        let timeHi = UInt16(truncatingIfNeeded: (ticks >> 48) & 0x0FFF) | (1 << 12)
        let clockSequence: UInt16
        var nodeValue: UInt64
        if let node {
            clockSequence = UInt16(truncatingIfNeeded: node >> 48)
            nodeValue = node & 0xFFFF_FFFF_FFFF
        } else {
            clockSequence = UInt16.random(in: 0...0x3FFF)
            nodeValue = UInt64.random(in: 0...0xFFFF_FFFF_FFFF) | (UInt64(1) << 40) // multicast bit
        }
        let variant = (clockSequence & 0x3FFF) | 0x8000

        func hex(_ value: some FixedWidthInteger, _ width: Int) -> String {
            let digits = String(value, radix: 16, uppercase: false)
            return String(repeating: "0", count: max(0, width - digits.count)) + digits
        }
        return "\(hex(timeLow, 8))-\(hex(timeMid, 4))-\(hex(timeHi, 4))"
            + "-\(hex(variant, 4))-\(hex(nodeValue, 12))"
    }
}
