import Foundation

/// Consumes ordered `PlaybackSnapshot`s and records continuous audible
/// listening intervals as owner-scoped `ListeningSessionRow`s. All state
/// transitions are MainActor-serialized; database operations run through one
/// serial tail so checkpoints, finalization, clears, owner switches and
/// toggle-off barriers can never interleave.
@MainActor
public final class ListeningSessionCollector {

    public struct Configuration: Sendable {
        public var checkpointInterval: TimeInterval
        public var calendar: Calendar
        public var timeZone: TimeZone
        /// True when the configuration left the timezone at its default and
        /// the collector should follow the live system timezone instead of a
        /// zone captured at initialization.
        public var usesLiveTimeZone: Bool

        public init(
            checkpointInterval: TimeInterval = 30,
            calendar: Calendar = .current,
            timeZone: TimeZone? = nil,
            usesLiveTimeZone: Bool? = nil
        ) {
            self.checkpointInterval = checkpointInterval
            var resolvedCalendar = calendar
            if let timeZone { resolvedCalendar.timeZone = timeZone }
            self.calendar = resolvedCalendar
            self.timeZone = timeZone ?? resolvedCalendar.timeZone
            self.usesLiveTimeZone = usesLiveTimeZone
                ?? (timeZone == nil && calendar == Calendar.current)
        }
    }

    private struct EpisodeIdentity: Equatable {
        let enclosureUrl: String
        let episodeKey: String
        let rssFeedUrl: String?
        let showTitle: String
        let episodeTitle: String
        let artworkUrl: String?
        let durationMs: Int64?

        init?(_ snapshot: PlaybackEpisodeSnapshot?) {
            guard let snapshot,
                  let enclosure = ListeningSessionRow.validURLString(snapshot.enclosureURL)
            else { return nil }
            self.enclosureUrl = enclosure
            self.episodeKey = ListeningSessionRow.episodeKey(forEnclosureURL: enclosure)
            self.rssFeedUrl = ListeningSessionRow.validURLString(snapshot.rssFeedURL)
            self.showTitle = ListeningSessionRow.truncateUTF8(
                ListeningSessionRow.normalizedTitle(snapshot.showTitle, fallback: "Unknown Show"),
                maxBytes: ListeningSessionLimits.maxShowTitleBytes
            )
            self.episodeTitle = ListeningSessionRow.truncateUTF8(
                ListeningSessionRow.normalizedTitle(snapshot.episodeTitle, fallback: "Episode"),
                maxBytes: ListeningSessionLimits.maxEpisodeTitleBytes
            )
            self.artworkUrl = ListeningSessionRow.validURLString(snapshot.artworkURL)
            if let duration = snapshot.durationMilliseconds, duration > 0 {
                self.durationMs = duration
            } else {
                self.durationMs = nil
            }
        }

        var episodeDurationSeconds: Int? {
            guard let durationMs else { return nil }
            return max(0, Int(durationMs / 1_000))
        }
    }

    private enum Persistence: Equatable {
        case none
        case draft
        case finalized
    }

    private struct SliceBuilder {
        var id: String
        var startedAtMs: Int64
        var startedMono: TimeInterval
        var timezoneOffsetMinutes: Int
        var playbackRate: Double
        var startPositionMs: Int64
        /// Audible milliseconds for a closed fragment; nil for the active one.
        var audibleMs: Int64?
        var endWallMs: Int64?
        var endPositionMs: Int64?
        var completed: Bool
        var persistence: Persistence
    }

    private struct LogicalInterval {
        let episode: EpisodeIdentity
        let createdAtMs: Int64
        var slices: [SliceBuilder]
        var lastCheckpointAudibleMs: Int64
        var totalClosedAudibleMs: Int64
    }

    private struct ClosedRun {
        let ownerScope: String
        let episodeKey: String
        var lastRowID: String
        var completed: Bool
    }

    public let repository: ListeningSessionRepository
    private let nowWall: @MainActor () -> Date
    private let nowMonotonic: @MainActor () -> TimeInterval
    private let checkpointInterval: TimeInterval
    private let fixedCalendar: Calendar
    private let calendarProviderOverride: (@MainActor () -> Calendar)?
    private let timeZoneProvider: @MainActor () -> TimeZone
    private var lastObservedTimeZone: TimeZone
    nonisolated(unsafe) private var timeZoneObserverToken: NSObjectProtocol?

    public private(set) var ownerScope: String
    public private(set) var isEnabled: Bool
    public private(set) var currentClearGeneration: Int = 0
    public private(set) var isScopeGenerationBound = true
    public private(set) var isFrozen = false
    public var hasBoundScopeGeneration: Bool { isScopeGenerationBound }
    /// Called on the MainActor after a finalized row has been written and is
    /// pending upload.
    public var onFinalized: (@MainActor (ListeningSessionRow) -> Void)?

