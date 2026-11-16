import Foundation
import GRDB
import RChat
import RHome
import Testing
@testable import RStore
import RTestSupport

private let hour: TimeInterval = 3600
private let origin = Date(timeIntervalSince1970: 1_800_000_000)

private func tempDirectory() -> URL {
    TestScratch.url("rick-history-\(UUID().uuidString)")
}

private func image(_ seed: Int, size: Int = 64) -> ImageSource {
    ImageSource(mediaType: "image/jpeg", base64Data: Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ seed) }).base64EncodedString())
}

/// One conversation starting at `start`: a user turn then replies, a minute apart. Returns its segment id.
@discardableResult
private func converse(_ sessions: SessionManager, at start: Date, _ lines: [String], images: [ImageSource] = []) async throws -> String {
    let turn = try await sessions.beginUserTurn(now: start)
    for (index, line) in lines.enumerated() {
        let role: MessageRole = index.isMultiple(of: 2) ? .user : .assistant
        let extra = index == 0 ? images.map(ContentBlock.image) : []
        try await sessions.append(role: role, content: [.text(line)] + extra, status: .complete, now: start + Double(index) * 60)
    }
    return turn.segmentID
}

private func allPages(_ sessions: SessionManager, limit: Int) async throws -> [SessionManager.SegmentSummary] {
    var items: [SessionManager.SegmentSummary] = []
    var cursor: SessionManager.SegmentCursor?
    repeat {
        let page = try await sessions.segments(after: cursor, limit: limit)
        items += page.items
        cursor = page.next
    } while cursor != nil
    return items
}

// MARK: - Preview, count, keyset pagination

@Test func previewAndCountFollowAppendsAndRetries() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    _ = try await sessions.beginUserTurn(now: origin)
    try await sessions.append(role: .user, content: [.image(image(1))], status: .complete, now: origin)
    var summary = try #require(try await sessions.segments().items.first)
    #expect(summary.preview == "" && summary.messageCount == 1)
    try await sessions.append(role: .user, content: [.text(String(repeating: "x", count: 200))], status: .complete, now: origin + 10)
    let reply = try await sessions.append(role: .assistant, content: [.text("answer")], status: .complete, now: origin + 20)
    try await sessions.append(role: .user, content: [.text("second question")], status: .complete, now: origin + 30)
    summary = try #require(try await sessions.segments().items.first)
    #expect(summary.preview == String(repeating: "x", count: 80))
    #expect(summary.messageCount == 4)
    #expect(summary.lastActivityAt == origin + 30)

    try await sessions.deactivateMessage(reply)
    try await sessions.deactivateMessage(reply)
    #expect(try await sessions.segments().items.first?.messageCount == 3)
}

@Test func keysetPagesNeitherRepeatNorSkipWhileActivityArrives() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    var ids: [String] = []
    for index in 0..<25 { ids.append(try await converse(sessions, at: origin + Double(index) * 2 * hour, ["q\(index)"])) }
    let newestFirst = Array(ids.reversed())

    let first = try await sessions.segments(limit: 10)
    #expect(first.items.map(\.id) == Array(newestFirst[0..<10]))
    // Between pages: an old conversation is continued and a brand new one starts.
    try await sessions.resumeSegment(ids[3], now: origin + 100 * hour)
    try await sessions.append(role: .user, content: [.text("again")], status: .complete, now: origin + 100 * hour)
    let fresh = try await converse(sessions, at: origin + 200 * hour, ["fresh"])
    let second = try await sessions.segments(after: first.next, limit: 10)
    let third = try await sessions.segments(after: second.next, limit: 10)
    #expect(third.next == nil)
    let seen = (first.items + second.items + third.items).map(\.id)
    #expect(Set(seen).count == seen.count)
    #expect(Set(seen) == Set(ids).subtracting([ids[3]]))
    #expect(try await sessions.segments(limit: 2).items.map(\.id) == [fresh, ids[3]])
}

@Test func equalActivityTimesStillPageByIdWithoutLoss() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    for index in 0..<12 { try await converse(sessions, at: origin + Double(index) * 2 * hour, ["q\(index)"]) }
    try await database.writer.write { try $0.execute(sql: "UPDATE segment SET last_activity_at = ?", arguments: [origin]) }
    let seen = try await allPages(sessions, limit: 5).map(\.id)
    #expect(seen.count == 12 && Set(seen).count == 12)
    #expect(seen == seen.sorted(by: >))
}

