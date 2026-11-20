import Foundation
import GRDB
import RChat
import Testing
@testable import RStore

private func byDay() async throws -> (SessionManager, RickDatabase) {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    await sessions.setIdleGap(0)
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

@Test func newChatBranchesASideChatFromTodaysDayChatOrOpensTheDayChat() async throws {
    let (sessions, _) = try await byDay()
    let now = Date()
    try await sessions.closeCurrentSegment(now: now)
    let day = try await sessions.beginUserTurn(now: now)
    #expect(day.startedNewSegment)
    try await say(sessions, "first", now: now)
    try await sessions.closeCurrentSegment(now: now + 5)
    let branch = try await sessions.beginUserTurn(now: now + 10)
    #expect(branch.startedNewSegment && branch.segmentID != day.segmentID)
    let side = await sessions.segment(branch.segmentID), parent = await sessions.segment(day.segmentID)
    #expect(side?.side == true && side?.parentID == day.segmentID && side?.parentDay == parent?.day && parent?.day != nil)
    let later = try await sessions.beginUserTurn(now: now + 20)
    #expect(later.segmentID == branch.segmentID && !later.startedNewSegment)
}

@Test func newChatWithNoLiveSegmentStillBranchesFromTodaysDayChat() async throws {
    let (sessions, database) = try await byDay()
    let now = Date()
    let day = try await sessions.beginUserTurn(now: now)
    try await say(sessions, "old talk", now: now)
    // A relaunch leaves no live segment; New chat on the welcome screen must still break from the day chat.
    let relaunched = SessionManager(database: database)
    await relaunched.setIdleGap(0)
    try await relaunched.closeCurrentSegment(now: now + 10)
    let fresh = try await relaunched.beginUserTurn(now: now + 15)
    #expect(fresh.startedNewSegment && fresh.segmentID != day.segmentID)
    #expect(await relaunched.segment(fresh.segmentID)?.side == true)
}

@Test func aGreetingCloseWithNoLiveSegmentStillJoinsTheDayChat() async throws {
    let (sessions, database) = try await byDay()
    let now = Date()
    let day = try await sessions.beginUserTurn(now: now)
    try await say(sessions, "old talk", now: now)
    let relaunched = SessionManager(database: database)
    await relaunched.setIdleGap(0)
    try await relaunched.closeCurrentSegment(startsFresh: false, now: now + 10)
    let next = try await relaunched.beginUserTurn(now: now + 15)
    #expect(next.segmentID == day.segmentID && !next.startedNewSegment)
}

@Test func newChatAfterRelaunchOpensAFreshChatByIdleGapToo() async throws {
    let database = try RickDatabase.inMemory()
    let first = SessionManager(database: database)
    let now = Date()
    let old = try await first.beginUserTurn(now: now)
    try await say(first, "old talk", now: now)
    let relaunched = SessionManager(database: database)
    try await relaunched.closeCurrentSegment(now: now + 5)
    let fresh = try await relaunched.beginUserTurn(now: now + 10)
    #expect(fresh.startedNewSegment && fresh.segmentID != old.segmentID)
}

@Test func closingAnEmptyGreetingKeepsTheNextMessageInTheDayChat() async throws {
    let (sessions, _) = try await byDay()
    let now = Date()
    let day = try await sessions.beginUserTurn(now: now)
    try await sessions.closeCurrentSegment(startsFresh: false, now: now + 5)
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
    let today = await sessions.today(now: now)
    let label = try #require(SessionManager.dayLabel(today))
    #expect(note.contains("branched from the \(label) chat"))
    #expect(!note.contains("secret"))
    #expect(await sessions.messages(inSegment: side).isEmpty)
}

@Test func sameDayDuplicatesFoldUnderTheNewestAndTheNewestIsReopened() async throws {
    let (sessions, database) = try await byDay()
    let now = Date()
    let session = Session(createdAt: now)
    let today = await sessions.today(now: now)
    let older = Segment(sessionId: session.id, startedAt: now - 60, preview: "a", messageCount: 2, day: today)
    let newer = Segment(sessionId: session.id, startedAt: now - 30, preview: "b", messageCount: 3, day: today)
    let other = Segment(sessionId: session.id, startedAt: now - 3 * 86_400, messageCount: 1, day: "2000-01-01")
    try await database.writer.write { db in try session.insert(db); for segment in [older, newer, other] { try segment.insert(db) } }
    let page = try await sessions.dayChats()
    #expect(page.items.map(\.day) == [today, "2000-01-01"])
    #expect(page.items[0].chat.id == newer.id && page.items[0].folded.map(\.id) == [older.id] && page.items[0].messageCount == 5)
    let first = try await sessions.dayChats(limit: 1), older2 = try await sessions.dayChats(before: today)
    #expect(first.next == today && older2.items.map(\.day) == ["2000-01-01"])
    let live = try await sessions.beginUserTurn(now: now)
    #expect(live.segmentID == newer.id)
}

@Test func aReopenedPastDayChatIsLiveOnlyUntilTheDayEnds() async throws {
    let (sessions, _) = try await byDay()
    let now = Date()
    let past = try await sessions.beginUserTurn(now: now - 3 * 86_400).segmentID
    try await say(sessions, "old", now: now - 3 * 86_400)
    try await sessions.closeCurrentSegment(now: now - 3 * 86_400 + 5)
    _ = try await sessions.resumeConversation(past, now: now)
    let same = try await sessions.beginUserTurn(now: now + 60)
    #expect(same.segmentID == past)
    let tomorrow = try await sessions.beginUserTurn(now: now + 2 * 86_400)
    let key = await sessions.today(now: now + 2 * 86_400), opened = await sessions.segment(tomorrow.segmentID)
    #expect(tomorrow.segmentID != past && opened?.day == key)
}

@Test func backgroundResultsGoToTodaysChatOrTheSideChatTheyCameFrom() async throws {
    let (sessions, _) = try await byDay()
    let now = Date()
    let past = try await sessions.beginUserTurn(now: now - 3 * 86_400).segmentID
    try await sessions.closeCurrentSegment(now: now - 3 * 86_400 + 5)
    let side = try await sessions.createSideChat(title: "S", parent: past, now: now)

    let fromSide = try await sessions.resultHome(origin: side, now: now), fromPast = try await sessions.resultHome(origin: past, now: now)
    let pastDay = await sessions.segment(past)?.day, todays = await sessions.segment(fromPast.segmentID)?.day, key = await sessions.today(now: now)
    #expect(fromSide == .init(segmentID: side, fromDay: nil))
    #expect(fromPast.segmentID != past && fromPast.fromDay == pastDay && pastDay != nil && todays == key)
    let again = try await sessions.resultHome(origin: fromPast.segmentID, now: now), none = try await sessions.resultHome(origin: nil, now: now), gone = try await sessions.resultHome(origin: "gone", now: now)
    #expect(again == .init(segmentID: fromPast.segmentID, fromDay: nil) && none == again && gone.segmentID == fromPast.segmentID && gone.fromDay == nil)
}

@Test func commandLineAndEvalChatsAreHiddenUnlessAsked() async throws {
    let (sessions, database) = try await byDay()
    let shown = try await sessions.beginUserTurn().segmentID
    let cli = try await sessions.startConversation(source: "cli")
    let eval = try await sessions.startConversation(source: "eval-run")
    let session = Session(), evalDay = Segment(sessionId: session.id, source: "eval-run", day: "2000-01-01")
    try await database.writer.write { db in try session.insert(db); try evalDay.insert(db) }
    let hidden = try await sessions.segments(), all = try await sessions.segments(includeAutomation: true)
    let days = try await sessions.dayChats(), allDays = try await sessions.dayChats(includeAutomation: true)
    #expect(hidden.items.map(\.id) == [shown] && Set(all.items.map(\.id)) == [shown, cli, eval, evalDay.id])
    #expect(days.items.map(\.chat.id) == [shown] && allDays.items.count == 2)
}

@Test func aCutOffReplyReachesTheModelMarkedAndNeverAsPlainText() {
    let cut = transcriptMessage(role: .assistant, content: [.text("Half an answ")], status: .interrupted)
    #expect(cut?.plainText == "Half an answ" + cutOffMark)
    #expect(transcriptMessage(role: .assistant, content: [.text("Done")], status: .complete)?.plainText == "Done")
    #expect(transcriptMessage(role: .assistant, content: [], status: .aborted) == nil)
}
