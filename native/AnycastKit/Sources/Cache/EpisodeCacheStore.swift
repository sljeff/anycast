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
        case offlineSimulated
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
    private var handles: [String: ProgressiveAudioHandle] = [:]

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
        let staging = directory.appending(path: ".staging")
        // All stores in this process share ownership. Only sweep abandoned producer files.
        for file in (try? FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: [.isRegularFileKey])) ?? []
        where file.pathExtension == "part" && !file.lastPathComponent.hasPrefix(ProgressiveAudioHandle.processPrefix) {
            if (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true {
                try? FileManager.default.removeItem(at: file)
            }
        }
        try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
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

    public func playbackSource(for url: String) async -> PlaybackAudioSource {
        guard let remote = URL(string: url) else { return .invalid }
        if let file = await cachedAudioFile(for: url), file.isCurrent { return .file(file) }
        #if DEBUG
        // Offline acceptance simulation: a cache miss stays a remote source
        // that the engine rejects, instead of starting a new download.
        if E2ELaunch.isOffline { return .direct(remote) }
        #endif
        return reservePlaybackAfterMiss(url: url, remote: remote)
    }

    // A miss is only a hint. The producer rechecks disk before making its request.
    func reservePlaybackAfterMiss(url: String, remote: URL) -> PlaybackAudioSource {
        guard protectedURL == url, ["http", "https"].contains(remote.scheme?.lowercased()) else { return .direct(remote) }
        if let handle = handles[url] { return .progressive(handle) }
        automaticURL = url
        _ = download(url: url, after: retiringDownload, onProgress: { _ in })
        guard let handle = handles[url] else { return .direct(remote) }
        return .progressive(handle)
    }

    public func selectPlayback(url: String?) async {
        protectedURL = url
        guard let previous = automaticURL, previous != url, let id = handles[previous]?.id else { return }
        await cancelAutomatic(url: previous, producerID: id)
    }

    public func cancelAutomatic(url previous: String, producerID: UUID) async {
        guard automaticURL == previous, handles[previous]?.id == producerID else { return }
        automaticURL = nil
        retiringDownload = inFlight.removeValue(forKey: previous)
        retiringDownload?.cancel()
        handles[previous] = nil
    }

    public func automaticDownload(url: String, onProgress: @escaping @Sendable (Double?) -> Void) async -> Task<URL, Error> {
        guard protectedURL == url else { return Task { throw CancellationError() } }
        if let existing = inFlight[url] { handles[url]?.onProgress(onProgress); return existing }
        automaticURL = url
        return download(url: url, after: retiringDownload, onProgress: onProgress)
    }

    private func download(url: String, after previous: Task<URL, Error>? = nil,
                          onProgress: @escaping @Sendable (Double?) -> Void) -> Task<URL, Error> {
        #if DEBUG
        // Offline acceptance simulation: no new remote download may start;
        // cached local files remain served by the read path.
        if E2ELaunch.isOffline {
            return Task { throw DownloadError.offlineSimulated }
        }
        #endif
        if let existing = inFlight[url] {
            handles[url]?.onProgress(onProgress)
            return existing
        }
        guard let remote = URL(string: url) else { return Task { throw DownloadError.storageFailure } }
        let handle = ProgressiveAudioHandle(url: remote, directory: directory)
        handles[url] = handle
        handle.onProgress(onProgress)
        let task = Task {
            defer { finished(url: url, generation: handle.id) }
            do {
                let file = try await performDownload(url: url, handle: handle, after: previous)
                handle.finishCommit()
                return file
            } catch {
                handle.failBeforeEOF(error)
                throw error
            }
        }
        handle.bind(task)
        inFlight[url] = task
        return task
    }

    private func finished(url: String, generation: UUID) {
        guard handles[url]?.id == generation else { return }
        if automaticURL == url { automaticURL = nil }
        inFlight[url] = nil
        handles[url] = nil
    }

    private func checkDownload(url: String, generation: UUID) throws {
        try Task.checkCancellation()
        guard handles[url]?.id == generation else { throw CancellationError() }
    }

    private func performDownload(
        url: String, handle: ProgressiveAudioHandle, after previous: Task<URL, Error>?
    ) async throws -> URL {
        let generation = handle.id
        defer { try? FileManager.default.removeItem(at: handle.staging) }
        _ = await previous?.result
        try checkDownload(url: url, generation: generation)
        try? FileManager.default.createDirectory(at: handle.staging.deletingLastPathComponent(), withIntermediateDirectories: true)

        let existingRow = await meta.entry(forURL: url)

        guard let requestURL = URL(string: url) else {
            throw DownloadError.storageFailure
        }
        try checkDownload(url: url, generation: generation)
        var request = URLRequest(url: requestURL)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let row = existingRow, let name = row.relativePath,
           Self.validCachedFile(directory.appendingPathComponent(name), row: row) {
            if protectedURL == url {
                let file = directory.appendingPathComponent(name)
                try handle.adopt(file, expectedLength: row.length)
                return file
            }
            if let eTag = row.eTag { request.setValue(eTag, forHTTPHeaderField: "If-None-Match") }
        }

        let outcome = try await handle.run(configuration: sessionConfiguration, request: request)
        try checkDownload(url: url, generation: generation)

        guard let length = try Self.validateDownload(response: outcome.response, file: handle.staging) else {
            guard var row = existingRow, let name = row.relativePath else { throw DownloadError.httpStatus(304) }
            let fileURL = directory.appendingPathComponent(name, isDirectory: false)
            guard Self.validCachedFile(fileURL, row: row) else { throw DownloadError.httpStatus(304) }
            row.touched = nowMilliseconds()
            row.validTill = Self.validTill(response: outcome.response, now: nowMilliseconds(),
                                          stalePeriod: configuration.stalePeriodMilliseconds)
            await meta.upsert(row: row)
            try checkDownload(url: url, generation: generation)
            scheduleCleanup()
            return fileURL
        }

        let fileName = UUIDv1.generate(nowMilliseconds: nowMilliseconds()) + outcome.suffix
        let finalURL = directory.appendingPathComponent(fileName, isDirectory: false)

        try checkDownload(url: url, generation: generation)

        guard rename(handle.staging.path, finalURL.path) == 0 else { throw DownloadError.storageFailure }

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
        handles[url] = nil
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

    /// `validTill` uses the longer of the origin's `Cache-Control: max-age`
    /// and `now + stalePeriod` (30 days), so short DAI CDN `max-age` values
    /// (e.g. 1 hour) never evict a cached episode out from under the listener.
    static func validTill(response: HTTPURLResponse, now: Int64, stalePeriod: Int64) -> Int64 {
        let minimum = now + stalePeriod
        let maxAgeMilliseconds: Int64? = response.value(forHTTPHeaderField: "Cache-Control")?
            .split(separator: ",")
            .compactMap { part -> Int64? in
                let trimmed = part.trimmingCharacters(in: .whitespaces)
                guard trimmed.lowercased().hasPrefix("max-age=") else { return nil }
                return Int64(trimmed.dropFirst("max-age=".count)).map { $0 * 1000 }
            }
            .first
        guard let maxAge = maxAgeMilliseconds else { return minimum }
        let headerValidTill: Int64
        if let date = response.value(forHTTPHeaderField: "Date").flatMap({ Self.parseHTTPDate($0) }) {
            headerValidTill = date + maxAge
        } else {
            headerValidTill = now + maxAge
        }
        return max(headerValidTill, minimum)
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