@Test func listQueryWalksTheActivityIndexWithoutSorting() async throws {
    let database = try RickDatabase.inMemory()
    let plan = try await database.reader.read { db in
        try Row.fetchAll(db, sql: "EXPLAIN QUERY PLAN SELECT id, started_at, title, preview, message_count, last_activity_at FROM segment WHERE (last_activity_at, id) < (?, ?) ORDER BY last_activity_at DESC, id DESC LIMIT 41",
                         arguments: [origin, "x"]).map { $0["detail"] as String }.joined(separator: " | ")
    }
    #expect(plan.contains("segment_activity"))
    #expect(!plan.contains("TEMP B-TREE"))
}

// MARK: - Full-text search

private func hits(_ sessions: SessionManager, _ query: String) async throws -> [SessionManager.SearchHit] {
    try await sessions.search(query, limit: 100).hits
}

@Test func searchFindsPrefixesAndHighlightsTheMatch() async throws {
    let sessions = SessionManager(database: try RickDatabase.inMemory())
    let match = try await converse(sessions, at: origin, ["Plan the Lisbon trip", "Lisbon has great pastries and trams"])
    try await converse(sessions, at: origin + 2 * hour, ["Fix the build", "Done"])
    let found = try await hits(sessions, "lisb pastr")
    #expect(found.map(\.summary.id) == [match])
    let hit = try #require(found.first)
    #expect(hit.messageSeq == 1)
    #expect(hit.snippet.contains(SessionManager.highlightStart + "pastries" + SessionManager.highlightEnd))
    #expect(try await hits(sessions, "CAFÉ lisbon").isEmpty)
}

@Test func searchStaysInSyncWithInsertUpdateDeleteAndRetry() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    let segment = try await converse(sessions, at: origin, ["alpha question"])
    let reply = try await sessions.append(role: .assistant, content: [], status: .streaming, now: origin + 5)
    #expect(try await hits(sessions, "alpha").count == 1)
    #expect(try await hits(sessions, "bravo").isEmpty)

    try await sessions.updateStatus(messageID: reply, status: .streaming, content: [.text("bravo answer")])
    #expect(try await hits(sessions, "bravo").isEmpty)
    try await sessions.updateStatus(messageID: reply, status: .complete, content: [.text("charlie answer")])
    #expect(try await hits(sessions, "bravo").isEmpty)
    #expect(try await hits(sessions, "charlie").count == 1)

    try await sessions.deactivateMessage(reply)
    #expect(try await hits(sessions, "charlie").isEmpty)

    try await sessions.deleteSegment(segment)
    #expect(try await hits(sessions, "alpha").isEmpty)
    let leftovers = try await database.reader.read { db in
        (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message_fts")!, try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM message_key")!)
    }
    #expect(leftovers.0 == 0 && leftovers.1 == 0)
}

@Test func aStreamingReplyIsIndexedOnceWhenItSettlesNotOnEveryCheckpoint() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    try await converse(sessions, at: origin, ["question"])
    let reply = try await sessions.append(role: .assistant, content: [], status: .streaming, now: origin + 5)
    let keys = { try await database.reader.read { try Int.fetchAll($0, sql: "SELECT rowid FROM message_fts") } }
    let before = try await keys()
    for words in ["delta", "delta echo", "delta echo foxtrot"] {
        try await sessions.updateStatus(messageID: reply, status: .streaming, content: [.text(words)])
        #expect(try await keys() == before)
    }
    #expect(try await hits(sessions, "foxtrot").isEmpty)
    try await sessions.updateStatus(messageID: reply, status: .complete, content: [.text("delta echo foxtrot")])
    #expect(try await hits(sessions, "foxtrot").map(\.messageID) == [reply])
    #expect(try await keys().count == before.count + 1)
}

@Test func anInterruptedReplyBecomesSearchableWhenItsStatusSettles() async throws {
    let sessions = SessionManager(database: try RickDatabase.inMemory())
    try await converse(sessions, at: origin, ["question"])
    let reply = try await sessions.append(role: .assistant, content: [], status: .streaming, now: origin + 5)
    try await sessions.updateStatus(messageID: reply, status: .streaming, content: [.text("partial golf")])
    try await sessions.updateStatus(messageID: reply, status: .interrupted)
    #expect(try await hits(sessions, "golf").map(\.messageID) == [reply])
}