    private var logical: LogicalInterval?
    private var lastClosedRun: ClosedRun?
    private var lastSnapshot: PlaybackSnapshot?
    private var lastKnownPositionMs: Int64 = 0
    private var cachedDeviceId: String?
    private var checkpointTask: Task<Void, Never>?

    private var tail: Task<Void, Never>?

    public init(
        database: AppDatabase,
        ownerScope: String = "",
        isEnabled: Bool = true,
        clearGeneration: Int = 0,
        configuration: Configuration = Configuration(),
        calendar: Calendar? = nil,
        timeZone: TimeZone? = nil,
        timeZoneProvider: (@MainActor () -> TimeZone)? = nil,
        calendarProvider: (@MainActor () -> Calendar)? = nil,
        now: @escaping @MainActor () -> Date = Date.init,
        nowMonotonic: @escaping @MainActor () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        var resolved = configuration
        if let calendar {
            resolved.calendar = calendar
            if let timeZone { resolved.calendar.timeZone = timeZone }
            resolved.timeZone = timeZone ?? calendar.timeZone
        }
        if let timeZone {
            resolved.calendar.timeZone = timeZone
            resolved.timeZone = timeZone
        }
        self.repository = database.listeningSessionRepository()
        self.ownerScope = ownerScope
        self.isEnabled = isEnabled
        self.currentClearGeneration = max(0, clearGeneration)
        self.checkpointInterval = max(0.01, resolved.checkpointInterval)
        self.fixedCalendar = resolved.calendar
        self.calendarProviderOverride = calendarProvider
        let resolvedProvider: @MainActor () -> TimeZone
        if let timeZoneProvider {
            resolvedProvider = timeZoneProvider
        } else if let timeZone {
            resolvedProvider = { timeZone }
        } else if let calendar {
            let fixedZone = calendar.timeZone
            resolvedProvider = { fixedZone }
        } else if !resolved.usesLiveTimeZone {
            let fixedZone = resolved.timeZone
            resolvedProvider = { fixedZone }
        } else {
            // Production live default: follow system timezone updates
            // (autoupdatingCurrent), while honoring an explicit
            // NSTimeZone.default override (used by tests and any app default).
            let initialAutoOffset = TimeZone.autoupdatingCurrent.secondsFromGMT()
            resolvedProvider = {
                let autoupdating = TimeZone.autoupdatingCurrent
                let defaultZone = NSTimeZone.default as TimeZone
                let autoOffset = autoupdating.secondsFromGMT()
                let defaultOffset = defaultZone.secondsFromGMT()
                if autoOffset != initialAutoOffset, autoOffset != defaultOffset {
                    return autoupdating
                }
                return defaultZone
            }
        }
        self.timeZoneProvider = resolvedProvider
        self.lastObservedTimeZone = resolvedProvider()
        self.nowWall = now
        self.nowMonotonic = nowMonotonic
        let token = NotificationCenter.default.addObserver(
            forName: .NSSystemTimeZoneDidChange,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                MainActor.assumeIsolated {
                    self?.systemTimeZoneDidChange()
                }
            } else {
                Task { @MainActor [weak self] in
                    self?.systemTimeZoneDidChange()
                }
            }
        }
        self.timeZoneObserverToken = token
    }

    deinit {
        checkpointTask?.cancel()
        if let token = timeZoneObserverToken {
            NotificationCenter.default.removeObserver(token)
        }
    }

    private func calendar(for zone: TimeZone) -> Calendar {
        if let calendarProviderOverride {
            var calendar = calendarProviderOverride()
            calendar.timeZone = zone
            return calendar
        }
        var calendar = fixedCalendar
        calendar.timeZone = zone
        return calendar
    }

    private func currentCalendar() -> Calendar {
        calendar(for: currentTimeZone())
    }

    private func currentTimeZone() -> TimeZone {
        let zone = timeZoneProvider()
        lastObservedTimeZone = zone
        return zone
    }

    /// Splits the active slice cleanly at the instant the device timezone
    /// changes: any hour boundaries crossed in the PRIOR zone up to the
    /// switch instant are advanced first, then the old-zone fragment closes
    /// and a new-zone slice starts at the switch time.
    public func systemTimeZoneDidChange() {
        let newZone = timeZoneProvider()
        let oldZone = lastObservedTimeZone
        guard !isFrozen, isEnabled, isScopeGenerationBound,
              let interval = logical, !interval.slices.isEmpty
        else {
            lastObservedTimeZone = newZone
            return
        }
        let mono = nowMonotonic()
        let wall = nowWall()
        let oldCalendar = calendar(for: oldZone)
        advanceSplits(
            atMono: mono,
            wall: wall,
            timeZoneOverride: oldZone,
            calendarOverride: oldCalendar
        )
        guard let updated = logical, !updated.slices.isEmpty else {
            lastObservedTimeZone = newZone
            return
        }
        let rate = currentSlice(updated).playbackRate
        splitAtTransition(
            atMono: mono,
            wall: wall,
            newRate: rate,
            positionMs: lastKnownPositionMs,
            advanceBoundaries: false
        )
        lastObservedTimeZone = newZone
    }

    /// Reads the persisted generation for `scope` and binds collection to it
    /// before any write may occur.
    @discardableResult
    public func bindScopeGeneration(_ generation: Int, for scope: String) async -> Bool {
        guard ownerScope == scope else {
            await flush()
            return false
        }
        currentClearGeneration = max(0, generation)
        isScopeGenerationBound = true
        let mono = nowMonotonic()
        let wall = nowWall()
        resumeIfCurrentlyAudible(mono: mono, wall: wall)
        await flush()
        return true
    }

    // MARK: - Serial queue

    private func enqueue(_ operation: @escaping @MainActor () async -> Void) {
        let previous = tail
        tail = Task { @MainActor in
            await previous?.value
            await operation()
        }
    }

    private func enqueueBarrier() -> Task<Void, Never> {
        let previous = tail
        let task: Task<Void, Never> = Task { @MainActor in
            await previous?.value
            return ()
        }
        tail = task
        return task
    }

    /// Awaits every queued database write.
    public func flush() async {
        await enqueueBarrier().value
    }

    /// Loads the persisted per-install device id, statistics opt-in flag and
    /// this scope's clear generation before collection may write rows.
    public func prepare() async {
        isScopeGenerationBound = false
        let deviceId = try? await repository.deviceId()
        if let deviceId { cachedDeviceId = deviceId }
        if let enabled = try? await repository.isStatisticsEnabled() {
            isEnabled = enabled
        }
        let scope = ownerScope
        if let generation = try? await repository.clearGeneration(ownerScope: scope) {
            await bindScopeGeneration(generation, for: scope)
        }
    }

    public func currentDeviceId() -> String {
        if let cachedDeviceId { return cachedDeviceId }
        let created = UUID().uuidString.lowercased()
        cachedDeviceId = created
        return created
    }

    // MARK: - Playback stream

    public func handle(_ snapshot: PlaybackSnapshot) {
        lastSnapshot = snapshot
        guard !isFrozen, isEnabled, isScopeGenerationBound else { return }
        let mono = nowMonotonic()
        let wall = nowWall()
        let previousPositionMs = lastKnownPositionMs
        if snapshot.reason != .episodeChanged {
            lastKnownPositionMs = snapshot.positionMilliseconds
        } else {
            lastKnownPositionMs = snapshot.positionMilliseconds
        }

        // A due 30-second checkpoint is flushed before this transition so a
        // pause/close never loses an already-due draft.
        if logical != nil {
            maybeCheckpoint(atMono: mono, wall: wall, force: false)
        }

        switch snapshot.reason {
        case .audibleBegan:
            if snapshot.isAudible == false { return }
            let identity = EpisodeIdentity(snapshot.currentEpisode)
            guard let identity else { return }
            if let logical, logical.episode != identity {
                closeActiveLogical(atMono: mono, wall: wall, completed: false, endPositionMs: snapshot.positionMilliseconds)
            }
            if logical == nil {
                startLogical(identity: identity, snapshot: snapshot, mono: mono, wall: wall)
            }
        case .paused, .buffering:
            if logical != nil {
                closeActiveLogical(
                    atMono: mono, wall: wall, completed: false,
                    endPositionMs: snapshot.positionMilliseconds
                )
            }
        case .completed:
            if logical != nil {
                closeActiveLogical(
                    atMono: mono, wall: wall, completed: true,
                    endPositionMs: snapshot.positionMilliseconds
                )
            } else if var run = lastClosedRun {
                let snapshotIdentity = EpisodeIdentity(snapshot.currentEpisode ?? snapshot.previousEpisode)
                if snapshotIdentity?.episodeKey == run.episodeKey, !run.completed {
                    run.completed = true
                    lastClosedRun = run
                    let id = run.lastRowID
                    let owner = run.ownerScope
                    enqueue { [repository] in
                        _ = try? await repository.markCompleted(ownerScope: owner, id: id)
                    }
                }
            }
        case .speedChanged:
            guard isEnabled, logical != nil else { return }
            advanceSplits(atMono: mono, wall: wall)
            if logical != nil {
                splitAtTransition(
                    atMono: mono, wall: wall,
                    newRate: clampedRate(snapshot.speed),
                    positionMs: snapshot.positionMilliseconds
                )
            }
        case .backgrounded:
            guard isEnabled, logical != nil, snapshot.isAudible else { return }
            advanceSplits(atMono: mono, wall: wall)
            if logical != nil {
                splitAtTransition(
                    atMono: mono, wall: wall,
                    newRate: logical.map { currentSlice($0).playbackRate } ?? clampedRate(snapshot.speed),
                    positionMs: snapshot.positionMilliseconds
                )
            }
        case .episodeChanged:
            if logical != nil {
                closeActiveLogical(
                    atMono: mono, wall: wall, completed: false,
                    endPositionMs: previousPositionMs
                )
            }
            lastClosedRun = nil
            if snapshot.isAudible, let identity = EpisodeIdentity(snapshot.currentEpisode) {
                startLogical(identity: identity, snapshot: snapshot, mono: mono, wall: wall)
            }
        }
    }

    // MARK: - Lifecycle barriers

    /// Synchronously finalizes any active interval under the old owner and
    /// switches the owner scope. The returned task awaits the queued DB
    /// writes. Callers can invoke this from a synchronous auth observer.
    @discardableResult
    public func transitionOwnerScope(to newScope: String) -> Task<Void, Never> {
        if ownerScope == newScope {
            return enqueueBarrier()
        }
        let mono = nowMonotonic()
        let wall = nowWall()
        if logical != nil {
            closeActiveLogical(atMono: mono, wall: wall, completed: false,
                               endPositionMs: lastSnapshot?.positionMilliseconds)
        }
        ownerScope = newScope
        lastClosedRun = nil
        isScopeGenerationBound = false
        cancelCheckpointTimer()
        return enqueueBarrier()
    }

    public func setOwnerScope(_ scope: String) async {
        if ownerScope == scope {
            await flush()
            return
        }
        await transitionOwnerScope(to: scope).value
        guard ownerScope == scope else { return }
        do {
            let generation = try await repository.clearGeneration(ownerScope: scope)
            _ = await bindScopeGeneration(generation, for: scope)
        } catch {
            // Remain unbound (collection/sync gated) until a later bind.
        }
    }

    /// Toggles collection. Turning off finalizes the active draft first and
    /// preserves all existing local rows; turning back on resumes collection.
    public func setEnabled(_ enabled: Bool) async {
        guard isEnabled != enabled else {
            await flush()
            return
        }
        if !enabled {
            let mono = nowMonotonic()
            let wall = nowWall()
            if logical != nil {
                closeActiveLogical(atMono: mono, wall: wall, completed: false,
                                   endPositionMs: lastSnapshot?.positionMilliseconds)
            }
            isEnabled = false
            cancelCheckpointTimer()
            await flush()
        } else {
            isEnabled = true
            let mono = nowMonotonic()
            let wall = nowWall()
            resumeIfCurrentlyAudible(mono: mono, wall: wall)
            await flush()
        }
    }

    public func setClearGeneration(_ generation: Int) async {
        enqueue { [weak self] in
            self?.currentClearGeneration = max(0, generation)
        }
        let barrier = enqueueBarrier()
        await barrier.value
    }

    /// Freezes collection and silently drops any active interval without
    /// writing a row. Existing persisted rows are left for the caller to
    /// reconcile/purge.
    public func suspendForClear() async {
        isFrozen = true
        logical = nil
        lastClosedRun = nil
        cancelCheckpointTimer()
        await flush()
    }

    /// Resumes collection after a confirmed clear with the new generation.
    public func resumeAfterClear(clearGeneration: Int) async {
        currentClearGeneration = max(0, clearGeneration)
        isFrozen = false
        let mono = nowMonotonic()
        let wall = nowWall()
        resumeIfCurrentlyAudible(mono: mono, wall: wall)
        await flush()
    }

    public func resume() async {
        isFrozen = false
        let mono = nowMonotonic()
        let wall = nowWall()
        resumeIfCurrentlyAudible(mono: mono, wall: wall)
        await flush()
    }

    /// Drops the active interval without writing rows (account deletion).
    public func abandonActive() async {
        logical = nil
        lastClosedRun = nil
        cancelCheckpointTimer()
        isFrozen = true
        await flush()
    }

    /// Forces an immediate draft checkpoint (for tests/diagnostics) and waits
    /// for all queued writes.
    public func checkpointNow() async {
        guard !isFrozen, isEnabled, logical != nil else {
            await flush()
            return
        }
        let mono = nowMonotonic()
        let wall = nowWall()
        _ = maybeCheckpoint(atMono: mono, wall: wall, force: true)
        await flush()
    }

    /// Alias for callers that name the stream entry point `ingest`.
    public func ingest(_ snapshot: PlaybackSnapshot) {
        handle(snapshot)
    }

    // MARK: - Logical interval state

    private func clampedRate(_ speed: Float) -> Double {
        let value = Double(speed)
        return min(max(value, ListeningSessionLimits.minPlaybackRate),
                   ListeningSessionLimits.maxPlaybackRate)
    }

    private func offsetMinutes(at date: Date, timeZone: TimeZone? = nil) -> Int {
        let zone = timeZone ?? currentTimeZone()
        return Int((Double(zone.secondsFromGMT(for: date)) / 60.0).rounded())
    }

    private func currentSlice(_ interval: LogicalInterval) -> SliceBuilder {
        interval.slices[interval.slices.count - 1]
    }

    private func wallMilliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded())
    }

    private func audibleMs(of slice: SliceBuilder, atMono mono: TimeInterval) -> Int64 {
        if let audibleMs = slice.audibleMs { return audibleMs }
        return max(0, Int64(((mono - slice.startedMono) * 1_000).rounded()))
    }

    private func totalAudibleMs(_ interval: LogicalInterval, atMono mono: TimeInterval) -> Int64 {
        guard let last = interval.slices.last else { return interval.totalClosedAudibleMs }
        return interval.totalClosedAudibleMs + audibleMs(of: last, atMono: mono)
    }

    private func startLogical(
        identity: EpisodeIdentity,
        snapshot: PlaybackSnapshot,
        mono: TimeInterval,
        wall: Date
    ) {
        let startedAtMs = wallMilliseconds(wall)
        let positionMs = max(0, snapshot.positionMilliseconds)
        let slice = SliceBuilder(
            id: UUID().uuidString.lowercased(),
            startedAtMs: startedAtMs,
            startedMono: mono,
            timezoneOffsetMinutes: offsetMinutes(at: wall),
            playbackRate: clampedRate(snapshot.speed),
            startPositionMs: positionMs,
            audibleMs: nil,
            endWallMs: nil,
            endPositionMs: nil,
            completed: false,
            persistence: .none
        )
        logical = LogicalInterval(
            episode: identity,
            createdAtMs: startedAtMs,
            slices: [slice],
            lastCheckpointAudibleMs: 0,
            totalClosedAudibleMs: 0
        )
        lastClosedRun = nil
        scheduleNextCheckpoint()
    }

    private func resumeIfCurrentlyAudible(mono: TimeInterval, wall: Date) {
        guard isEnabled, !isFrozen, isScopeGenerationBound, logical == nil, let snapshot = lastSnapshot,
              snapshot.isAudible,
              let identity = EpisodeIdentity(snapshot.currentEpisode)
        else { return }
        startLogical(identity: identity, snapshot: snapshot, mono: mono, wall: wall)
    }

    /// Splits the active slice across every crossed local hour boundary and
    /// timezone offset transition strictly before `wall`.
    private func advanceSplits(
        atMono mono: TimeInterval,
        wall: Date,
        timeZoneOverride: TimeZone? = nil,
        calendarOverride: Calendar? = nil
    ) {
        guard isEnabled, !isFrozen, isScopeGenerationBound, var interval = logical,
              !interval.slices.isEmpty
        else { return }
        let zone = timeZoneOverride ?? currentTimeZone()
        let activeCalendar = calendarOverride ?? calendar(for: zone)

        while true {
            let slice = interval.slices[interval.slices.count - 1]
            let sliceStartDate = Date(timeIntervalSince1970: Double(slice.startedAtMs) / 1_000)
            guard wall > sliceStartDate else { break }
            let boundaries = boundaryDates(
                between: sliceStartDate, and: wall,
                calendar: activeCalendar, timeZone: zone
            )
            guard let boundary = boundaries.first else { break }
            let fraction: Double = {
                let totalWall = wall.timeIntervalSince(sliceStartDate)
                guard totalWall > 0 else { return 0 }
                return boundary.timeIntervalSince(sliceStartDate) / totalWall
            }()
            let monoDuration = max(0, mono - slice.startedMono)
            let boundaryMono = slice.startedMono + monoDuration * fraction
            let delta = max(0, Int64(((boundaryMono - slice.startedMono) * 1_000).rounded()))
            let boundaryMs = wallMilliseconds(boundary)
            let boundaryDate = boundary
            var closed = slice
            closed.audibleMs = delta
            closed.endWallMs = boundaryMs
            closed.endPositionMs = slice.startPositionMs
                + Int64((Double(delta) * slice.playbackRate).rounded())
            interval.slices[interval.slices.count - 1] = closed
            interval.totalClosedAudibleMs += delta
            let nextStartPosition = closed.endPositionMs ?? slice.startPositionMs
            interval.slices.append(
                SliceBuilder(
                    id: UUID().uuidString.lowercased(),
                    startedAtMs: boundaryMs,
                    startedMono: boundaryMono,
                    timezoneOffsetMinutes: offsetMinutes(at: boundaryDate, timeZone: zone),
                    playbackRate: slice.playbackRate,
                    startPositionMs: max(0, nextStartPosition),
                    audibleMs: nil,
                    endWallMs: nil,
                    endPositionMs: nil,
                    completed: false,
                    persistence: .none
                )
            )
            logical = interval
        }
    }

    private func boundaryDates(
        between start: Date,
        and end: Date,
        calendar: Calendar,
        timeZone: TimeZone
    ) -> [Date] {
        guard end > start else { return [] }
        let epsilon: TimeInterval = 0.0005
        let cutoff = end.addingTimeInterval(-epsilon)
        var candidates: [Date] = []
        var cursor = start
        var iterations = 0
        while iterations < 10_000 {
            iterations += 1
            var next: Date?
            if let hour = calendar.nextDate(
                after: cursor,
                matching: DateComponents(minute: 0, second: 0),
                matchingPolicy: .nextTime,
                repeatedTimePolicy: .first,
                direction: .forward
            ), hour > cursor {
                next = hour
            }
            if let transition = timeZone.nextDaylightSavingTimeTransition(after: cursor),
               transition > cursor {
                if let current = next {
                    next = min(current, transition)
                } else {
                    next = transition
                }
            }
            guard let candidate = next, candidate <= cutoff else { break }
            if candidates.last != candidate { candidates.append(candidate) }
            cursor = candidate.addingTimeInterval(0.001)
        }
        return candidates
    }

    private func splitAtTransition(
        atMono mono: TimeInterval,
        wall: Date,
        newRate: Double,
        positionMs: Int64,
        advanceBoundaries: Bool = true
    ) {
        guard var interval = logical, !interval.slices.isEmpty else { return }
        if advanceBoundaries {
            advanceSplits(atMono: mono, wall: wall)
            guard let updated = logical else { return }
            interval = updated
        }
        let slice = interval.slices[interval.slices.count - 1]
        let wallMs = wallMilliseconds(wall)
        if wallMs <= slice.startedAtMs, abs(mono - slice.startedMono) < 0.0005 {
            // Zero-length transition at the exact start: just update rate
            // and adopt the current timezone offset.
            var current = slice
            current.playbackRate = newRate
            current.timezoneOffsetMinutes = offsetMinutes(at: wall)
            current.startPositionMs = max(0, positionMs)
            interval.slices[interval.slices.count - 1] = current
            logical = interval
            return
        }
        let delta = max(0, Int64(((mono - slice.startedMono) * 1_000).rounded()))
        var closed = slice
        closed.audibleMs = delta
        closed.endWallMs = wallMs
        closed.endPositionMs = max(0, positionMs)
        interval.slices[interval.slices.count - 1] = closed
        interval.totalClosedAudibleMs += delta
        interval.slices.append(
            SliceBuilder(
                id: UUID().uuidString.lowercased(),
                startedAtMs: wallMs,
                startedMono: mono,
                timezoneOffsetMinutes: offsetMinutes(at: wall),
                playbackRate: newRate,
                startPositionMs: max(0, positionMs),
                audibleMs: nil,
                endWallMs: nil,
                endPositionMs: nil,
                completed: false,
                persistence: .none
            )
        )
        logical = interval
    }

    // MARK: - Checkpointing

    private func scheduleNextCheckpoint() {
        checkpointTask?.cancel()
        checkpointTask = nil
        guard logical != nil, isEnabled, !isFrozen else { return }
        let intervalMs = Int64((checkpointInterval * 1_000).rounded())
        let currentTotal = logical.map { totalAudibleMs($0, atMono: nowMonotonic()) } ?? 0
        let lastCheckpoint = logical?.lastCheckpointAudibleMs ?? 0
        let remainingMs = max(50, intervalMs - max(0, currentTotal - lastCheckpoint))
        let delay = Double(remainingMs) / 1_000.0
        checkpointTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(delay))
            } catch {
                return
            }
            guard let self, !Task.isCancelled else { return }
            self.checkpointTask = nil
            let mono = self.nowMonotonic()
            let wall = self.nowWall()
            _ = self.maybeCheckpoint(atMono: mono, wall: wall, force: false)
            guard !Task.isCancelled, self.logical != nil else { return }
            self.scheduleNextCheckpoint()
        }
    }

    private func cancelCheckpointTimer() {
        checkpointTask?.cancel()
        checkpointTask = nil
    }

    /// Advances boundary splits to now and persists a draft checkpoint when
    /// the configured audible interval has elapsed. Returns true when a
    /// checkpoint was written.
    @discardableResult
    private func maybeCheckpoint(atMono mono: TimeInterval, wall: Date, force: Bool) -> Bool {
        guard isEnabled, !isFrozen, isScopeGenerationBound, logical != nil else { return false }
        advanceSplits(atMono: mono, wall: wall)
        guard var interval = logical else { return false }
        let total = totalAudibleMs(interval, atMono: mono)
        let intervalMs = Int64((checkpointInterval * 1_000).rounded())
        guard total >= ListeningSessionLimits.minimumLogicalIntervalMilliseconds,
              force || total - interval.lastCheckpointAudibleMs >= intervalMs
        else { return false }

        // Closed fragments that already crossed a boundary become finalized
        // rows once the logical interval has passed the 5-second minimum.
        var rowsToPersistFinalized: [ListeningSessionRow] = []
        var rowsToPersistDraft: [ListeningSessionRow] = []
        for index in interval.slices.indices.dropLast() {
            var slice = interval.slices[index]
            switch slice.persistence {
            case .finalized:
                continue
            case .none, .draft:
                let row = makeRow(
                    slice: slice,
                    interval: interval,
                    audibleMs: slice.audibleMs ?? 0,
                    state: .finalized,
                    completed: slice.completed
                )
                slice.persistence = .finalized
                interval.slices[index] = slice
                rowsToPersistFinalized.append(row)
            }
        }
        let activeIndex = interval.slices.count - 1
        var active = interval.slices[activeIndex]
        let activeMs = audibleMs(of: active, atMono: mono)
        let draftRow = makeRow(
            slice: active,
            interval: interval,
            audibleMs: activeMs,
            state: .draft,
            completed: false
        )
        active.persistence = .draft
        interval.slices[activeIndex] = active
        rowsToPersistDraft.append(draftRow)
        interval.lastCheckpointAudibleMs = total
        logical = interval

        let candidateDeviceId = rowsToPersistDraft.first?.deviceId
            ?? rowsToPersistFinalized.first?.deviceId
        enqueue { [repository] in
            let persistedDeviceId: String? = if let candidateDeviceId {
                try? await repository.ensureDeviceId(candidateDeviceId)
            } else {
                nil
            }
            for var row in rowsToPersistFinalized {
                if let persistedDeviceId { row.deviceId = persistedDeviceId }
                try? await repository.insertOrReplace(row)
            }
            for var row in rowsToPersistDraft {
                if let persistedDeviceId { row.deviceId = persistedDeviceId }
                try? await repository.upsertDraft(row)
            }
        }
        return true
    }

    // MARK: - Closing

    private func closeActiveLogical(
        atMono mono: TimeInterval,
        wall: Date,
        completed: Bool,
        endPositionMs: Int64?
    ) {
        guard isEnabled, !isFrozen, isScopeGenerationBound, var interval = logical else {
            logical = nil
            cancelCheckpointTimer()
            return
        }
        advanceSplits(atMono: mono, wall: wall)
        guard let advanced = logical else { return }
        interval = advanced
        let activeIndex = interval.slices.count - 1
        var active = interval.slices[activeIndex]
        let delta = audibleMs(of: active, atMono: mono)
        let wallMs = wallMilliseconds(wall)
        active.audibleMs = delta
        active.endWallMs = max(active.startedAtMs, wallMs)
        if let endPositionMs {
            active.endPositionMs = max(0, endPositionMs)
        }
        active.completed = active.completed || completed
        interval.slices[activeIndex] = active
        interval.totalClosedAudibleMs += delta

        let total = interval.totalClosedAudibleMs
        let owner = ownerScope
        let generation = currentClearGeneration
        let deviceId = currentDeviceId()
        cancelCheckpointTimer()
        logical = nil

        guard total >= ListeningSessionLimits.minimumLogicalIntervalMilliseconds else {
            // A short logical blip is discarded. Delete any persisted draft
            // rows defensively (should not exist below 30 s).
            let draftIDs = interval.slices.filter { $0.persistence == .draft }.map(\.id)
            if !draftIDs.isEmpty {
                enqueue { [repository] in
                    for id in draftIDs {
                        _ = try? await repository.delete(ownerScope: owner, id: id)
                    }
                }
            }
            lastClosedRun = nil
            return
        }

        var finalizedRows: [ListeningSessionRow] = []
        var alreadyFinalized: [ListeningSessionRow] = []
        let lastIndex = interval.slices.count - 1
        let lastAudibleIndex = interval.slices.lastIndex(where: { ($0.audibleMs ?? 0) > 0 }) ?? lastIndex
        for index in interval.slices.indices {
            var slice = interval.slices[index]
            let audible = slice.audibleMs ?? 0
            if audible <= 0 { continue }
            let sliceCompleted = (index == lastAudibleIndex) && completed
            slice.completed = sliceCompleted
            switch slice.persistence {
            case .finalized:
                let row = makeRow(
                    slice: slice, interval: interval, audibleMs: audible,
                    state: .finalized, completed: sliceCompleted, owner: owner,
                    generation: generation, deviceId: deviceId
                )
                if sliceCompleted { alreadyFinalized.append(row) }
            case .none:
                let row = makeRow(
                    slice: slice, interval: interval, audibleMs: audible,
                    state: .finalized, completed: sliceCompleted, owner: owner,
                    generation: generation, deviceId: deviceId
                )
                slice.persistence = .finalized
                interval.slices[index] = slice
                finalizedRows.append(row)
            case .draft:
                let row = makeRow(
                    slice: slice, interval: interval, audibleMs: audible,
                    state: .finalized, completed: sliceCompleted, owner: owner,
                    generation: generation, deviceId: deviceId
                )
                slice.persistence = .finalized
                interval.slices[index] = slice
                finalizedRows.append(row)
            }
        }

        let lastRow = finalizedRows.last
            ?? alreadyFinalized.last
            ?? makeRow(
                slice: interval.slices[lastAudibleIndex], interval: interval,
                audibleMs: interval.slices[lastAudibleIndex].audibleMs ?? 0,
                state: .finalized, completed: completed,
                owner: owner, generation: generation, deviceId: deviceId
            )

        let candidateDeviceId = finalizedRows.first?.deviceId
            ?? alreadyFinalized.first?.deviceId
            ?? lastRow.deviceId
        enqueue { [weak self, repository] in
            let persistedDeviceId = (try? await repository.ensureDeviceId(candidateDeviceId))
                ?? candidateDeviceId
            var preparedFinalized: [ListeningSessionRow] = []
            preparedFinalized.reserveCapacity(finalizedRows.count)
            for var row in finalizedRows {
                row.deviceId = persistedDeviceId
                do {
                    try await repository.insertOrReplace(row)
                    preparedFinalized.append(row)
                } catch {
                    // Rejected/stale writes must never emit onFinalized.
                    continue
                }
            }
            for row in alreadyFinalized where row.isCompleted {
                _ = try? await repository.markCompleted(ownerScope: owner, id: row.id)
            }
            if let self {
                for row in preparedFinalized {
                    self.onFinalized?(row)
                }
            }
        }
        lastClosedRun = ClosedRun(
            ownerScope: owner,
            episodeKey: interval.episode.episodeKey,
            lastRowID: lastRow.id,
            completed: completed
        )
    }

    // MARK: - Row construction

    private func makeRow(
        slice: SliceBuilder,
        interval: LogicalInterval,
        audibleMs: Int64,
        state: ListeningSessionState,
        completed: Bool,
        owner: String? = nil,
        generation: Int? = nil,
        deviceId: String? = nil
    ) -> ListeningSessionRow {
        let secondsRaw = Int(audibleMs / 1_000)
        let seconds = min(
            ListeningSessionLimits.maxAudibleSeconds,
            max(ListeningSessionLimits.minAudibleSeconds, secondsRaw)
        )
        let endPositionMs = slice.endPositionMs ?? (
            slice.startPositionMs + Int64((Double(audibleMs) * slice.playbackRate).rounded())
        )
        let endedAtMs = max(
            slice.startedAtMs + audibleMs,
            slice.startedAtMs + Int64(seconds) * 1_000
        )
        return ListeningSessionRow(
            ownerScope: owner ?? ownerScope,
            id: slice.id,
            state: state,
            clearGeneration: generation ?? currentClearGeneration,
            deviceId: deviceId ?? currentDeviceId(),
            enclosureUrl: interval.episode.enclosureUrl,
            episodeKey: interval.episode.episodeKey,
            rssFeedUrl: interval.episode.rssFeedUrl,
            showTitle: interval.episode.showTitle,
            episodeTitle: interval.episode.episodeTitle,
            artworkUrl: interval.episode.artworkUrl,
            startedAtMs: slice.startedAtMs,
            endedAtMs: endedAtMs,
            timezoneOffsetMinutes: slice.timezoneOffsetMinutes,
            localDay: nil,
            localHour: nil,
            audibleSeconds: seconds,
            playbackRate: slice.playbackRate,
            startPositionSeconds: max(0, Int(slice.startPositionMs / 1_000)),
            endPositionSeconds: max(0, Int(endPositionMs / 1_000)),
            episodeDurationSeconds: interval.episode.episodeDurationSeconds,
            completed: completed ? 1 : 0,
            createdAtMs: interval.createdAtMs,
            syncRejected: 0,
            syncedAtMs: nil
        )
    }
}
