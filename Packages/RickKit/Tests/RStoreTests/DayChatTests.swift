import Foundation
import GRDB
import RChat
import Testing
@testable import RStore

private func byDay() async throws -> (SessionManager, RickDatabase) {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    return (sessions, database)
}

private func say(_ sessions: SessionManager, _ text: String, to segment: String? = nil, now: Date = .now) async throws {
    try await sessions.append(role: .user, content: [.text(text)], status: .complete, to: segment, now: now)
}

@Test func parentColumnIsAddedToAnOldDatabaseWithoutBackfill() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-parent-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    var database: RickDatabase? = try await RickDatabase.open(directory: root)
    let session = Session(), old = Segment(sessionId: session.id, day: "2026-11-01")
    try await database!.writer.write { db in
        try session.insert(db); try old.insert(db)
        try db.execute(sql: "DROP INDEX segment_parent")
        try db.execute(sql: "ALTER TABLE segment DROP COLUMN parent_id")
        try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = 'segment_parent'")
    }
    try await database!.close()
    database = try await RickDatabase.open(directory: root)
    let columns = try await database!.reader.read { try $0.columns(in: "segment").map(\.name) }
    #expect(columns.contains("parent_id"))
    let summary = await SessionManager(database: database!).segment(old.id)
    #expect(summary?.parentID == nil && summary?.parentDay == nil && summary?.day == "2026-11-01")
}

@Test func aNewerMainThreadFromAnotherDeviceIsFollowedAndAChatWithoutADayIsNot() async throws {
    let (sessions, database) = try await byDay()
    let now = Date()
    let old = try await sessions.beginUserTurn(now: now).segmentID
    let day = await sessions.segment(old)?.day
    let session = Session(), newer = Segment(sessionId: session.id, startedAt: now + 60, source: "phone", day: day)
    try await database.writer.write { try session.insert($0); try newer.insert($0) }
    #expect(await sessions.newerMainThread(than: old) == newer.id)
    #expect(await sessions.newerMainThread(than: nil) == newer.id)
    #expect(await sessions.newerMainThread(than: newer.id) == nil)
    let other = try await sessions.startConversation(source: "notch")
    #expect(await sessions.newerMainThread(than: other) == nil)
    await sessions.noteRemoteChange([newer.id])
    #expect(try await sessions.beginUserTurn(now: now + 120).segmentID == newer.id)
}

@Test func aMessageAnotherDeviceTookBackCountsAsMissing() async throws {
    let (sessions, _) = try await byDay()
    let id = try await sessions.beginUserTurn().segmentID
    let message = try await sessions.append(role: .assistant, content: [.text("hi")], status: .complete, to: id)
    #expect(await sessions.missing(ofMessages: [message]).isEmpty)
    try await sessions.deactivateMessage(message)
    #expect(await sessions.missing(ofMessages: [message]) == [message])
}

@Test func closingAnEmptyGreetingKeepsTheNextMessageInTheDayChat() async throws {
    let (sessions, _) = try await byDay()
    let now = Date()
    let day = try await sessions.beginUserTurn(now: now)
    try await sessions.closeCurrentSegment(now: now + 5)
    let next = try await sessions.beginUserTurn(now: now + 10)
    #expect(next.segmentID == day.segmentID && !next.startedNewSegment)
    let chat = await sessions.segment(next.segmentID)
    #expect(chat?.side == false)
}

@Test func theSideChatNoteNamesTheParentDayAndNeverCarriesItsMessages() async throws {
    let (sessions, _) = try await byDay()
    let now = Date()
    let day = try await sessions.beginUserTurn(now: now).segmentID
    try await say(sessions, "secret parent talk", now: now)
    let side = try await sessions.createSideChat(title: "Topic", parent: day, now: now)
    let note = try #require(await sessions.sideNote(for: side))
    let label = try #require(await sessions.segment(day)?.day.flatMap(SessionManager.dayLabel))
    #expect(note.contains("branched from the \(label) chat"))
    #expect(!note.contains("secret"))
    #expect(await sessions.messages(inSegment: side).isEmpty)
}

@Test func theNewestSameDayChatIsTheMainThreadAndIsReopened() async throws {
    let (sessions, database) = try await byDay()
    let now = Date()
    let session = Session(createdAt: now)
    let today = "2000-01-02"
    let older = Segment(sessionId: session.id, startedAt: now - 60, preview: "a", messageCount: 2, day: today)
    let newer = Segment(sessionId: session.id, startedAt: now - 30, preview: "b", messageCount: 3, day: today)
    let other = Segment(sessionId: session.id, startedAt: now - 3 * 86_400, messageCount: 1, day: "2000-01-01")
    try await database.writer.write { db in try session.insert(db); for segment in [older, newer, other] { try segment.insert(db) } }
    let live = try await sessions.beginUserTurn(now: now)
    #expect(live.segmentID == newer.id)
}

@Test func commandLineAndEvalChatsAreHiddenUnlessAsked() async throws {
    let (sessions, database) = try await byDay()
    let shown = try await sessions.beginUserTurn().segmentID
    let cli = try await sessions.startConversation(source: "cli")
    let eval = try await sessions.startConversation(source: "eval-run")
    let session = Session(), evalDay = Segment(sessionId: session.id, source: "eval-run", day: "2000-01-01")
    try await database.writer.write { db in try session.insert(db); try evalDay.insert(db) }
    let hidden = try await sessions.segments(), all = try await sessions.segments(includeAutomation: true)
    #expect(hidden.items.map(\.id) == [shown] && Set(all.items.map(\.id)) == [shown, cli, eval, evalDay.id])
}

@Test func aCutOffReplyReachesTheModelMarkedAndNeverAsPlainText() {
    let cut = transcriptMessage(role: .assistant, content: [.text("Half an answ")], status: .interrupted)
    #expect(cut?.plainText == "Half an answ" + cutOffMark)
    #expect(transcriptMessage(role: .assistant, content: [.text("Done")], status: .complete)?.plainText == "Done")
    #expect(transcriptMessage(role: .assistant, content: [], status: .aborted) == nil)
}