@Test func hostileAndOddQueriesAreHarmless() async throws {
    let sessions = SessionManager(database: try RickDatabase.inMemory())
    try await converse(sessions, at: origin, ["He said \"hello\" - AND OR NOT near(x) a:b c* (d) ^e ' -- ;"])
    let queries = ["", "   ", "\"", "\"\"\"", "*", "-", "AND", "OR", "NOT", "NEAR(", "NEAR(a b)", "a:b", "x:", "(", ")", "^", "' OR 1=1 --", "\\", "%_", "\u{0}",
                   "🙂", "???", "col:text", "text:hello", String(repeating: "word ", count: 5000), String(repeating: "ä", count: 100_000)]
    for query in queries { _ = try await hits(sessions, query) }
    #expect(try await hits(sessions, "").isEmpty)
    #expect(try await hits(sessions, "???").isEmpty)
    #expect(try await hits(sessions, "hell").count == 1)
    #expect(try await hits(sessions, "AND OR near").count == 1)
}

@Test func markerCharactersInMessageTextCannotFakeAHighlight() async throws {
    let sessions = SessionManager(database: try RickDatabase.inMemory())
    try await converse(sessions, at: origin, ["before \u{1}forged\u{2} lisbon \u{2}\u{1} after"])
    let snippet = try #require(try await hits(sessions, "lisbon").first?.snippet)
    #expect(snippet.filter { $0 == "\u{1}" }.count == 1 && snippet.filter { $0 == "\u{2}" }.count == 1)
    #expect(snippet.contains(SessionManager.highlightStart + "lisbon" + SessionManager.highlightEnd))
    #expect(try await hits(sessions, "forged").count == 1)
}

@Test func searchPagesByActivityWithoutRepeats() async throws {
    let sessions = SessionManager(database: try RickDatabase.inMemory())
    var all: [String] = []
    for index in 0..<23 { all.append(try await converse(sessions, at: origin + Double(index) * 2 * hour, ["needle \(index)", "reply"])) }
    try await converse(sessions, at: origin + 100 * hour, ["haystack"])
    var seen: [String] = []
    var cursor: SessionManager.SegmentCursor?
    repeat {
        let page = try await sessions.search("needle", after: cursor, limit: 10)
        seen += page.hits.map(\.summary.id)
        cursor = page.next
    } while cursor != nil
    #expect(seen == all.reversed())
}

@Test func searchCanSkipOneConversationBoundByDatesAndPageByOffset() async throws {
    let sessions = SessionManager(database: try RickDatabase.inMemory())
    var all: [String] = []
    for index in 0..<7 { all.append(try await converse(sessions, at: origin + Double(index) * 24 * hour, ["needle \(index)", "reply"])) }
    let newest = Array(all.reversed())
    #expect(try await sessions.search("needle", limit: 100, excluding: newest[0]).hits.map(\.summary.id) == Array(newest.dropFirst()))
    #expect(try await sessions.search("needle", limit: 100, from: origin + 2 * 24 * hour, to: origin + 4 * 24 * hour + 1).hits.map(\.summary.id) == [all[4], all[3], all[2]])
    #expect(try await sessions.search("needle", limit: 100, from: origin + 30 * 24 * hour).hits.isEmpty)
    var seen: [String] = []
    var offset = 0
    while true {
        let page: ChatSearchPage = try await sessions.search("needle", from: nil, to: nil, excluding: newest[0], limit: 4, offset: offset)
        seen += page.hits.map { String($0.id.prefix { $0 != ":" }) }
        offset += page.hits.count
        if !page.more { break }
    }
    #expect(seen == Array(newest.dropFirst()))
    #expect(try await sessions.search("needle", from: nil, to: nil, excluding: nil, limit: 4, offset: 99).hits.isEmpty)
}

@Test func searchOnAnEmptyHistoryFindsNothing() async throws {
    let sessions = SessionManager(database: try RickDatabase.inMemory())
    let page: ChatSearchPage = try await sessions.search("anything", from: nil, to: nil, excluding: nil, limit: 6, offset: 0)
    #expect(page.hits.isEmpty && !page.more)
    #expect(try await sessions.excerpt(of: "nope:3", excluding: nil, radius: 3) == nil)
}

