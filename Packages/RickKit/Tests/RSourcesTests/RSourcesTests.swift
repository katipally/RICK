import Foundation
import SQLite3
import RHome
import Testing
@testable import RSources

private var calendar: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}

private func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
    calendar.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour, minute: minute))!
}

@Test func aSiteOpenedAtAboutTheSameTimeOnThreeWeekdaysIsAHabit() {
    let uses = [Use(key: "site:linear", label: "Linear", at: at(2, 9, 5)), Use(key: "site:linear", label: "Linear", at: at(3, 9, 20)),
                Use(key: "site:linear", label: "Linear", at: at(4, 9, 40)), Use(key: "site:mail", label: "Mail", at: at(2, 9)), Use(key: "site:mail", label: "Mail", at: at(3, 15))]
    let found = HabitDetector.detect(uses, now: at(6, 12), calendar: calendar)
    #expect(found.map(\.key) == ["site:linear"])
    #expect(found.first?.days == 3)
}

@Test func weekendsAndSpreadOutTimesAreNotHabits() {
    let weekend = [Use(key: "a", label: "A", at: at(7, 9)), Use(key: "a", label: "A", at: at(8, 9)), Use(key: "a", label: "A", at: at(1, 9))]
    #expect(HabitDetector.detect(weekend, now: at(9, 12), calendar: calendar).isEmpty)
    let spread = [Use(key: "b", label: "B", at: at(2, 8)), Use(key: "b", label: "B", at: at(3, 12)), Use(key: "b", label: "B", at: at(4, 16))]
    #expect(HabitDetector.detect(spread, now: at(6, 12), calendar: calendar).isEmpty)
}

@Test func onlyTheLastTenWeekdaysCount() {
    let old = (0..<3).map { Use(key: "c", label: "C", at: at(2 + $0, 9)) }
    #expect(HabitDetector.detect(old, now: at(30, 12), calendar: calendar).isEmpty)
}

@Test func anArchivedMessageGivesItsString() {
    var data = Data([0x04, 0x0B]) + Data("streamtyped".utf8) + Data([0x81, 0xE8, 0x03, 0x84, 0x01, 0x40, 0x84, 0x84, 0x84, 0x12]) + Data("NSAttributedString".utf8)
    data += Data([0x00, 0x84, 0x84, 0x08]) + Data("NSObject".utf8) + Data([0x00, 0x85, 0x92, 0x84, 0x84, 0x84, 0x08]) + Data("NSString".utf8)
    data += Data([0x01, 0x94, 0x84, 0x01, 0x2B, 0x05]) + Data("hello".utf8) + Data([0x86, 0x84])
    #expect(AttributedBodyText.decode(data) == "hello")
    #expect(AttributedBodyText.decode(Data("no archive".utf8)) == nil)
}

@Test func phonesAndEmailsNormalizeToOneKeyEach() {
    #expect(Identifier.key("+1 (415) 555-0123") == Identifier.key("4155550123"))
    #expect(Identifier.key(" Alex@Example.com ") == "mail:alex@example.com")
    #expect(Identifier.key("Apple") == nil)
}

@Test func aSourceIsReadableOffThisMacOnlyAsTheCloudChoiceSays() {
    var sources = SourcesSettings()
    #expect(sources.readable(leavesMac: false, askedFirst: true) == [.calendar, .meetings])
    sources.set(.messages, on: true)
    sources.set(.mail, on: true)
    sources.cloud["mail"] = .allowed
    sources.cloud["messages"] = .never
    let away = sources.readable(leavesMac: true, askedFirst: true)
    #expect(away == [.mail, .calendar])
    sources.cloud["messages"] = .ask
    #expect(sources.readable(leavesMac: true, askedFirst: false) == [.mail, .calendar])
    #expect(sources.readable(leavesMac: true, askedFirst: true).contains(.messages))
}

