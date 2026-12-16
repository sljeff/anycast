import Foundation
import Testing
@testable import AnycastKit

@MainActor
@Suite(.serialized)
struct ListeningSessionCollectorTests {

    final class ManualClock {
        var wall: Date
        var monotonic: TimeInterval

        init(wall: Date, monotonic: TimeInterval = 1_000) {
            self.wall = wall
            self.monotonic = monotonic
        }

        func advance(_ seconds: TimeInterval) {
            wall = wall.addingTimeInterval(seconds)
            monotonic += seconds
        }
    }

    private func makeDate(
        _ year: Int, _ month: Int, _ day: Int,
        _ hour: Int, _ minute: Int = 0, _ second: Int = 0,
        timeZone: TimeZone
    ) -> Date {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        return cal.date(from: DateComponents(
            year: year, month: month, day: day,
            hour: hour, minute: minute, second: second
        ))!
    }

    private func makeHarness(
        timeZone: TimeZone = TimeZone(secondsFromGMT: 0)!,
        start: Date,
        ownerScope: String = "uid-listener",
        checkpointInterval: TimeInterval = 30,
        timeZoneProvider: (@MainActor () -> TimeZone)? = nil
    ) async throws -> (
        database: AppDatabase,
        repository: ListeningSessionRepository,
        collector: ListeningSessionCollector,
        clock: ManualClock,
        directory: URL
    ) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("listening-collector-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try await AppDatabase.openAt(
            directory.appendingPathComponent("anycast.db"), localeIdentifier: "en_US"
        )
        let clock = ManualClock(wall: start)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let configuration = ListeningSessionCollector.Configuration(
            checkpointInterval: checkpointInterval,
            calendar: calendar,
            timeZone: timeZone
        )
        let collector = ListeningSessionCollector(
            database: database,
            ownerScope: ownerScope,
            configuration: configuration,
            timeZoneProvider: timeZoneProvider,
            now: { clock.wall },
            nowMonotonic: { clock.monotonic }
        )
        await collector.prepare()
        return (database, database.listeningSessionRepository(), collector, clock, directory)
    }

    private func episode(
        _ name: String = "Episode",
        url: String = "https://listening.example.test/episode.mp3",
        show: String = "Example Show",
        rss: String? = "https://listening.example.test/feed.xml",
        artwork: String? = "https://listening.example.test/art.jpg",
        duration: Int64? = 1_800_000
    ) -> PlaybackEpisodeSnapshot {
        PlaybackEpisodeSnapshot(
            enclosureURL: url,
            rssFeedURL: rss,
            showTitle: show,
            episodeTitle: name,
            artworkURL: artwork,
            durationMilliseconds: duration
        )
    }

    private func snapshot(
        _ reason: PlaybackSnapshot.Reason,
        episode: PlaybackEpisodeSnapshot? = nil,
        positionMs: Int64 = 0,
        speed: Float = 1.0,
        isAudible: Bool,
        clock: ManualClock,
        sequence: UInt64 = 1
    ) -> PlaybackSnapshot {
        PlaybackSnapshot(
            sequence: sequence,
            reason: reason,
            previousEpisode: episode,
            currentEpisode: episode,
            mediaSessionID: UUID(),
            monotonicUptime: clock.monotonic,
            positionMilliseconds: positionMs,
            speed: speed,
            isAudible: isAudible
        )
    }

    private func waitUntil(
        timeout: Duration = .seconds(3),
        _ condition: @escaping () async throws -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if try await condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Timed out waiting for condition")
    }

    private func cleanUp(_ database: AppDatabase, _ directory: URL) {
        try? database.queue.close()
        try? FileManager.default.removeItem(at: directory)
    }

    @Test("Loading/buffering time is excluded and short <5s logical blips are discarded")
    func bufferingExcludedAndShortBlipDiscarded() async throws {
        let zone = TimeZone(secondsFromGMT: 0)!
        let start = makeDate(2026, 3, 10, 9, 0, 0, timeZone: zone)
        let h = try await makeHarness(timeZone: zone, start: start)
        defer { cleanUp(h.database, h.directory) }
        let ep = episode()

        // 2 s audible then buffering: below the 5 s logical minimum → dropped.
        h.collector.handle(snapshot(.audibleBegan, episode: ep, isAudible: true, clock: h.clock))
        h.clock.advance(2)
        h.collector.handle(snapshot(.buffering, episode: ep, positionMs: 2_000, isAudible: false, clock: h.clock))
        h.clock.advance(30) // buffering/loading time must not accrue
        // New logical interval resumes and plays 6 s.
        h.collector.handle(snapshot(.audibleBegan, episode: ep, positionMs: 2_000, isAudible: true, clock: h.clock))
        h.clock.advance(6)
        h.collector.handle(snapshot(.paused, episode: ep, positionMs: 8_000, isAudible: false, clock: h.clock))
        await h.collector.flush()

        let rows = try await h.repository.listFinalized(ownerScope: "uid-listener")
        #expect(rows.count == 1)
        #expect(rows.first?.audibleSeconds == 6)
        #expect(rows.first?.startedAtMs == Int64(start.addingTimeInterval(32).timeIntervalSince1970 * 1_000))
        #expect(rows.first?.localHour == 9)
    }

    @Test("An 8-second listen split 4s + 4s across an hour boundary keeps both slices")
    func hourBoundarySplitKeepsBothFragments() async throws {
        let zone = TimeZone(secondsFromGMT: 0)!
        let start = makeDate(2026, 3, 10, 10, 59, 56, timeZone: zone)
        let h = try await makeHarness(timeZone: zone, start: start)
        defer { cleanUp(h.database, h.directory) }
        let ep = episode()

        h.collector.handle(snapshot(.audibleBegan, episode: ep, positionMs: 10_000, isAudible: true, clock: h.clock))
        h.clock.advance(8)
        h.collector.handle(snapshot(.paused, episode: ep, positionMs: 18_000, isAudible: false, clock: h.clock))
        await h.collector.flush()

        let rows = try await h.repository.listFinalized(ownerScope: "uid-listener")
        #expect(rows.count == 2)
        #expect(rows.map(\.audibleSeconds) == [4, 4])
        #expect(rows.map(\.localHour) == [10, 11])
        #expect(rows.allSatisfy { $0.localDay == "2026-03-10" })
        let first = rows[0]
        let second = rows[1]
        #expect(first.startedAtMs == Int64(start.timeIntervalSince1970 * 1_000))
        #expect(first.endedAtMs == Int64(start.addingTimeInterval(4).timeIntervalSince1970 * 1_000))
        #expect(second.startedAtMs == first.endedAtMs)
        #expect(second.endedAtMs == Int64(start.addingTimeInterval(8).timeIntervalSince1970 * 1_000))
        #expect(rows.allSatisfy { $0.playbackRate == 1.0 })
        #expect(rows.allSatisfy { $0.startPositionSeconds >= 0 && $0.endPositionSeconds >= 0 })
    }

    @Test("Midnight crossing splits localDay and localHour")
    func midnightBoundarySplit() async throws {
        let zone = TimeZone(secondsFromGMT: 0)!
        let start = makeDate(2026, 1, 31, 23, 59, 56, timeZone: zone)
        let h = try await makeHarness(timeZone: zone, start: start)
        defer { cleanUp(h.database, h.directory) }
        let ep = episode()

        h.collector.handle(snapshot(.audibleBegan, episode: ep, isAudible: true, clock: h.clock))
        h.clock.advance(8)
        h.collector.handle(snapshot(.paused, episode: ep, positionMs: 8_000, isAudible: false, clock: h.clock))
        await h.collector.flush()

        let rows = try await h.repository.listFinalized(ownerScope: "uid-listener")
        #expect(rows.count == 2)
        #expect(rows[0].localDay == "2026-01-31")
        #expect(rows[0].localHour == 23)
        #expect(rows[1].localDay == "2026-02-01")
        #expect(rows[1].localHour == 0)
        #expect(rows.map(\.audibleSeconds) == [4, 4])
        for row in rows {
            let projection = ListeningSessionRow.localProjection(
                startedAtMs: row.startedAtMs,
                timezoneOffsetMinutes: row.timezoneOffsetMinutes
            )
            #expect(row.localDay == projection.localDay)
            #expect(row.localHour == projection.localHour)
        }
    }

    @Test("DST offset transitions split and re-project local civil time")
    func daylightSavingTransitionSplit() async throws {
        let zone = TimeZone(identifier: "America/New_York")!
        // 2026-03-08 01:59:56 EST = 06:59:56 UTC; 2:00 jumps to 3:00 EDT.
        let start = makeDate(2026, 3, 8, 1, 59, 56, timeZone: zone)
        let h = try await makeHarness(timeZone: zone, start: start)
        defer { cleanUp(h.database, h.directory) }
        let ep = episode()

        h.collector.handle(snapshot(.audibleBegan, episode: ep, isAudible: true, clock: h.clock))
        h.clock.advance(8)
        h.collector.handle(snapshot(.paused, episode: ep, positionMs: 8_000, isAudible: false, clock: h.clock))
        await h.collector.flush()

        let rows = try await h.repository.listFinalized(ownerScope: "uid-listener")
        #expect(rows.count == 2)
        #expect(rows.map(\.timezoneOffsetMinutes) == [-300, -240])
        #expect(rows.map(\.localHour) == [1, 3])
        #expect(rows.map(\.audibleSeconds) == [4, 4])
        for row in rows {
            let projection = ListeningSessionRow.localProjection(
                startedAtMs: row.startedAtMs,
                timezoneOffsetMinutes: row.timezoneOffsetMinutes
            )
            #expect(row.localDay == projection.localDay)
            #expect(row.localHour == projection.localHour)
        }
    }

    @Test("A logical listen below 5 seconds is discarded entirely")
    func subFiveSecondLogicalBlipDiscarded() async throws {
        let zone = TimeZone(secondsFromGMT: 0)!
        let start = makeDate(2026, 3, 10, 10, 59, 58, timeZone: zone)
        let h = try await makeHarness(timeZone: zone, start: start)
        defer { cleanUp(h.database, h.directory) }
        let ep = episode()

        h.collector.handle(snapshot(.audibleBegan, episode: ep, isAudible: true, clock: h.clock))
        h.clock.advance(4)
        h.collector.handle(snapshot(.paused, episode: ep, positionMs: 4_000, isAudible: false, clock: h.clock))
        await h.collector.flush()
        #expect(try await h.repository.count(ownerScope: "uid-listener") == 0)
    }

    @Test("Speed change splits fragments without ending the logical minimum interval")
    func speedChangeSplit() async throws {
        let zone = TimeZone(secondsFromGMT: 0)!
        let start = makeDate(2026, 3, 10, 12, 0, 0, timeZone: zone)
        let h = try await makeHarness(timeZone: zone, start: start)
        defer { cleanUp(h.database, h.directory) }
        let ep = episode()

        h.collector.handle(snapshot(.audibleBegan, episode: ep, positionMs: 0, speed: 1.0, isAudible: true, clock: h.clock))
        h.clock.advance(4)
        h.collector.handle(snapshot(.speedChanged, episode: ep, positionMs: 4_000, speed: 2.0, isAudible: true, clock: h.clock))
        h.clock.advance(4)
        h.collector.handle(snapshot(.paused, episode: ep, positionMs: 12_000, isAudible: false, clock: h.clock))
        await h.collector.flush()

        let rows = try await h.repository.listFinalized(ownerScope: "uid-listener")
        #expect(rows.count == 2)
        #expect(rows.map(\.audibleSeconds) == [4, 4])
        #expect(rows.map(\.playbackRate) == [1.0, 2.0])
        #expect(rows[1].startPositionSeconds == 4)
    }

    @Test("Backgrounding while audible splits but keeps collecting")
    func backgroundedSplit() async throws {
        let zone = TimeZone(secondsFromGMT: 0)!
        let start = makeDate(2026, 3, 10, 13, 0, 0, timeZone: zone)
        let h = try await makeHarness(timeZone: zone, start: start)
        defer { cleanUp(h.database, h.directory) }
        let ep = episode()

        h.collector.handle(snapshot(.audibleBegan, episode: ep, isAudible: true, clock: h.clock))
        h.clock.advance(4)
        h.collector.handle(snapshot(.backgrounded, episode: ep, positionMs: 4_000, isAudible: true, clock: h.clock))
        h.clock.advance(4)
        h.collector.handle(snapshot(.paused, episode: ep, positionMs: 8_000, isAudible: false, clock: h.clock))
        await h.collector.flush()

        let rows = try await h.repository.listFinalized(ownerScope: "uid-listener")
        #expect(rows.count == 2)
        #expect(rows.map(\.audibleSeconds) == [4, 4])
        #expect(rows.allSatisfy { $0.playbackRate == 1.0 })
    }

    @Test("Completed attaches to the concluding slice when pause arrives first")
    func pauseBeforeCompletionAttachesCompleted() async throws {
        let zone = TimeZone(secondsFromGMT: 0)!
        let start = makeDate(2026, 3, 10, 14, 0, 0, timeZone: zone)
        let h = try await makeHarness(timeZone: zone, start: start)
        defer { cleanUp(h.database, h.directory) }
        let ep = episode()

        h.collector.handle(snapshot(.audibleBegan, episode: ep, isAudible: true, clock: h.clock))
        h.clock.advance(8)
        // Pause arrives first, then completion.
        h.collector.handle(snapshot(.paused, episode: ep, positionMs: 8_000, isAudible: false, clock: h.clock))
        h.collector.handle(snapshot(.completed, episode: ep, positionMs: 8_000, isAudible: false, clock: h.clock))
        await h.collector.flush()

        let rows = try await h.repository.listFinalized(ownerScope: "uid-listener")
        #expect(rows.count == 1)
        #expect(rows.first?.completed == 1)
        #expect(rows.first?.audibleSeconds == 8)
    }

    @Test("Completion while active closes the interval with completed = 1")
    func completionWhileActive() async throws {
        let zone = TimeZone(secondsFromGMT: 0)!
        let start = makeDate(2026, 3, 10, 14, 30, 0, timeZone: zone)
        let h = try await makeHarness(timeZone: zone, start: start)
        defer { cleanUp(h.database, h.directory) }
        let ep = episode()

        h.collector.handle(snapshot(.audibleBegan, episode: ep, isAudible: true, clock: h.clock))
        h.clock.advance(12)
        h.collector.handle(snapshot(.completed, episode: ep, positionMs: 12_000, isAudible: false, clock: h.clock))
        await h.collector.flush()

        let rows = try await h.repository.listFinalized(ownerScope: "uid-listener")
        #expect(rows.count == 1)
        #expect(rows.first?.completed == 1)
        #expect(rows.first?.audibleSeconds == 12)
    }

    @Test("30-second checkpoints update one draft in place; launch recovery finalizes without downtime")
    func draftCheckpointAndCrashRecovery() async throws {
        let zone = TimeZone(secondsFromGMT: 0)!
        let start = makeDate(2026, 3, 10, 15, 0, 0, timeZone: zone)
        let h = try await makeHarness(timeZone: zone, start: start)
        defer { cleanUp(h.database, h.directory) }
        let ep = episode()

        h.collector.handle(snapshot(.audibleBegan, episode: ep, isAudible: true, clock: h.clock))
        h.clock.advance(31)
        // A duplicate audibleBegan transition triggers the already-due
        // 30-second checkpoint before being ignored for the active interval.
        h.collector.handle(snapshot(.audibleBegan, episode: ep, positionMs: 31_000, isAudible: true, clock: h.clock))
        await h.collector.flush()

        let firstDraft = try #require(try await h.repository.activeDraft(ownerScope: "uid-listener"))
        #expect(firstDraft.state == ListeningSessionState.draft.rawValue)
        #expect(firstDraft.audibleSeconds == 31)
        let draftID = firstDraft.id
        let persistedEnd = firstDraft.endedAtMs

        h.clock.advance(10)
        await h.collector.checkpointNow()
        let secondDraft = try #require(try await h.repository.activeDraft(ownerScope: "uid-listener"))
        #expect(secondDraft.id == draftID, "same draft row updated in place")
        #expect(secondDraft.audibleSeconds == 41)
        #expect(try await h.repository.count(ownerScope: "uid-listener") == 1)

        // Simulated crash + long downtime: recovery uses only persisted
        // progress and never counts downtime.
        h.clock.advance(86_400)
        let recovery = try await h.repository.finalizeAbandonedDrafts()
        #expect(recovery.finalized == 1)
        #expect(recovery.discarded == 0)
        let recovered = try #require(try await h.repository.fetch(ownerScope: "uid-listener", id: draftID))
        #expect(recovered.state == ListeningSessionState.finalized.rawValue)
        #expect(recovered.audibleSeconds == 41)
        #expect(recovered.endedAtMs == persistedEnd + 10_000)
        #expect(try await h.repository.activeDraft(ownerScope: "uid-listener") == nil)

        // Idempotent second recovery does nothing.
        let secondRecovery = try await h.repository.finalizeAbandonedDrafts()
        #expect(secondRecovery.finalized == 0 && secondRecovery.discarded == 0)
    }

    @Test("Opening the database on launch finalizes leftover drafts once without adding downtime")
    func databaseOpenRecoversDrafts() async throws {
        let zone = TimeZone(secondsFromGMT: 0)!
        let start = makeDate(2026, 3, 10, 18, 0, 0, timeZone: zone)
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("listening-open-recovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("anycast.db")
        let nowMs = Int64(start.timeIntervalSince1970 * 1_000)

        let first = try await AppDatabase.openAt(url, localeIdentifier: "en_US")
        let repo = first.listeningSessionRepository()
        let deviceId = try await repo.deviceId()
        let longID = UUID().uuidString.lowercased()
        let shortID = UUID().uuidString.lowercased()
        try await repo.upsertDraft(ListeningSessionRow(
            ownerScope: "uid-recover", id: longID, state: .draft, deviceId: deviceId,
            enclosureUrl: "https://listening.example.test/long.mp3",
            showTitle: "Show", episodeTitle: "Long",
            startedAtMs: nowMs, endedAtMs: nowMs + 42_000,
            timezoneOffsetMinutes: 0, audibleSeconds: 42, playbackRate: 1.0,
            startPositionSeconds: 0, endPositionSeconds: 42, createdAtMs: nowMs
        ))
        try await repo.upsertDraft(ListeningSessionRow(
            ownerScope: "uid-recover", id: shortID, state: .draft, deviceId: deviceId,
            enclosureUrl: "https://listening.example.test/short.mp3",
            showTitle: "Show", episodeTitle: "Short",
            startedAtMs: nowMs, endedAtMs: nowMs + 3_000,
            timezoneOffsetMinutes: 0, audibleSeconds: 3, playbackRate: 1.0,
            startPositionSeconds: 0, endPositionSeconds: 3, createdAtMs: nowMs
        ))
        try first.queue.close()

        let reopened = try await AppDatabase.openAt(url, localeIdentifier: "en_US")
        defer { SandboxCleanup.remove(directory, closing: [reopened.queue]) }
        let recovered = try #require(try await reopened.listeningSessionRepository().fetch(
            ownerScope: "uid-recover", id: longID
        ))
        #expect(recovered.state == "finalized")
        #expect(recovered.audibleSeconds == 42)
        #expect(recovered.endedAtMs == nowMs + 42_000, "downtime is never added")
        #expect(try await reopened.listeningSessionRepository().fetch(
            ownerScope: "uid-recover", id: shortID
        ) == nil)
    }

    @Test("Launch recovery discards leftover drafts under 5 seconds")
    func shortDraftDiscardedOnRecovery() async throws {
        let zone = TimeZone(secondsFromGMT: 0)!
        let start = makeDate(2026, 3, 10, 15, 0, 0, timeZone: zone)
        let h = try await makeHarness(timeZone: zone, start: start)
        defer { cleanUp(h.database, h.directory) }
        let nowMs = Int64(start.timeIntervalSince1970 * 1_000)
        let draft = ListeningSessionRow(
            ownerScope: "uid-listener",
            id: UUID().uuidString.lowercased(),
            state: .draft,
            deviceId: try await h.repository.deviceId(),
            enclosureUrl: "https://listening.example.test/short.mp3",
            showTitle: "Show",
            episodeTitle: "Episode",
            startedAtMs: nowMs,
            endedAtMs: nowMs + 4_000,
            timezoneOffsetMinutes: 0,
            audibleSeconds: 4,
            playbackRate: 1.0,
            startPositionSeconds: 0,
            endPositionSeconds: 4,
            createdAtMs: nowMs
        )
        try await h.repository.upsertDraft(draft)
        let recovery = try await h.repository.finalizeAbandonedDrafts()
        #expect(recovery.finalized == 0)
        #expect(recovery.discarded == 1)
        #expect(try await h.repository.count(ownerScope: "uid-listener") == 0)
    }

    @Test("Toggle off finalizes the active draft and pauses new collection; re-enable resumes")
    func toggleOffAndOn() async throws {
        let zone = TimeZone(secondsFromGMT: 0)!
        let start = makeDate(2026, 3, 10, 16, 0, 0, timeZone: zone)
        let h = try await makeHarness(timeZone: zone, start: start)
        defer { cleanUp(h.database, h.directory) }
        let ep = episode()

        h.collector.handle(snapshot(.audibleBegan, episode: ep, isAudible: true, clock: h.clock))
        h.clock.advance(8)
        await h.collector.setEnabled(false)
        var rows = try await h.repository.listFinalized(ownerScope: "uid-listener")
        #expect(rows.count == 1)
        #expect(rows.first?.audibleSeconds == 8)
        #expect(rows.first?.state == "finalized")

        // Collection is paused: further audible snapshots write nothing.
        h.collector.handle(snapshot(.audibleBegan, episode: ep, isAudible: true, clock: h.clock))
        h.clock.advance(10)
        h.collector.handle(snapshot(.paused, episode: ep, positionMs: 18_000, isAudible: false, clock: h.clock))
        await h.collector.flush()
        rows = try await h.repository.listFinalized(ownerScope: "uid-listener")
        #expect(rows.count == 1, "data preserved while off, no new rows")

        // Re-enable and play another interval.
        await h.collector.setEnabled(true)
        h.collector.handle(snapshot(.audibleBegan, episode: ep, positionMs: 20_000, isAudible: true, clock: h.clock))
        h.clock.advance(6)
        h.collector.handle(snapshot(.paused, episode: ep, positionMs: 26_000, isAudible: false, clock: h.clock))
        await h.collector.flush()
        rows = try await h.repository.listFinalized(ownerScope: "uid-listener")
        #expect(rows.count == 2)
        #expect(rows.last?.audibleSeconds == 6)
        #expect(rows.allSatisfy { $0.ownerScope == "uid-listener" })
    }

    @Test("Uninterrupted playback automatically rearms and fires the 30s draft checkpoint repeatedly")
    func checkpointTimerRearmsContinuously() async throws {
        let zone = TimeZone(secondsFromGMT: 0)!
        let start = makeDate(2026, 3, 10, 19, 0, 0, timeZone: zone)
        let h = try await makeHarness(
            timeZone: zone, start: start, checkpointInterval: 0.05
        )
        defer { cleanUp(h.database, h.directory) }
        let ep = episode()

        // Only one transition; afterwards the clock advances with no events.
        h.collector.handle(snapshot(.audibleBegan, episode: ep, isAudible: true, clock: h.clock))
        h.clock.advance(5)
        try await waitUntil {
            try await h.repository.activeDraft(ownerScope: "uid-listener")?.audibleSeconds == 5
        }
        let draftID = try #require(try await h.repository.activeDraft(ownerScope: "uid-listener")?.id)

        h.clock.advance(1)
        try await waitUntil {
            try await h.repository.activeDraft(ownerScope: "uid-listener")?.audibleSeconds == 6
        }
        h.clock.advance(1)
        try await waitUntil {
            try await h.repository.activeDraft(ownerScope: "uid-listener")?.audibleSeconds == 7
        }
        let latest = try #require(try await h.repository.activeDraft(ownerScope: "uid-listener"))
        #expect(latest.id == draftID, "each firing updates the same draft in place")
        #expect(try await h.repository.count(ownerScope: "uid-listener") == 1)
        await h.collector.setEnabled(false)
    }

    @Test("A device timezone change splits the active slice and new audio uses the new offset")
    func timeZoneChangeSplitsActiveSlice() async throws {
        final class ZoneBox {
            var zone: TimeZone
            init(_ zone: TimeZone) { self.zone = zone }
        }
        let utc = TimeZone(secondsFromGMT: 0)!
        let start = makeDate(2026, 3, 10, 12, 0, 0, timeZone: utc)
        let box = ZoneBox(utc)
        let h = try await makeHarness(
            timeZone: utc, start: start, timeZoneProvider: { box.zone }
        )
        defer { cleanUp(h.database, h.directory) }
        let ep = episode()

        h.collector.handle(snapshot(.audibleBegan, episode: ep, isAudible: true, clock: h.clock))
        h.clock.advance(4)
        box.zone = TimeZone(secondsFromGMT: 3 * 3_600)!
        NotificationCenter.default.post(name: .NSSystemTimeZoneDidChange, object: nil)
        h.clock.advance(4)
        h.collector.handle(snapshot(.paused, episode: ep, positionMs: 8_000, isAudible: false, clock: h.clock))
        await h.collector.flush()

        var rows = try await h.repository.listFinalized(ownerScope: "uid-listener")
        #expect(rows.count == 2)
        #expect(rows.map(\.timezoneOffsetMinutes) == [0, 180])
        #expect(rows.map(\.audibleSeconds) == [4, 4])
        #expect(rows.map(\.localHour) == [12, 15])
        #expect(rows.allSatisfy { $0.localDay == "2026-03-10" })
        for row in rows {
            let projection = ListeningSessionRow.localProjection(
                startedAtMs: row.startedAtMs,
                timezoneOffsetMinutes: row.timezoneOffsetMinutes
            )
            #expect(row.localDay == projection.localDay)
            #expect(row.localHour == projection.localHour)
        }

        // A later interval uses the new live timezone.
        h.clock.advance(2)
        h.collector.handle(snapshot(
            .audibleBegan,
            episode: episode("Second", url: "https://listening.example.test/second.mp3"),
            isAudible: true, clock: h.clock
        ))
        h.clock.advance(6)
        h.collector.handle(snapshot(.paused, isAudible: false, clock: h.clock))
        await h.collector.flush()
        rows = try await h.repository.listFinalized(ownerScope: "uid-listener")
        #expect(rows.count == 3)
        #expect(rows.last?.timezoneOffsetMinutes == 180)
        #expect(rows.last?.localHour == 15)
        #expect(rows.last?.audibleSeconds == 6)
    }

    @Test("Rejected stale-generation writes never emit onFinalized")
    func staleGenerationWriteDoesNotEmitOnFinalized() async throws {
        let zone = TimeZone(secondsFromGMT: 0)!
        let start = makeDate(2026, 3, 10, 20, 0, 0, timeZone: zone)
        let h = try await makeHarness(timeZone: zone, start: start)
        defer { cleanUp(h.database, h.directory) }
        let ep = episode()

        // Simulate the persisted scope generation advancing without the
        // collector being rebound (repository rejects the write as stale).
        try await h.repository.setClearGeneration(2, ownerScope: "uid-listener")
        var finalizedEmissions = 0
        h.collector.onFinalized = { _ in finalizedEmissions += 1 }

        h.collector.handle(snapshot(.audibleBegan, episode: ep, isAudible: true, clock: h.clock))
        h.clock.advance(8)
        h.collector.handle(snapshot(.paused, episode: ep, positionMs: 8_000, isAudible: false, clock: h.clock))
        await h.collector.flush()
        #expect(try await h.repository.count(ownerScope: "uid-listener") == 0)
        #expect(finalizedEmissions == 0)
    }

    @Test("Default collector follows the live system timezone changes")
    func defaultTimeZoneProviderIsLive() async throws {
        let original = NSTimeZone.default
        defer { NSTimeZone.default = original }
        NSTimeZone.default = TimeZone(secondsFromGMT: 0)!
        let utc = TimeZone(secondsFromGMT: 0)!
        let start = makeDate(2026, 3, 10, 12, 0, 0, timeZone: utc)

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("listening-live-tz-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try await AppDatabase.openAt(
            directory.appendingPathComponent("anycast.db"), localeIdentifier: "en_US"
        )
        defer { cleanUp(database, directory) }
        let clock = ManualClock(wall: start)
        // No explicit calendar/timeZone/provider: production default must be live.
        let collector = ListeningSessionCollector(
            database: database,
            ownerScope: "uid-live",
            now: { clock.wall },
            nowMonotonic: { clock.monotonic }
        )
        await collector.prepare()
        let repository = database.listeningSessionRepository()
        let ep = episode()

        collector.handle(snapshot(.audibleBegan, episode: ep, isAudible: true, clock: clock))
        clock.advance(4)
        NSTimeZone.default = TimeZone(secondsFromGMT: 3 * 3_600)!
        NotificationCenter.default.post(name: .NSSystemTimeZoneDidChange, object: nil)
        clock.advance(4)
        collector.handle(snapshot(.paused, episode: ep, positionMs: 8_000, isAudible: false, clock: clock))
        await collector.flush()

        let rows = try await repository.listFinalized(ownerScope: "uid-live")
        #expect(rows.count == 2)
        #expect(rows.map(\.timezoneOffsetMinutes) == [0, 180])
        #expect(rows.map(\.audibleSeconds) == [4, 4])
    }

    @Test("Timezone switch first advances crossed hour boundaries in the prior timezone")
    func timeZoneSwitchAdvancesPriorZoneBoundaries() async throws {
        final class ZoneBox {
            var zone: TimeZone
            init(_ zone: TimeZone) { self.zone = zone }
        }
        let utc = TimeZone(secondsFromGMT: 0)!
        let start = makeDate(2026, 3, 10, 12, 59, 55, timeZone: utc)
        let box = ZoneBox(utc)
        let h = try await makeHarness(
            timeZone: utc, start: start, timeZoneProvider: { box.zone }
        )
        defer { cleanUp(h.database, h.directory) }
        let ep = episode()

        h.collector.handle(snapshot(.audibleBegan, episode: ep, isAudible: true, clock: h.clock))
        h.clock.advance(10) // 13:00:05 UTC; 13:00:00 hour boundary crossed first
        box.zone = TimeZone(secondsFromGMT: 3 * 3_600)!
        NotificationCenter.default.post(name: .NSSystemTimeZoneDidChange, object: nil)
        h.clock.advance(4)
        h.collector.handle(snapshot(.paused, episode: ep, positionMs: 14_000, isAudible: false, clock: h.clock))
        await h.collector.flush()

        let rows = try await h.repository.listFinalized(ownerScope: "uid-listener")
        #expect(rows.count == 3)
        #expect(rows.map(\.audibleSeconds) == [5, 5, 4])
        #expect(rows.map(\.timezoneOffsetMinutes) == [0, 0, 180])
        #expect(rows.map(\.localHour) == [12, 13, 16])
        #expect(rows.allSatisfy { $0.localDay == "2026-03-10" })
    }

    @Test("Owner transition finalizes the active draft under the old scope before switching")
    func ownerTransitionFinalizesOldScope() async throws {
        let zone = TimeZone(secondsFromGMT: 0)!
        let start = makeDate(2026, 3, 10, 17, 0, 0, timeZone: zone)
        let h = try await makeHarness(timeZone: zone, start: start, ownerScope: "uid-A")
        defer { cleanUp(h.database, h.directory) }
        let ep = episode()

        h.collector.handle(snapshot(.audibleBegan, episode: ep, isAudible: true, clock: h.clock))
        h.clock.advance(9)
        let transition = h.collector.transitionOwnerScope(to: "uid-B")
        await transition.value
        await h.collector.bindScopeGeneration(0, for: "uid-B")
        // A new snapshot under the new owner starts a separate row.
        h.collector.handle(snapshot(.audibleBegan, episode: ep, positionMs: 9_000, isAudible: true, clock: h.clock))
        h.clock.advance(7)
        h.collector.handle(snapshot(.paused, episode: ep, positionMs: 16_000, isAudible: false, clock: h.clock))
        await h.collector.flush()

        let rowsA = try await h.repository.listFinalized(ownerScope: "uid-A")
        let rowsB = try await h.repository.listFinalized(ownerScope: "uid-B")
        #expect(rowsA.count == 1 && rowsA.first?.audibleSeconds == 9)
        #expect(rowsB.count == 1 && rowsB.first?.audibleSeconds == 7)
    }
}