@Test func anExcerptHoldsTheMessagesAroundTheMatchAndRefusesTheCurrentChat() async throws {
    let sessions = SessionManager(database: try RickDatabase.inMemory())
    let id = try await converse(sessions, at: origin, (0..<12).map { $0 == 6 ? "the zebra answer" : "line \($0)" })
    let hit = try #require(try await sessions.search("zebra", from: nil, to: nil, excluding: nil, limit: 6, offset: 0).hits.first)
    #expect(hit.id == "\(id):6")
    let excerpt = try #require(try await sessions.excerpt(of: hit.id, excluding: nil, radius: 2))
    #expect(excerpt.lines.map(\.text) == ["line 4", "line 5", "the zebra answer", "line 7", "line 8"])
    #expect(excerpt.lines.map(\.isMatch) == [false, false, true, false, false])
    #expect(excerpt.lines.map(\.fromUser) == [true, false, true, false, true])
    let edge = try #require(try await sessions.excerpt(of: "\(id):0", excluding: nil, radius: 2))
    #expect(edge.lines.map(\.text) == ["line 0", "line 1", "line 2"])
    #expect(try await sessions.excerpt(of: hit.id, excluding: id, radius: 2) == nil)
    for bad in ["", id, "\(id):x", ":3", "\(id):"] { #expect(try await sessions.excerpt(of: bad, excluding: nil, radius: 2) == nil, "\(bad)") }
}

// MARK: - Migrations against a pre-history database

private func legacyContent(_ text: String, image: ImageSource? = nil) -> String {
    let image = image.map { #",{"image":{"_0":{"mediaType":"\#($0.mediaType)","base64Data":"\#($0.base64Data)"}}}"# } ?? ""
    return #"[{"text":{"_0":"\#(text)"}}\#(image)]"#
}

/// A database at the last schema before history: many conversations, base64 images, an orphaned session, a hidden retry.
private func makeLegacyDatabase(in directory: URL, conversations: Int) throws -> [String: ImageSource] {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let pool = try DatabasePool(path: directory.appendingPathComponent("rick.sqlite").path)
    try RickDatabase.migrator(keepsSettingTable: false).migrate(pool, upTo: "v3_drop_setting")
    var images: [String: ImageSource] = [:]
    try pool.write { db in
        try db.execute(sql: "INSERT INTO session (id, created_at) VALUES ('orphan', ?)", arguments: [origin])
        for index in 0..<conversations {
            let session = "s\(index / 2)", segment = "g\(index)"
            if index % 2 == 0 { try db.execute(sql: "INSERT INTO session (id, created_at) VALUES (?, ?)", arguments: [session, origin]) }
            let start = origin + Double(index) * 2 * hour
            try db.execute(sql: "INSERT INTO segment (id, session_id, started_at) VALUES (?, ?, ?)", arguments: [segment, session, start])
            let picture = image(index)
            if index % 3 == 0 { images["m\(index)-0"] = picture }
            let rows: [(String, String, String, Bool)] = [
                ("user", legacyContent("question \(index) about zebras", image: index % 3 == 0 ? picture : nil), "chat", true),
                ("assistant", legacyContent("answer \(index)"), "chat", true),
                ("assistant", legacyContent("retried away \(index)"), "chat", false),
                ("system", legacyContent("summary \(index)"), "summary", true),
            ]
            for (seq, row) in rows.enumerated() {
                try db.execute(sql: "INSERT INTO message (id, segment_id, seq, role, status, content_json, created_at, active, kind) VALUES (?, ?, ?, ?, 'complete', ?, ?, ?, ?)",
                               arguments: ["m\(index)-\(seq)", segment, seq, row.0, row.1, start + Double(seq), row.3, row.2])
            }
        }
    }
    return images
}

@Test func historyMigrationBackfillsColumnsSearchAndDropsOrphanSessions() async throws {
    let directory = tempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    _ = try makeLegacyDatabase(in: directory, conversations: 60)

    let database = try await RickDatabase.open(directory: directory)
    let sessions = SessionManager(database: database)
    let items = try await allPages(sessions, limit: 7)
    #expect(items.count == 60)
    #expect(items.first?.preview == "question 59 about zebras")
    #expect(items.allSatisfy { $0.messageCount == 3 })
    #expect(items.first?.lastActivityAt == origin + 59 * 2 * hour + 3)
    #expect(try await hits(sessions, "zebras").count == 60)
    #expect(try await hits(sessions, "retried").isEmpty)
    let orphan = try await database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM session WHERE id = 'orphan'") }
    #expect(orphan == 0)
    #expect(try await database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM session") } == 30)
}

@Test func inlineImagesMoveToFilesIdempotentlyAndEveryRowStillDecodes() async throws {
    let directory = tempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let images = try makeLegacyDatabase(in: directory, conversations: 60)
    let database = try await RickDatabase.open(directory: directory)
    let store = AttachmentStore(directory: directory.appendingPathComponent("attachments"))
    let sessions = SessionManager(database: database, attachments: store)

    // Before the move the old rows decode with their base64.
    let before = await sessions.messages(inSegment: "g0")
    guard case .image(let inline) = before[0].content[1] else { Issue.record("Expected the legacy image"); return }
    #expect(inline.file == nil && inline.base64Data == images["m0-0"]?.base64Data)

    #expect(try await store.moveInlineImages(from: database) == images.count)
    #expect(try await store.moveInlineImages(from: database) == 0)

    let remaining = try await database.reader.read { try Int.fetchOne($0, sql: #"SELECT COUNT(*) FROM message WHERE content_json LIKE '%base64Data%'"#) }
    #expect(remaining == 0)
    for (id, original) in images {
        let segment = "g" + id.dropFirst().split(separator: "-")[0]
        let moved = try #require(await sessions.messages(inSegment: segment).first { $0.id == id })
        guard case .image(let reference) = moved.content[1] else { Issue.record("Expected an image block"); return }
        #expect(reference.file != nil && reference.base64Data.isEmpty)
        #expect(store.data(for: reference) == Data(base64Encoded: original.base64Data))
    }
    let files = try FileManager.default.contentsOfDirectory(atPath: store.directory.path)
    #expect(files.count == images.count)
    #expect(try await hits(sessions, "zebras").count == 60)
}

@Test func movingLargeImagesLeavesFreePagesInsteadOfRebuildingTheFile() async throws {
    let directory = tempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    _ = try makeLegacyDatabase(in: directory, conversations: 3)
    let database = try await RickDatabase.open(directory: directory)
    let big = legacyContent("big", image: image(1, size: 300_000))
    try await database.writer.write { try $0.execute(sql: "UPDATE message SET content_json = ? WHERE id = 'm0-0'", arguments: [big]) }
    #expect(try await AttachmentStore(directory: directory.appendingPathComponent("attachments")).moveInlineImages(from: database) == 1)
    // A VACUUM would hold the only writer through a rebuild and leave nothing free.
    #expect(try await database.reader.read { try Int.fetchOne($0, sql: "PRAGMA freelist_count") } ?? 0 > 0)
}

@Test func theLegacyFallbackDatabaseIsNeverEditedByTheImageMove() async throws {
    let directory = tempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    _ = try makeLegacyDatabase(in: directory, conversations: 6)
    let database = try await RickDatabase.open(directory: directory, keepsSettingTable: true)
    #expect(database.isLegacyFallback)
    let attachments = directory.appendingPathComponent("attachments")
    let store = AttachmentStore(directory: attachments)
    let before = try await database.reader.read { try String.fetchAll($0, sql: "SELECT content_json FROM message ORDER BY id") }
    #expect(try await store.moveInlineImages(from: database) == 0)
    #expect(try await database.reader.read { try String.fetchAll($0, sql: "SELECT content_json FROM message ORDER BY id") } == before)
    #expect(!FileManager.default.fileExists(atPath: attachments.path))
    #expect(try await RickDatabase.open(directory: tempDirectory()).isLegacyFallback == false)
}

@Test func interruptedOrFailingMovesLoseNothingAndFinishOnTheNextRun() async throws {
    let directory = tempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let images = try makeLegacyDatabase(in: directory, conversations: 30)
    let database = try await RickDatabase.open(directory: directory)
    try await database.writer.write {
        try $0.execute(sql: #"UPDATE message SET content_json = REPLACE(content_json, (SELECT substr(content_json, instr(content_json, '"base64Data":"') + 14, 20) FROM message WHERE id = 'm3-0'), '!!not base64!!') WHERE id = 'm3-0'"#)
    }
    let broken = try await database.reader.read { try String.fetchOne($0, sql: "SELECT content_json FROM message WHERE id = 'm3-0'") }

    // The attachments folder cannot be created: nothing moves and nothing is lost.
    let blocked = directory.appendingPathComponent("blocked")
    try Data().write(to: blocked)
    #expect(try await AttachmentStore(directory: blocked.appendingPathComponent("files")).moveInlineImages(from: database) == 0)
    #expect(try await database.reader.read { try Int.fetchOne($0, sql: #"SELECT COUNT(*) FROM message WHERE content_json LIKE '%base64Data%'"#) } == images.count)

    // A crash after a file is written but before its row changes leaves only a harmless file.
    let store = AttachmentStore(directory: directory.appendingPathComponent("attachments"))
    _ = try store.store(try #require(images["m0-0"]))
    #expect(try await store.moveInlineImages(from: database) == images.count - 1)
    #expect(try await store.moveInlineImages(from: database) == 0)
    // The one row that cannot be decoded keeps its original content.
    #expect(try await database.reader.read { try String.fetchOne($0, sql: "SELECT content_json FROM message WHERE id = 'm3-0'") } == broken)
    #expect(try FileManager.default.contentsOfDirectory(atPath: store.directory.path).count == images.count - 1)
}

// MARK: - Attachments in live use, garbage collection, orphaned sessions

private func sessionsWithStore(_ database: RickDatabase) -> (SessionManager, AttachmentStore, URL) {
    let directory = tempDirectory()
    let store = AttachmentStore(directory: directory)
    return (SessionManager(database: database, attachments: store), store, directory)
}

@Test func newImagesAreStoredOnceAsFilesAndTheTranscriptReadsThemBack() async throws {
    let (sessions, store, directory) = sessionsWithStore(try RickDatabase.inMemory())
    defer { try? FileManager.default.removeItem(at: directory) }
    let picture = image(5)
    let segment = try await converse(sessions, at: origin, ["look", "nice"], images: [picture, picture])
    let stored = await sessions.messages(inSegment: segment)
    guard case .image(let reference) = stored[0].content[1] else { Issue.record("Expected an image"); return }
    #expect(reference.file?.hasSuffix(".jpg") == true && reference.base64Data.isEmpty)
    #expect(try FileManager.default.contentsOfDirectory(atPath: directory.path).count == 1)

    let transcript = await sessions.modelTranscript(from: stored)
    guard case .image(let hydrated) = transcript[0].content[1] else { Issue.record("Expected an image"); return }
    #expect(hydrated.base64Data == picture.base64Data)

    try FileManager.default.removeItem(at: store.url(for: reference)!)
    let withoutFile = await sessions.modelTranscript(from: stored)
    #expect(withoutFile[0].content == [.text("look")])
}

@Test func deletingASharingConversationWhileImagesMoveNeverLeavesAMissingFile() async throws {
    for round in 0..<15 {
        let database = try RickDatabase.inMemory()
        let directory = tempDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = AttachmentStore(directory: directory)
        let picture = image(round)
        let owner = try await converse(SessionManager(database: database, attachments: store), at: origin, ["look"], images: [picture])
        let legacy = SessionManager(database: database)
        let keeper = try await converse(legacy, at: origin + hour, ["same picture"], images: [picture])

        async let moved = store.moveInlineImages(from: database)
        try await SessionManager(database: database, attachments: store).deleteSegment(owner)
        #expect(try await moved == 1)

        let reference = await legacy.messages(inSegment: keeper).compactMap { message -> ImageSource? in
            if case .image(let source) = message.content.last { source } else { nil }
        }.first
        #expect(try store.data(for: #require(reference)) == Data(base64Encoded: picture.base64Data))
    }
}

@Test func storedNamesCannotEscapeTheAttachmentFolder() {
    let store = AttachmentStore(directory: FileManager.default.temporaryDirectory)
    #expect(store.url(for: ImageSource(mediaType: "image/png", file: "../../etc/passwd")) == nil)
    #expect(store.url(for: ImageSource(mediaType: "image/png", file: String(repeating: "a", count: 64) + ".png/..")) == nil)
    #expect(store.url(for: ImageSource(mediaType: "image/png", file: String(repeating: "a", count: 64) + ".png")) != nil)
}

@Test func deletingConversationsCollectsOnlyUnreferencedFilesAndEmptySessions() async throws {
    let database = try RickDatabase.inMemory()
    let (sessions, store, directory) = sessionsWithStore(database)
    defer { try? FileManager.default.removeItem(at: directory) }
    let shared = image(1), solo = image(2)
    let first = try await converse(sessions, at: origin, ["one"], images: [shared, solo])
    let second = try await converse(sessions, at: origin + 2 * hour, ["two"], images: [shared])
    func files() throws -> Int { try FileManager.default.contentsOfDirectory(atPath: store.directory.path).count }
    #expect(try files() == 2)

    try await sessions.deleteSegment(first)
    #expect(try files() == 1)
    let session = try await database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM session") }
    #expect(session == 1)

    try await sessions.deleteSegment(second)
    #expect(try files() == 0)
    let counts = try await database.reader.read { db in
        (try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM session")!, try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM attachment_ref")!)
    }
    #expect(counts.0 == 0 && counts.1 == 0)

    // The cached session was deleted with the live segment, so the next send must open a new one.
    let next = try await converse(sessions, at: origin + 10 * hour, ["after"])
    #expect(try await sessions.segments().items.map(\.id) == [next])
}

@Test func deletingOneSegmentKeepsASiblingSession() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    let first = try await converse(sessions, at: origin, ["one"])
    try await converse(sessions, at: origin + 2 * hour, ["two"])
    try await sessions.deleteSegment(first)
    #expect(try await database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM session") } == 1)
}

// MARK: - Paging through messages

@Test func earlierSegmentsPageNewestFirstAcrossBoundariesWithoutRepeats() async throws {
    let sessions = SessionManager(database: try RickDatabase.inMemory())
    var created: [String] = []
    for index in 0..<4 { created.append(try await converse(sessions, at: origin + Double(index) * 2 * hour, (0..<5).map { "c\(index)m\($0)" })) }
    let current = try await converse(sessions, at: origin + 20 * hour, ["now"])

    var rows: [SessionManager.HistoryRow] = []
    var cursor: SessionManager.HistoryCursor?
    var pages: [[String]] = []
    repeat {
        let page = try await sessions.earlierMessages(excluding: current, before: cursor, limit: 7)
        pages.insert(page.rows.map(\.id), at: 0)
        rows.insert(contentsOf: page.rows, at: 0)
        cursor = page.next
    } while cursor != nil

    #expect(rows.count == 20 && Set(rows.map(\.id)).count == 20)
    #expect(rows.map(\.segmentID) == created.flatMap { Array(repeating: $0, count: 5) })
    #expect(rows.map(\.message.seq) == Array(0..<4).flatMap { _ in Array(0..<5) })
    #expect(rows.filter(\.startsSegment).map(\.segmentID) == created)
    #expect(pages.dropFirst().allSatisfy { $0.count == 7 })
}

@Test func earlierPagingSurvivesNewMessagesAndDeletionsBetweenPages() async throws {
    let sessions = SessionManager(database: try RickDatabase.inMemory())
    let old = try await converse(sessions, at: origin, (0..<6).map { "old\($0)" })
    let middle = try await converse(sessions, at: origin + 2 * hour, (0..<6).map { "mid\($0)" })
    let current = try await converse(sessions, at: origin + 4 * hour, ["now"])
    let first = try await sessions.earlierMessages(excluding: current, limit: 4)
    #expect(first.rows.map(\.segmentID) == Array(repeating: middle, count: 4))
    // The conversation in progress keeps growing and the next older one is deleted meanwhile.
    try await sessions.append(role: .assistant, content: [.text("more")], status: .complete, now: origin + 5 * hour)
    try await sessions.deleteSegment(old)
    let second = try await sessions.earlierMessages(excluding: current, before: first.next, limit: 4)
    #expect(second.rows.count == 2 && second.rows.allSatisfy { $0.segmentID == middle })
    #expect(second.next == nil)
}

@Test func earlierPagingWithNoHistoryOrOnlyHiddenMessagesIsEmpty() async throws {
    let sessions = SessionManager(database: try RickDatabase.inMemory())
    #expect(try await sessions.earlierMessages(excluding: nil).rows.isEmpty)
    let hidden = try await converse(sessions, at: origin, ["x"])
    try await sessions.append(role: .system, content: [.text("note")], status: .complete, kind: .summary, now: origin + 1)
    let current = try await converse(sessions, at: origin + 3 * hour, ["y"])
    let page = try await sessions.earlierMessages(excluding: current)
    #expect(page.rows.map(\.segmentID) == [hidden] && page.next == nil)
}

@Test func segmentPagesRunBothDirectionsAroundAnyMessage() async throws {
    let sessions = SessionManager(database: try RickDatabase.inMemory())
    let segment = try await converse(sessions, at: origin, (0..<25).map { "line \($0)" })
    let newest = try await sessions.page(inSegment: segment, limit: 10)
    #expect(newest.rows.map(\.message.seq) == Array(15..<25) && newest.next != nil)
    let older = try await sessions.page(inSegment: segment, before: newest.next?.beforeSeq, limit: 10)
    #expect(older.rows.map(\.message.seq) == Array(5..<15))
    let oldest = try await sessions.page(inSegment: segment, before: older.next?.beforeSeq, limit: 10)
    #expect(oldest.rows.map(\.message.seq) == Array(0..<5) && oldest.next == nil && oldest.rows.first?.startsSegment == true)

    let after = try await sessions.page(inSegment: segment, after: 20, limit: 3)
    #expect(after.rows.map(\.message.seq) == [21, 22, 23] && after.hasMore)
    let tail = try await sessions.page(inSegment: segment, after: 22, limit: 5)
    #expect(tail.rows.map(\.message.seq) == [23, 24] && !tail.hasMore)
    #expect(try await sessions.page(inSegment: "missing").rows.isEmpty)
}

@Test func movedImagesAreRecordedSoLaterLaunchesSkipTheScan() async throws {
    let directory = tempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let images = try makeLegacyDatabase(in: directory, conversations: 6)
    let database = try await RickDatabase.open(directory: directory)
    let store = AttachmentStore(directory: directory.appendingPathComponent("attachments"))
    #expect(try await store.moveInlineImages(from: database) == images.count)
    #expect(try await database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM maintenance WHERE name = 'inline_images_moved'") } == 1)

    // An inline image that appears after the record is not looked for again.
    try await database.writer.write { try $0.execute(sql: "UPDATE message SET content_json = ? WHERE id = 'm0-0'", arguments: [encodeContent([.text("again"), .image(image(9))])]) }
    #expect(try await store.moveInlineImages(from: database) == 0)
    #expect(try await database.reader.read { try Int.fetchOne($0, sql: #"SELECT COUNT(*) FROM message WHERE content_json LIKE '%base64Data%'"#) } == 1)
}

@Test func theDatabaseCommitsWithoutAnFsyncPerTransaction() async throws {
    #expect(try await RickDatabase.inMemory().reader.read { try Int.fetchOne($0, sql: "PRAGMA synchronous") } == 1)
    let directory = tempDirectory()
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = try await RickDatabase.open(directory: directory)
    #expect(try await file.reader.read { try Int.fetchOne($0, sql: "PRAGMA synchronous") } == 1)
}

@Test func aConversationWithAnUnreadableDateIsSkippedAndPagingStillWorks() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    let old = try await converse(sessions, at: start, ["one"]), bad = try await converse(sessions, at: start + 86_400 * 2, ["two"]), fresh = try await converse(sessions, at: start + 86_400 * 4, ["three"])
    try await database.writer.write { db in try db.execute(sql: "UPDATE segment SET started_at = 'garbage' WHERE id = ?", arguments: [bad]) }
    #expect(try await sessions.segments().items.map(\.id) == [fresh, old])
    #expect(await sessions.segment(bad) == nil)
    #expect(try await sessions.earlierMessages(excluding: fresh).rows.count == 1, "history walks past the bad conversation to the older one")
}

@Test func aPageOfOnlyUnreadableConversationsStillLeadsToTheNextPage() async throws {
    let database = try RickDatabase.inMemory()
    let sessions = SessionManager(database: database)
    let start = Date(timeIntervalSince1970: 1_700_000_000)
    let old = try await converse(sessions, at: start, ["one"]), bad = try await converse(sessions, at: start + 86_400 * 2, ["two"]), fresh = try await converse(sessions, at: start + 86_400 * 4, ["three"])
    try await database.writer.write { db in try db.execute(sql: "UPDATE segment SET started_at = 'garbage' WHERE id = ?", arguments: [bad]) }
    let first = try await sessions.segments(limit: 1)
    #expect(first.items.map(\.id) == [fresh])
    let middle = try await sessions.segments(after: first.next, limit: 1)
    #expect(middle.items.isEmpty && middle.next != nil, "the damaged row is skipped but paging goes on")
    #expect(try await sessions.segments(after: middle.next, limit: 1).items.map(\.id) == [old])
}