@Test func theGraphMergesAPhoneAndAnEmailWhenContactsLinksThem() async throws {
    let database = try SourceDatabase.inMemory()
    let graph = PersonalGraph(database: database)
    let now = Date()
    try await graph.record([[Mention(kind: .person, key: "tel:4155550123", name: "+14155550123", origin: .messages, at: now, weight: 3)],
                            [Mention(kind: .person, key: "mail:alex@example.com", name: "Alex Smith", origin: .mail, at: now, weight: 2)]])
    try await graph.record([[Mention(kind: .person, key: "tel:4155550123", aliases: ["mail:alex@example.com"], name: "Alex Smith", origin: nil, at: now, weight: 0)]])
    let found = try await graph.find("alex", kinds: [.person], allowed: PersonalOrigin.mask([.messages, .mail]), from: nil, to: nil, limit: 10)
    #expect(found.count == 1)
    #expect(found.first?.count == 5)
    let named = try await graph.mentioned(in: "Did Alex reply?", allowed: PersonalOrigin.mask([.mail]), limit: 3)
    #expect(named.map(\.name) == ["Alex Smith"])
    let hidden = try await graph.mentioned(in: "Did Alex reply?", allowed: PersonalOrigin.mask([.browser]), limit: 3)
    #expect(hidden.isEmpty)
}

@Test func sweepRemovesOnlyOldRickSourceFoldersOfOurs() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("sweep-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let fm = FileManager.default
    let (stale, fresh, other) = ("rick-source-old", "rick-source-new", "unrelated-old")
    for name in [stale, fresh, other] { try fm.createDirectory(at: root.appendingPathComponent(name), withIntermediateDirectories: true) }
    let old = Date(timeIntervalSinceNow: -2 * SQLiteAccess.staleCopyAge)
    for name in [stale, other] { try fm.setAttributes([.modificationDate: old], ofItemAtPath: root.appendingPathComponent(name).path) }
    SQLiteAccess.sweepStaleCopies(in: root)
    #expect(Set(try fm.contentsOfDirectory(atPath: root.path)) == [fresh, other])
}

@Test func aChromiumCursorPastTheNewestVisitIsRederivedAfterAProfileReset() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("browser-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let history = folder.appendingPathComponent("History")
    var handle: OpaquePointer?
    #expect(sqlite3_open(history.path, &handle) == SQLITE_OK)
    let visitedAt = (Int64(Date.now.timeIntervalSince1970) + SQLiteAccess.webkitEpoch) * 1_000_000
    let sql = """
        CREATE TABLE urls (id INTEGER PRIMARY KEY, url TEXT, title TEXT);
        CREATE TABLE visits (id INTEGER PRIMARY KEY, url INTEGER, visit_time INTEGER);
        INSERT INTO urls VALUES (1, 'https://example.com/a', 'A');
        INSERT INTO visits VALUES (1, 1, \(visitedAt));
        """
    #expect(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK)
    sqlite3_close(handle)
    let database = try SourceDatabase.inMemory()
    try await database.setCursor("browser:test", 500)
    let indexer = BrowserIndexer(database: database, graph: nil, redactor: Redactor())
    let stored = try await indexer.run([.init(id: "test", kind: .chromium, url: history)], since: .now.addingTimeInterval(-3600))
    #expect(stored == 1)
}

@Test func aPersonWithAnUnreadableDateIsSkippedFromTheGraphList() async throws {
    let database = try SourceDatabase.inMemory()
    let graph = PersonalGraph(database: database)
    let now = Date()
    try await graph.record([[Mention(kind: .person, key: "mail:good@example.com", name: "Good", origin: .mail, at: now, weight: 2)],
                            [Mention(kind: .person, key: "mail:bad@example.com", name: "Bad", origin: .mail, at: now, weight: 1)]])
    try await database.writer.write { db in try db.execute(sql: "UPDATE entities SET last_ts = 'garbage' WHERE name = 'Bad'") }
    let found = try await graph.find("", kinds: [.person], allowed: PersonalOrigin.mask([.mail]), from: nil, to: nil, limit: 10)
    #expect(found.map(\.name) == ["Good"])
}

