import Foundation
import Testing
import AnycastKit
@testable import Anycast

/// UUID-scoped Moment identity: overlapping/same-start passages coexist and
/// every edit/delete targets `(ownerScope, id)`, including summary quotes.
@MainActor
struct MomentRangeIdentityTests {

    private func openDatabase() async throws -> (AppDatabase, MomentRepository, URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("moment-range-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let database = try await AppDatabase.openAt(
            directory.appendingPathComponent("anycast.db"), localeIdentifier: "en_US"
        )
        return (database, database.momentRepository(), directory)
    }

    private func cleanup(_ database: AppDatabase, _ directory: URL) {
        try? database.queue.close()
        try? FileManager.default.removeItem(at: directory)
    }

    private func moment(
        id: UUID = UUID(),
        episode: String = "https://example.test/episode.mp3",
        start: Int,
        end: Int,
        text: String,
        source: MomentSource = .transcript
    ) -> Moment {
        Moment(
            id: id,
            enclosureURL: episode,
            rssFeedURL: "https://example.test/feed.xml",
            episodeTitle: "Episode",
            showTitle: "Show",
            artworkURL: "https://example.test/art.jpg",
            startMilliseconds: start,
            endMilliseconds: end,
            text: text,
            source: source,
            createdAt: Date(timeIntervalSince1970: 1_000)
        )
    }

    @Test("Overlapping same-start Moments are distinct by UUID; editing/deleting one preserves the other")
    func overlappingSameStartMoments() async throws {
        let (database, repository, directory) = try await openDatabase()
        defer { cleanup(database, directory) }

        let first = moment(start: 10_000, end: 10_000, text: "First line")
        let second = moment(start: 10_000, end: 12_000, text: "First line\nSecond line")
        // Same range and start as the transcript entry, different source.
        let summary = moment(start: 10_000, end: 10_000, text: "First line", source: .summaryQuote)

        #expect(try await repository.add(first, ownerScope: "") == .added)
        #expect(try await repository.add(second, ownerScope: "") == .added)
        #expect(try await repository.add(summary, ownerScope: "") == .added)
        let before = try await repository.listActive(ownerScope: "")
        #expect(before.count == 3)
        #expect(Set(before.map(\.id)) == [first.canonicalID, second.canonicalID, summary.canonicalID])

        // Note editing one UUID leaves the overlapping rows untouched.
        let updatedFirst = try #require(
            try await repository.updateNote(ownerScope: "", id: first.id, note: "Note on first")
        )
        #expect(updatedFirst.id == first.canonicalID)
        #expect(updatedFirst.note == "Note on first")
        #expect(updatedFirst.quoteText == "First line")
        #expect(updatedFirst.localRevision == 2)
        let secondStill = try #require(try await repository.fetch(ownerScope: "", id: second.id))
        #expect(secondStill.note == nil)
        #expect(secondStill.quoteText == "First line\nSecond line")
        #expect(secondStill.localRevision == 1)
        let summaryStill = try #require(try await repository.fetch(ownerScope: "", id: summary.id))
        #expect(summaryStill.source == "summary_quote")
        #expect(summaryStill.note == nil)

