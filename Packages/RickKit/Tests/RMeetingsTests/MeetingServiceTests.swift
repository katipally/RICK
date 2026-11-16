import Foundation
import SQLite3
import Synchronization
import Testing
import RHome
import RStore
@testable import RMeetings

private final class Clock: Sendable {
    private let value = Mutex(Date())
    func now() -> Date { value.withLock { $0 } }
    func advance(_ seconds: TimeInterval) { value.withLock { $0 += seconds } }
}

@Test func aCallThatJoinsWhileTheCalendarOffersReplacesThatOfferWithTheCallItself() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("service-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = MeetingStore(database: try await MeetingDatabase.open(directory: directory), directory: directory)
    let clock = Clock(), held = Mutex<[AudioProcess]>([])
    let event = UpcomingEvent(id: "e", title: "Sync", start: clock.now() - 30, end: clock.now() + 1800, location: "https://zoom.us/j/9")
    let settings = { var on = RickSettings(); on.meetingsEnabled = true; return on }()
    let detector = MeetingDetector(calendar: { [event] }, focusedURL: { nil }, processes: { held.withLock { $0 } }, now: { clock.now() }, windows: nil)
    let service = MeetingService(store: store, settings: { settings }, detector: detector, summarize: { _ in MeetingSummary(summary: "") })
    service.start()

    var offers = service.signals.makeAsyncIterator(), retractions = service.withdrawn.makeAsyncIterator()
    let early = try #require(await offers.next())
    #expect(early.candidate.source == .calendar)

    held.withLock { $0 = [AudioProcess(objectID: 2, pid: 11, bundleID: "us.zoom.xos.helper", isRunningInput: true, isRunningOutput: true)] }
    detector.evaluate()
    clock.advance(DetectorState.stableFor + 1)
    detector.evaluate()
    let call = try #require(await offers.next())
    #expect(call.candidate.source == .callApp && call.candidate.bundleID == "us.zoom.xos" && call.candidate.eventID == "e")
    #expect(await retractions.next() == early.id)
    await service.shutdown()
}

@Test func aMeetingOrLineWithAnUnreadableValueIsSkippedInListsAndThrowsOnItsOwn() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("unreadable-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = MeetingStore(database: try await MeetingDatabase.open(directory: directory), directory: directory)
    let good = try await store.create(NewMeeting(title: "Good")), bad = try await store.create(NewMeeting(title: "Bad", started: Date().addingTimeInterval(-60)))
    try await store.replaceLines(meeting: good.id, [MeetingLine(channel: .me, startMS: 0, endMS: 10, text: "kept"), MeetingLine(channel: .them, startMS: 20, endMS: 30, text: "broken")])
    try await store.database.writer.write { db in
        try db.execute(sql: "UPDATE meetings SET ended_at = 'garbage' WHERE id = ?", arguments: [bad.id])
        try db.execute(sql: "UPDATE lines SET end_ms = 'garbage' WHERE text = 'broken'")
    }
    #expect(try await store.meetings(limit: 10).map(\.id) == [good.id])
    await #expect(throws: (any Error).self) { try await store.record(id: bad.id) }
    #expect(try await store.lines(meeting: good.id).map(\.text) == ["kept"])
}
@Test func aMeetingWriteThatFindsTheDatabaseLockedByAnotherProcessReadsAsBusy() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("busy-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = MeetingStore(database: try await MeetingDatabase.open(directory: directory), directory: directory)
    let meeting = try await store.create(NewMeeting(title: "Held"))
    var other: OpaquePointer?
    #expect(sqlite3_open(directory.appendingPathComponent(MeetingDatabase.fileName).path, &other) == SQLITE_OK)
    defer { sqlite3_close(other) }
    #expect(sqlite3_exec(other, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK)
    let writes: [() async throws -> Void] = [
        { _ = try await store.create(NewMeeting(title: "Blocked")) },
        { try await store.finishRecording(id: meeting.id, ended: .now, reason: .manual) },
        { try await store.setState(id: meeting.id, .failed) },
        { try await store.setNote(id: meeting.id, "note") },
        { try await store.finish(id: meeting.id, summary: MeetingSummary(summary: "s", actionItems: [], facts: [])) },
        { try await store.replaceLines(meeting: meeting.id, []) },
        { try await store.setActionItem(id: 1, status: .dismissed) },
        { try await store.setFact(id: 1, status: .dismissed) },
        { try await store.delete(id: meeting.id) }
    ]
    for write in writes {
        do { try await write(); Issue.record("the write should have thrown") } catch { #expect(error is DatabaseBusyError, "\(error)") }
    }
}