@Test func aBrowserVisitWithNoURLIsSkippedAndTheCursorStillMovesPastIt() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("browser-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let history = folder.appendingPathComponent("History")
    var handle: OpaquePointer?
    #expect(sqlite3_open(history.path, &handle) == SQLITE_OK)
    let visitedAt = (Int64(Date.now.timeIntervalSince1970) + SQLiteAccess.webkitEpoch) * 1_000_000
    let sql = """
        CREATE TABLE urls (id INTEGER PRIMARY KEY, url TEXT, title TEXT);
        CREATE TABLE visits (id INTEGER PRIMARY KEY, url INTEGER, visit_time INTEGER);
        INSERT INTO urls VALUES (1, 'https://example.com/a', 'A'), (2, NULL, 'B');
        INSERT INTO visits VALUES (1, 1, \(visitedAt)), (2, 2, \(visitedAt));
        """
    #expect(sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK)
    sqlite3_close(handle)
    let database = try SourceDatabase.inMemory()
    let indexer = BrowserIndexer(database: database, graph: nil, redactor: Redactor())
    let stored = try await indexer.run([.init(id: "test", kind: .chromium, url: history)], since: .now.addingTimeInterval(-3600))
    #expect(stored == 1)
    #expect(try await database.cursor("browser:test") == 2)
}
@Test func copiesLiveInAFolderOfTheirOwnSoOpeningTheIndexNeverListsTheTemporaryFolder() throws {
    let fm = FileManager.default
    #expect(SQLiteAccess.copyFolder.deletingLastPathComponent() == fm.temporaryDirectory)
    try fm.createDirectory(at: SQLiteAccess.copyFolder, withIntermediateDirectories: true)
    let stale = SQLiteAccess.copyFolder.appendingPathComponent(SQLiteAccess.copyPrefix + "stale-\(UUID().uuidString)")
    try fm.createDirectory(at: stale, withIntermediateDirectories: true)
    try fm.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -2 * SQLiteAccess.staleCopyAge)], ofItemAtPath: stale.path)
    SQLiteAccess.sweepStaleCopies()
    #expect(!fm.fileExists(atPath: stale.path), "the default sweep reads the copy folder")
}

@Test func learningAWritingStyleIsOffUntilThePersonTurnsItOn() throws {
    #expect(!SourcesSettings().writingStyle)
    #expect(try !JSONDecoder().decode(SourcesSettings.self, from: Data("{}".utf8)).writingStyle)
    var on = SourcesSettings()
    on.writingStyle = true
    #expect(try JSONDecoder().decode(SourcesSettings.self, from: JSONEncoder().encode(on)).writingStyle)
}

@Test func writingSamplesAreOnlyWhatThePersonSentFromAnOriginThatMayBeRead() async throws {
    let database = try SourceDatabase.inMemory()
    try await database.writer.write { db in
        try db.execute(sql: """
            INSERT INTO messages (id, ts, handle, chat, from_me, text) VALUES
                (1, 100, 'tel:1', 'c', 1, 'See you at the park at five!'), (2, 101, 'tel:1', 'c', 0, 'Incoming words from someone else'), (3, 102, 'tel:1', 'c', 1, 'ok');
            INSERT INTO mail (id, ts, sender, subject, mailbox) VALUES
                (1, 100, 'me@example.com', 'Re: Lunch on Friday', 'Sent Messages'), (2, 101, 'a@example.com', 'Your invoice is ready', 'INBOX');
            """)
    }
    let both = try await SourcesService.writingSamples(from: database, readable: [.messages, .mail])
    #expect(both == [WritingSample(origin: .messages, text: "See you at the park at five!"), WritingSample(origin: .mail, text: "Re: Lunch on Friday")])
    #expect(try await SourcesService.writingSamples(from: database, readable: [.mail]).map(\.origin) == [.mail])
    #expect(try await SourcesService.writingSamples(from: database, readable: [.calendar, .meetings]).isEmpty)
}