        // Deleting by UUID removes only that one row.
        #expect(try await repository.remove(id: first.id, ownerScope: "") == true)
        let remaining = try await repository.listActive(ownerScope: "")
        #expect(Set(remaining.map(\.id)) == [second.canonicalID, summary.canonicalID])
        #expect(try await repository.fetch(ownerScope: "", id: second.id)?.quoteText == "First line\nSecond line")
        #expect(try await repository.fetch(ownerScope: "", id: summary.id)?.source == "summary_quote")
    }

    @Test("MomentsWriteQueue note updates and deletes are UUID-scoped")
    func writeQueueUUIDScoped() async throws {
        let (database, repository, directory) = try await openDatabase()
        defer { cleanup(database, directory) }

        let auth = AuthController()
        let queue = MomentsWriteQueue(
            repository: repository,
            auth: auth,
            importGate: MomentsImportGate.resolved()
        )
        let first = moment(start: 5_000, end: 5_000, text: "One")
        let second = moment(start: 5_000, end: 6_000, text: "One\nTwo")
        #expect(try await repository.add(first, ownerScope: "") == .added)
        #expect(try await repository.add(second, ownerScope: "") == .added)

        let noteResult = await queue.updateNote(id: second.id, note: "Second note").value
        #expect((try? noteResult.get()) == true)
        #expect(try await repository.fetch(ownerScope: "", id: second.id)?.note == "Second note")
        #expect(try await repository.fetch(ownerScope: "", id: first.id)?.note == nil)

        let removeResult = await queue.remove(id: first.id).value
        #expect((try? removeResult.get()) == true)
        let rows = try await repository.listActive(ownerScope: "")
        #expect(rows.map(\.id) == [second.canonicalID])
        #expect(rows.first?.note == "Second note")
    }

    @Test("Summary quote lookup/removal targets its own UUID, never a transcript Moment at the same second")
    func summaryQuoteUUIDTargeting() async throws {
        let (database, repository, directory) = try await openDatabase()
        defer { cleanup(database, directory) }

        let episode = EpisodeSummaryEpisode(
            enclosureURL: "https://example.test/episode.mp3",
            rssFeedURL: "https://example.test/feed.xml",
            title: "Episode",
            showTitle: "Show",
            artworkURL: nil,
            detectedLanguage: "en"
        )
        let quote = V2SummaryQuote(
            text: "Translated quote",
            originalText: "Original quote",
            timestampSeconds: 60
        )
        let candidate = try #require(
            EpisodeSummaryMomentFactory.moment(for: quote, episode: episode)
        )
        let transcript = moment(
            start: 60_000, end: 60_000, text: "Original quote", source: .transcript
        )

        #expect(try await repository.add(transcript, ownerScope: "") == .added)
        #expect(try await repository.add(candidate, ownerScope: "") == .added)
        let active = try await repository.listActiveMoments(ownerScope: "")
        #expect(active.count == 2)

        let existing = try #require(
            EpisodeSummaryMomentFactory.existingMoment(for: quote, episode: episode, in: active)
        )
        #expect(existing.id == candidate.id)
        #expect(existing.source == .summaryQuote)

        // Removing the quote's Moment by UUID keeps the transcript Moment.
        #expect(try await repository.remove(id: existing.id, ownerScope: "") == true)
        let remaining = try await repository.listActiveMoments(ownerScope: "")
        #expect(remaining.map(\.id) == [transcript.id])
        #expect(remaining.first?.source == .transcript)
        #expect(remaining.first?.startMilliseconds == 60_000)

        // A quote whose text no longer matches finds no Moment.
        let differentQuote = V2SummaryQuote(
            text: "Other", originalText: "Different quote", timestampSeconds: 60
        )
        #expect(EpisodeSummaryMomentFactory.existingMoment(
            for: differentQuote, episode: episode, in: remaining
        ) == nil)
    }

    @Test("Summary quote dedup keys on normalized quote text so distinct quotes at one second coexist")
    func summaryQuoteNormalizedDedup() async throws {
        let (database, repository, directory) = try await openDatabase()
        defer { cleanup(database, directory) }

        let first = moment(
            start: 60_000, end: 60_000, text: "First summary quote", source: .summaryQuote
        )
        let second = moment(
            start: 60_000, end: 60_000, text: "Second summary quote", source: .summaryQuote
        )
        #expect(try await repository.add(first, ownerScope: "") == .added)
        #expect(try await repository.add(second, ownerScope: "") == .added)
        #expect(try await repository.listActive(ownerScope: "").count == 2)

        // Same quote with different whitespace normalizes to the same text.
        let normalizedDuplicate = moment(
            start: 60_000, end: 60_000, text: "  First   summary\nquote  ", source: .summaryQuote
        )
        #expect(try await repository.add(normalizedDuplicate, ownerScope: "") == .duplicate)
        let duplicate = try #require(
            try await repository.findDuplicate(of: normalizedDuplicate, ownerScope: "")
        )
        #expect(duplicate.id == first.canonicalID)

        // Exact quote text resolves the right summary row for editing/removal.
        let episode = EpisodeSummaryEpisode(
            enclosureURL: "https://example.test/episode.mp3",
            rssFeedURL: nil, title: "Episode", showTitle: "Show", artworkURL: nil, detectedLanguage: "en"
        )
        let quote = V2SummaryQuote(
            text: "First summary quote", originalText: nil, timestampSeconds: 60
        )
        let active = try await repository.listActiveMoments(ownerScope: "")
        #expect(EpisodeSummaryMomentFactory.existingMoment(
            for: quote, episode: episode, in: active
        )?.id == first.id)
    }

    @Test("Atomic sync snapshot pairs pending/rejected counts with a mutation sequence and requeue updates it")
    func syncSnapshotAndRequeue() async throws {
        let (database, repository, directory) = try await openDatabase()
        defer { cleanup(database, directory) }

        let kept = moment(start: 10_000, end: 10_000, text: "Pending")
        #expect(try await repository.add(kept, ownerScope: "") == .added)
        var snapshot = try await repository.syncSnapshot(ownerScope: "")
        #expect(snapshot.pendingCount == 1)
        #expect(snapshot.rejectedCount == 0)
        #expect(snapshot.localMutationSequence == 1)

        let row = try #require(try await repository.fetch(ownerScope: "", id: kept.id))
        #expect(try await repository.markSyncRejected(
            ownerScope: "", id: row.id, expectedRevision: row.localRevision
        ))
        snapshot = try await repository.syncSnapshot(ownerScope: "")
        #expect(snapshot.pendingCount == 0)
        #expect(snapshot.rejectedCount == 1)
        #expect(snapshot.localMutationSequence == 1)
        #expect(try await repository.listRejected(ownerScope: "").map(\.id) == [kept.canonicalID])

        // Editing the rejected Moment resets rejection, marks dirty, and
        // advances the mutation sequence.
        let edited = try #require(
            try await repository.updateNote(ownerScope: "", id: kept.id, note: "Edited")
        )
        #expect(edited.localRevision == row.localRevision + 1)
        snapshot = try await repository.syncSnapshot(ownerScope: "")
        #expect(snapshot.pendingCount == 1)
        #expect(snapshot.rejectedCount == 0)
        #expect(snapshot.localMutationSequence == 2)

        // Reject again and explicitly requeue at the user's request.
        #expect(try await repository.markSyncRejected(
            ownerScope: "", id: edited.id, expectedRevision: edited.localRevision
        ))
        #expect(try await repository.requeueRejected(ownerScope: "") == 1)
        snapshot = try await repository.syncSnapshot(ownerScope: "")
        #expect(snapshot.pendingCount == 1)
        #expect(snapshot.rejectedCount == 0)
        #expect(snapshot.localMutationSequence == 3)
        #expect(try await repository.requeueRejected(ownerScope: "") == 0)
    }

    @Test("Guarded write queue rejects stale A-opened submissions after A -> B or A -> nil")
    func staleSessionRejectedByQueue() async throws {
        let (database, repository, directory) = try await openDatabase()
        defer { cleanup(database, directory) }

        let auth = AuthController()
        auth.setCurrentUID("uid-A")
        let queue = MomentsWriteQueue(
            repository: repository, auth: auth, importGate: MomentsImportGate.resolved()
        )
        let seed = moment(start: 1_000, end: 1_000, text: "A row")
        #expect((try? await queue.add(seed).value.get()) == .added)

        let staleSession = queue.currentSession()
        #expect(staleSession.ownerScope == "uid-A")
        let draft = moment(start: 2_000, end: 2_000, text: "Stale draft")

        for next in ["uid-B", nil] {
            auth.setCurrentUID(next)
            #expect(!queue.isCurrent(staleSession))

            let addResult = await queue.add(draft, session: staleSession).value
            guard case .failure = addResult else {
                Issue.record("stale add must fail")
                continue
            }
            let noteResult = await queue.updateNote(
                id: seed.id, note: "Stale note", session: staleSession
            ).value
            guard case .failure = noteResult else {
                Issue.record("stale note update must fail")
                continue
            }
            let removeResult = await queue.remove(id: seed.id, session: staleSession).value
            guard case .failure = removeResult else {
                Issue.record("stale delete must fail")
                continue
            }
            let nextScope = next ?? ""
            #expect(try await repository.listActive(ownerScope: nextScope).isEmpty)
            #expect(try await repository.fetch(ownerScope: "uid-A", id: seed.id)?.deletedAt == nil)
            #expect(try await repository.fetch(ownerScope: "uid-A", id: seed.id)?.note == nil)
            auth.setCurrentUID("uid-A")
        }
    }

    @Test("Queue pairing aligns reads and writes when a custom queue or database is injected")
    func queuePairingAlignment() async throws {
        let first = try await MomentsTestContextFixture.make()
        defer { first.cleanUp() }
        let other = try await MomentsTestContextFixture.make()
        defer { other.cleanUp() }

        let mismatched = MomentsWriteQueue.paired(
            context: first.context,
            repository: first.repository,
            queue: other.writeQueue,
            database: first.database
        )
        #expect(mismatched.queue === other.writeQueue)
        #expect(mismatched.repository.database === other.database)

        let databaseOnly = MomentsWriteQueue.paired(
            context: first.context,
            database: other.database
        )
        #expect(databaseOnly.repository.database === other.database)
        #expect(databaseOnly.queue.repository.database === other.database)
        #expect(databaseOnly.queue !== first.writeQueue)

        let defaultPaired = MomentsWriteQueue.paired(context: first.context)
        #expect(defaultPaired.queue === first.writeQueue)
        #expect(defaultPaired.repository.database === first.database)
    }
}
