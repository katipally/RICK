import Foundation
import GRDB
import RHome
import Testing
@testable import RSources

private let now = Date(timeIntervalSince1970: 1_800_000_000)
private func ts(_ hoursAgo: Double) -> Int64 { Int64(now.addingTimeInterval(-hoursAgo * 3_600).timeIntervalSince1970) }

private func message(_ db: Database, _ id: Int, _ hoursAgo: Double, chat: String = "+14155550123", handle: String = "+14155550123", mine: Bool = false, _ text: String) throws {
    try db.execute(sql: "INSERT INTO messages (id, ts, handle, chat, from_me, text) VALUES (?, ?, ?, ?, ?, ?)", arguments: [id, ts(hoursAgo), handle, chat, mine, text])
}

private func mail(_ db: Database, _ id: Int, _ hoursAgo: Double, from: String = "sam@example.com", _ subject: String, box: String = "INBOX") throws {
    try db.execute(sql: "INSERT INTO mail (id, ts, sender, subject, mailbox) VALUES (?, ?, ?, ?, ?)", arguments: [id, ts(hoursAgo), from, subject, box])
}

private func store(_ fill: @Sendable (Database) throws -> Void) async throws -> AttentionStore {
    let database = try SourceDatabase.inMemory()
    try await database.writer.write { try fill($0) }
    return AttentionStore(database: database)
}

private func matters(_ store: AttentionStore) async throws -> [AttentionMatter] {
    let keys = try await store.database.writer.read { db in try String.fetchAll(db, sql: "SELECT key FROM attention_matters ORDER BY key") }
    return try await store.matters(keys)
}

@Test func anUnansweredQuestionInAOneToOneChatIsAReplyOwed() async throws {
    let store = try await store { try message($0, 1, 5, "Can you send the deck?") }
    #expect(try await store.scan(.messages, now: now) == 1)
    let found = try await matters(store)
    #expect(found.map(\.key) == ["reply:messages:+14155550123"])
    #expect(found[0].state == .candidate && found[0].revision == 1 && found[0].score <= AttentionStore.unjudgedCeiling)
}

@Test func anAnsweredChatAGroupAndAShortCodeAreNotOwed() async throws {
    let store = try await store {
        try message($0, 1, 5, "Can you send it?")
        try message($0, 2, 4, mine: true, "Sent")
        try message($0, 3, 5, chat: "chat123456789", "Who is coming?")
        try message($0, 4, 5, chat: "Family", "Dinner?")
        try message($0, 5, 5, chat: "12345", handle: "12345", "Reply YES to confirm?")
        try message($0, 6, 5, chat: "a@b.com", handle: "a@b.com", "Thanks, see you")
    }
    try await store.scan(.messages, now: now)
    #expect(try await matters(store).isEmpty)
}

@Test func aReplyIsOnlyReadyOnceItHasWaitedTwoHours() async throws {
    let store = try await store { try message($0, 1, 0.5, "Are you free later?") }
    try await store.scan(.messages, now: now)
    #expect(try await store.due(now: now).isEmpty)
    #expect(try await store.due(now: now.addingTimeInterval(2 * 3_600)).count == 1)
}

@Test func theMessageCursorMakesAnIdleScanFreeAndAnAnswerResolvesTheMatter() async throws {
    let store = try await store { try message($0, 1, 5, "Can you send it?") }
    try await store.scan(.messages, now: now)
    #expect(try await store.scan(.messages, now: now) == 0)
    try await store.database.writer.write { try message($0, 2, 1, mine: true, "On it") }
    try await store.scan(.messages, now: now)
    #expect(try await matters(store).first?.state == .resolved)
}

@Test func theKeyIsStableAndANewMessageBumpsTheRevision() async throws {
    let store = try await store { try message($0, 1, 9, "Can you send it?") }
    try await store.scan(.messages, now: now)
    try await store.database.writer.write { try message($0, 2, 6, "Hello? Any update") }
    try await store.scan(.messages, now: now)
    let found = try await matters(store)
    #expect(found.count == 1 && found[0].revision == 2 && found[0].change == .newInbound)
}

@Test func onlyANewMessageOrAChangedConditionReopensAMatterThatIsOver() async throws {
    let store = try await store { try message($0, 1, 9, "Can you send it?") }
    try await store.scan(.messages, now: now)
    let key = "reply:messages:+14155550123"
    try await store.end(key, as: .done)
    try await store.database.writer.write { try message($0, 2, 6, "Any update?") }
    try await store.scan(.messages, now: now)
    #expect(try await matters(store).first?.state == .candidate)
    let event = AttentionEvent(id: "e1", title: "Sync", start: now.addingTimeInterval(7_200), end: now.addingTimeInterval(9_000), attendees: ["Sam"])
    try await store.applyCalendar([event], now: now)
    try await store.end("prep:cal:e1", as: .dismissed)
    var moved = event
    moved.start = moved.start.addingTimeInterval(1_800); moved.end = moved.end.addingTimeInterval(1_800)
    try await store.applyCalendar([moved], now: now)
    let prep = try await store.matters(["prep:cal:e1"])[0]
    #expect(prep.state == .dismissed && prep.revision == 2 && prep.change == .deadlineMoved)
    moved.attendees = ["Sam", "Alex"]
    try await store.applyCalendar([moved], now: now)
    #expect(try await store.matters(["prep:cal:e1"])[0].state == .open)
}

@Test func mailFromAKnownThreadIsOwedUntilSomethingIsSentOnTheSubject() async throws {
    let store = try await store {
        try mail($0, 1, 30, "Budget", box: "Sent Messages")
        try mail($0, 2, 5, "Re: Budget")
        try mail($0, 3, 5, from: "noreply@shop.com", "Re: Budget")
        try mail($0, 4, 5, from: "stranger@x.com", "Hello")
    }
    try await store.scan(.mail, now: now)
    #expect(try await matters(store).map(\.key) == ["reply:mail:budget:mail:sam@example.com"])
    try await store.database.writer.write { try mail($0, 5, 1, "RE: re: budget", box: "Sent") }
    try await store.scan(.mail, now: now)
    #expect(try await matters(store).first?.state == .resolved)
}

@Test func subjectsNormalizeWithoutReplyPrefixes() {
    #expect(AttentionScan.normalized("Re: FWD: RE[2]:  Budget  Q4") == "budget q4")
}

@Test func overlappingBusyEventsConflictAndAllDayOrFreeOnesDoNot() async throws {
    func event(_ id: String, _ from: Double, _ to: Double, busy: Bool = true, allDay: Bool = false) -> AttentionEvent {
        AttentionEvent(id: id, title: id, start: now.addingTimeInterval(from * 3_600), end: now.addingTimeInterval(to * 3_600), allDay: allDay, busy: busy)
    }
    let found = AttentionScan.calendar([event("b", 3, 5), event("a", 2, 4), event("c", 4.5, 6, busy: false), event("d", 2, 8, allDay: true), event("e", 6, 7)], now: now)
    #expect(found.filter { $0.kind == .conflict }.map(\.key) == ["conflict:cal:a|b"])
}

@Test func prepNeedsInviteesOrALinkAndAVanishedEventIsResolved() async throws {
    let store = try await store { _ in }
    let solo = AttentionEvent(id: "s", title: "Focus", start: now.addingTimeInterval(3_600), end: now.addingTimeInterval(7_200))
    let call = AttentionEvent(id: "c", title: "Call", start: now.addingTimeInterval(3_600), end: now.addingTimeInterval(7_200), hasLink: true)
    try await store.applyCalendar([solo, call], now: now)
    #expect(try await store.matters(["prep:cal:s", "prep:cal:c"]).map(\.key) == ["prep:cal:c"])
    try await store.applyCalendar([], now: now)
    #expect(try await store.matters(["prep:cal:c"])[0].state == .resolved)
}

@Test func wipeAndPurgeRemoveMatters() async throws {
    let store = try await store { try message($0, 1, 5, "Can you send it?") }
    try await store.scan(.messages, now: now)
    try await store.database.wipe(.messages)
    #expect(try await matters(store).isEmpty)
    try await store.scan(.messages, now: now)
    try await store.database.purge(before: now.addingTimeInterval(86_400))
    #expect(try await matters(store).isEmpty)
}

@Test func theDueReadUsesItsIndexAndALimit() async throws {
    let store = try await store { _ in }
    let plan = try await store.database.writer.read { db in
        try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT key FROM attention_matters WHERE state IN ('candidate', 'open', 'nudged') AND next_check <= ? ORDER BY next_check LIMIT 12", arguments: [0]).map { $0["detail"] as String }.joined(separator: " ")
    }
    #expect(plan.contains("attention_due"))
    let chat = try await store.database.writer.read { db in
        try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT id FROM messages WHERE chat = ? ORDER BY ts DESC, id DESC LIMIT 1", arguments: ["x"]).map { $0["detail"] as String }.joined(separator: " ")
    }
    #expect(chat.contains("messages_chat_ts"))
}

@Test func aSearchTokenChangesWhenMailArrivesAndIsUnavailableWhenOff() async throws {
    let database = try SourceDatabase.inMemory()
    let off = await SourcesService(database: database, environment: SourcesEnvironment(), settings: { RickSettings() })
    #expect(await off.changeToken(origin: .mail, query: nil) == .unavailable("Mail is off under Sources, so nothing was checked."))
    var settings = RickSettings()
    settings.sources.set(.mail, on: true)
    let enabled = settings
    let on = await SourcesService(database: database, environment: SourcesEnvironment(), settings: { enabled })
    guard case .token(let before) = await on.changeToken(origin: .mail, query: "budget") else { Issue.record("no token"); return }
    try await database.writer.write { try mail($0, 1, 1, "Budget") }
    guard case .token(let after) = await on.changeToken(origin: .mail, query: "budget") else { Issue.record("no token"); return }
    #expect(before != after)
}
