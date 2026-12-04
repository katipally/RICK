import Foundation
import GRDB
import RChat
import RHome
import Testing
@testable import RStore
import RTestSupport

private let origin = Date(timeIntervalSince1970: 1_800_000_000)
private let zone = TimeZone(secondsFromGMT: 19_800)!
private let fixtureID = "AAAAAAAA-0000-0000-0000-000000000001"

private func makeHome() throws -> RickHome {
    let home = RickHome(root: TestScratch.url("rick-mirror-\(UUID().uuidString)"))
    try home.prepare()
    return home
}

private func makeMirror(_ database: RickDatabase, _ home: RickHome, interval: Duration = .seconds(60)) -> HistoryMirror {
    HistoryMirror(database: database, home: home, interval: interval, timeZone: zone)
}

/// Visible names in the history folder, sorted.
private func names(_ home: RickHome) -> [String] {
    ((try? FileManager.default.contentsOfDirectory(atPath: home.history.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
}

private func read(_ home: RickHome, _ name: String) throws -> String {
    try String(contentsOf: home.history.appendingPathComponent(name), encoding: .utf8)
}

private func lines(_ home: RickHome, _ name: String) throws -> [String] {
    try read(home, name).split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
}

private func json(_ line: String) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
}

private func onlyFile(_ home: RickHome) throws -> String {
    let all = names(home)
    #expect(all.count == 1)
    return try #require(all.first)
}

/// Writes a chat straight into the database, so no mirror hears about it.
@discardableResult
private func seed(_ database: RickDatabase, id: String = UUID().uuidString, title: String? = nil, at start: Date = origin,
                  _ messages: [(MessageRecord.Role, [ContentBlock])]) async throws -> String {
    try await database.writer.write { db in
        let session = Session(createdAt: start)
        try session.insert(db)
        let preview = messages.lazy.compactMap { role, blocks in role == .user ? blocks.compactMap { if case .text(let t) = $0 { t } else { nil } }.first : nil }.first ?? ""
        try Segment(id: id, sessionId: session.id, startedAt: start, title: title, preview: preview, messageCount: messages.count,
                    lastActivityAt: start + Double(messages.count)).insert(db)
        for (seq, message) in messages.enumerated() {
            try MessageRecord(id: "\(id)#\(seq)", segmentId: id, seq: seq, role: message.0, status: .complete,
                              contentJson: encodeContent(message.1), createdAt: start + Double(seq)).insert(db)
        }
    }
    return id
}

private func chat(_ text: String = "Hello") -> [(MessageRecord.Role, [ContentBlock])] {
    [(.user, [.text(text)]), (.assistant, [.text("Hi there")])]
}

// MARK: - Naming

@Test func slugsAreAsciiKebabCaseWithAFallback() {
    #expect(HistoryFile.slug("Plan the Lisbon trip!") == "plan-the-lisbon-trip")
    #expect(HistoryFile.slug("Café  Crème --- Brûlée") == "cafe-creme-brulee")
    #expect(HistoryFile.slug("../../etc/passwd") == "etc-passwd")
    #expect(HistoryFile.slug("🎉🎉🎉") == "chat")
    #expect(HistoryFile.slug("日本語のチャット") == "chat")
    #expect(HistoryFile.slug("", "   ", nil) == "chat")
    #expect(HistoryFile.slug("🎉", "from the preview") == "from-the-preview")
    #expect(HistoryFile.slug(nil, "Only preview") == "only-preview")
    #expect(HistoryFile.slug("Fix 🐛 in v2.0") == "fix-in-v2-0")
    let long = HistoryFile.slug(String(repeating: "word ", count: 100))
    #expect(long.count <= HistoryFile.slugLimit && long.hasPrefix("word-word-"))
    #expect(!long.hasSuffix("-") && !long.hasPrefix("-"))
    #expect(HistoryFile.slug(String(repeating: "x", count: 10_000)).count == HistoryFile.slugLimit)
}

@Test func fileNamesUseLocalStartTimeAndKeepTheIDStable() {
    let segment = Segment(id: fixtureID, sessionId: "s", startedAt: origin, title: "Hello World")
    #expect(HistoryFile.name(for: segment, timeZone: zone) == "2027-01-15_1330_hello-world__\(fixtureID).jsonl")
    #expect(HistoryFile.name(for: segment, timeZone: TimeZone(secondsFromGMT: 0)!) == "2027-01-15_0800_hello-world__\(fixtureID).jsonl")
    #expect(HistoryFile.name(for: Segment(id: fixtureID, sessionId: "s", startedAt: origin), timeZone: zone) == "2027-01-15_1330_chat__\(fixtureID).jsonl")

    #expect(HistoryFile.segmentID(inFileName: "2027-01-15_1330_hello-world__\(fixtureID).jsonl") == fixtureID)
    #expect(HistoryFile.segmentID(inFileName: "2027-01-15_1330___\(fixtureID).jsonl") == fixtureID)
    let lowercase = fixtureID.lowercased()
    for foreign in ["notes.txt", "README.md", "notes__x.jsonl", "2027-01-15_1330_x__\(fixtureID).json", "2027-01-15_1330_x__not-an-id.jsonl",
                    "x__\(fixtureID).jsonl", "2027-01-15_1330_Hello__\(fixtureID).jsonl", ".2027-01-15_1330_x__\(fixtureID).jsonl.tmp",
                    "2027-01-15_1330_x__\(lowercase).jsonl", "2027-01-15_1330_x__\(String(repeating: "a", count: 36)).jsonl",
                    "2027-01-15_1330_x__\(fixtureID.replacingOccurrences(of: "A", with: "\u{FF21}")).jsonl",
                    "\u{0662}027-01-15_1330_x__\(fixtureID).jsonl", "2027-01-15_1330_x__\(fixtureID).jsonl\n"] {
        #expect(HistoryFile.segmentID(inFileName: foreign) == nil, "\(foreign)")
    }
}

// MARK: - Format

@Test func everyBlockTypeAndTheLegacyImageHaveTheirDocumentedShape() async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let database = try RickDatabase.inMemory()
    let file = String(repeating: "ab", count: 32) + ".png"
    let tool = ToolStep(id: "t", name: "mcp_files_read_file", argument: "files/read", status: .done, result: "ok \"quoted\"\nnext", duration: 1.25)
    try await seed(database, id: fixtureID, title: "Fixture é", [
        (.user, [.text("Look at /this"), .image(ImageSource(mediaType: "image/png", file: file)), .image(ImageSource(mediaType: "image/png", base64Data: "aGVsbG8="))]),
        (.assistant, [.thinking("hmm", signature: "sig"), .tool(tool), .tool(ToolStep(id: "u", name: "web", status: .running)), .text("Done 🎉"), .failure("boom")])
    ])
    await makeMirror(database, home).reconcile()

    let output = try lines(home, try onlyFile(home))
    #expect(output.count == 3)
    #expect(output[0] == #"{"created_at":"2027-01-15T13:30:00+05:30","fingerprint":"2:549:6998","id":"\#(fixtureID)","message_count":2,"source":"notch","title":"Fixture é","type":"chat","updated_at":"2027-01-15T13:30:02+05:30","version":3}"#)
    #expect(output[1] == #"{"content":[{"text":"Look at /this","type":"text"},{"path":"data/attachments/\#(file)","type":"image"},{"bytes":5,"inline":true,"type":"image"}],"created_at":"2027-01-15T13:30:00+05:30","id":"\#(fixtureID)#0","role":"user","seq":0,"status":"complete","type":"message"}"#)
    #expect(output[2] == #"{"content":[{"text":"hmm","type":"thinking"},{"argument":"files/read","duration_ms":1250,"name":"mcp_files_read_file","result":"ok \"quoted\"\nnext","status":"done","type":"tool"},{"argument":"","duration_ms":null,"name":"web","result":"","status":"running","type":"tool"},{"text":"Done 🎉","type":"text"},{"message":"boom","type":"failure"}],"created_at":"2027-01-15T13:30:01+05:30","id":"\#(fixtureID)#1","role":"assistant","seq":1,"status":"complete","type":"message"}"#)
    #expect(!(try read(home, try onlyFile(home))).contains("aGVsbG8"))
}

@Test func aDamagedMessageIsSkippedAndTheRestOfTheChatIsStillMirrored() async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let database = try RickDatabase.inMemory()
    try await seed(database, id: fixtureID, [(.user, [.text("first")]), (.assistant, [.text("broken")]), (.user, [.text("third")])])
    try await database.writer.write { try $0.execute(sql: "UPDATE message SET created_at = 'garbage' WHERE id = ?", arguments: ["\(fixtureID)#1"]) }
    await makeMirror(database, home).reconcile()
    let output = try lines(home, try onlyFile(home))
    #expect(output.count == 3, "the header and the two readable messages")
    #expect(try output.dropFirst().map { try #require(json($0)["seq"] as? Int) } == [0, 2])
}

@Test func headerTitleFallsBackToThePreview() async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let database = try RickDatabase.inMemory()
    try await seed(database, id: fixtureID, chat("What is a monad?"))
    await makeMirror(database, home).reconcile()
    let header = try json(try #require(try lines(home, try onlyFile(home)).first))
    #expect(header["title"] as? String == "What is a monad?")
    #expect(try onlyFile(home).contains("what-is-a-monad__"))
}

@Test func titlesAndTextWithLineBreaksControlCharactersAndLoneSurrogatesStayOneValidLinePerMessage() async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let database = try RickDatabase.inMemory()
    let nasty = "a\nb\r\nc\u{2028}d\u{2029}e\u{85}f\u{0}g\u{B}h\u{C}i\u{1C}j \"q\" \\ / 🎉 \(String(decoding: [0x61, 0xED, 0xA0, 0x80, 0x62], as: UTF8.self))"
    // SQLite reads a title back only up to a NUL, so the title is the one place that cannot carry it.
    let title = nasty.replacingOccurrences(of: "\u{0}", with: "")
    try await seed(database, id: fixtureID, title: title, [(.user, [.text(nasty)]), (.assistant, [.tool(ToolStep(id: "t", name: nasty, argument: nasty, status: .done, result: nasty)), .failure(nasty)])])
    await makeMirror(database, home).reconcile()

    let name = try onlyFile(home)
    let text = try read(home, name)
    for separator in ["\u{2028}", "\u{2029}", "\u{85}", "\u{0}", "\u{B}", "\u{C}", "\u{1C}"] { #expect(!text.contains(separator)) }
    let output = try lines(home, name)
    #expect(output.count == 3)
    let head = try json(output[0])
    #expect(head["title"] as? String == title)
    #expect(try json(output[0])["fingerprint"] != nil)
    let blocks = try #require(try json(output[2])["content"] as? [[String: Any]])
    #expect(blocks[0]["result"] as? String == nasty && blocks[1]["message"] as? String == nasty)
    #expect(text.unicodeScalars.filter { $0 == "\n" }.count == 3)
}

@Test func fileNamesAreSafeAndShortForAnyTitle() {
    let titles = [String(repeating: "日本語🎉é", count: 500), String(repeating: "a/b:c.", count: 500), "../../..", "...", ":::", "\u{0}\n", String(repeating: "x", count: 100_000)]
    for title in titles {
        let name = HistoryFile.name(for: Segment(id: fixtureID, sessionId: "s", startedAt: origin, title: title, preview: title), timeZone: zone)
        #expect(name.utf8.count < 255 && name.utf8.count <= 62 + HistoryFile.slugLimit)
        #expect(!name.contains("/") && !name.contains(":") && !name.hasPrefix(".") && !name.contains("\0"))
        #expect(HistoryFile.segmentID(inFileName: name) == fixtureID)
    }
}

// MARK: - Live sync

@Test func appendAndFinalSaveReachTheFile() async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let database = try RickDatabase.inMemory()
    let mirror = makeMirror(database, home)
    let sessions = SessionManager(database: database, history: mirror)
    _ = try await sessions.beginUserTurn(now: origin)
    try await sessions.append(role: .user, content: [.text("Question")], status: .complete, now: origin)
    await mirror.flush()
    #expect(try lines(home, try onlyFile(home)).count == 2)

    let reply = try await sessions.append(role: .assistant, content: [], status: .streaming, now: origin + 1)
    await mirror.flush()
    var output = try lines(home, try onlyFile(home))
    #expect(output.count == 3)
    #expect(try json(output[2])["status"] as? String == "streaming")
    #expect(try json(output[0])["message_count"] as? Int == 2)

    try await sessions.updateStatus(messageID: reply, status: .complete, content: [.text("Answer")])
    await mirror.flush()
    output = try lines(home, try onlyFile(home))
    let last = try json(output[2])
    #expect(last["status"] as? String == "complete")
    #expect((last["content"] as? [[String: Any]])?.first?["text"] as? String == "Answer")
}

@Test func streamingSavesCoalesceAndTheFinalStateIsAlwaysFlushed() async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let database = try RickDatabase.inMemory()
    let mirror = makeMirror(database, home, interval: .seconds(30))
    let sessions = SessionManager(database: database, history: mirror)
    _ = try await sessions.beginUserTurn(now: origin)
    try await sessions.append(role: .user, content: [.text("Q")], status: .complete, now: origin)
    let reply = try await sessions.append(role: .assistant, content: [], status: .streaming, now: origin + 1)
    await mirror.flush()
    let baseline = await mirror.writes

    for index in 0..<60 { try await sessions.updateStatus(messageID: reply, status: .streaming, content: [.text("partial \(index)")]) }
    #expect(await mirror.writes == baseline)

    await mirror.flush()
    #expect(await mirror.writes == baseline + 1)
    #expect(try read(home, try onlyFile(home)).contains("partial 59"))

    for index in 60..<120 { try await sessions.updateStatus(messageID: reply, status: .streaming, content: [.text("partial \(index)")]) }
    try await sessions.updateStatus(messageID: reply, status: .complete, content: [.text("final")])
    await mirror.flush()
    #expect(await mirror.writes == baseline + 2)
    let last = try json(try #require(try lines(home, try onlyFile(home)).last))
    #expect(last["status"] as? String == "complete")
    #expect(!(try read(home, try onlyFile(home))).contains("partial 119"))
}

@Test func partialSavesWriteOnceTheIntervalHasPassed() async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let database = try RickDatabase.inMemory()
    let mirror = makeMirror(database, home, interval: .milliseconds(150))
    let sessions = SessionManager(database: database, history: mirror)
    _ = try await sessions.beginUserTurn(now: origin)
    let reply = try await sessions.append(role: .assistant, content: [], status: .streaming, now: origin)
    await mirror.flush()
    try await sessions.updateStatus(messageID: reply, status: .streaming, content: [.text("later")])
    for _ in 0..<100 where !((try? read(home, names(home).first ?? "")) ?? "").contains("later") { try await Task.sleep(for: .milliseconds(50)) }
    #expect(try read(home, try onlyFile(home)).contains("later"))
}

@Test func renameMovesTheFileAndKeepsTheID() async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let database = try RickDatabase.inMemory()
    let mirror = makeMirror(database, home)
    let sessions = SessionManager(database: database, history: mirror)
    let segment = try await sessions.beginUserTurn(now: origin).segmentID
    try await sessions.append(role: .user, content: [.text("Plan my week")], status: .complete, now: origin)
    await mirror.flush()
    #expect(try onlyFile(home) == "2027-01-15_1330_plan-my-week__\(segment).jsonl")

    try await sessions.rename(segmentID: segment, title: "Trip to Lisbon")
    await mirror.flush()
    #expect(try onlyFile(home) == "2027-01-15_1330_trip-to-lisbon__\(segment).jsonl")
    #expect(try json(try #require(try lines(home, try onlyFile(home)).first))["title"] as? String == "Trip to Lisbon")

    try await sessions.rename(segmentID: segment, title: "")
    await mirror.flush()
    #expect(try onlyFile(home) == "2027-01-15_1330_plan-my-week__\(segment).jsonl")
}

@Test func deletingAChatDeletesItsFile() async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let database = try RickDatabase.inMemory()
    let mirror = makeMirror(database, home)
    let sessions = SessionManager(database: database, history: mirror)
    let doomed = try await sessions.beginUserTurn(now: origin).segmentID
    try await sessions.append(role: .user, content: [.text("Delete me")], status: .complete, now: origin)
    let kept = try await sessions.createSideChat(title: "", now: origin + 7200)
    try await sessions.append(role: .user, content: [.text("Keep me")], status: .complete, to: kept, now: origin + 7200)
    await mirror.flush()
    #expect(names(home).count == 2)

    try await sessions.deleteSegment(doomed)
    await mirror.flush()
    #expect(names(home).count == 1 && names(home)[0].hasSuffix("__\(kept).jsonl"))
}

@Test func retryRemovesTheDeactivatedLine() async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let database = try RickDatabase.inMemory()
    let mirror = makeMirror(database, home)
    let sessions = SessionManager(database: database, history: mirror)
    _ = try await sessions.beginUserTurn(now: origin)
    let user = try await sessions.append(role: .user, content: [.text("Q")], status: .complete, now: origin)
    let reply = try await sessions.append(role: .assistant, content: [.text("first answer")], status: .complete, now: origin + 1)
    await mirror.flush()
    #expect(try lines(home, try onlyFile(home)).count == 3)

    try await sessions.deactivateMessage(reply)
    await mirror.flush()
    var output = try lines(home, try onlyFile(home))
    #expect(output.count == 2 && !output.joined().contains("first answer"))
    #expect(try json(output[0])["message_count"] as? Int == 1)

    try await sessions.append(role: .assistant, content: [.text("second answer")], status: .complete, now: origin + 2)
    await mirror.flush()
    output = try lines(home, try onlyFile(home))
    #expect(output.count == 3 && output[2].contains("second answer") && output[2].contains("\"seq\":2"))

    try await sessions.deactivateMessage(user)
    try await sessions.deactivateMessage(output.compactMap { try? json($0)["id"] as? String }.last ?? "")
    await mirror.flush()
    #expect(names(home).isEmpty)
}

@Test func recoveringOrphanedRepliesUpdatesTheirFiles() async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let database = try RickDatabase.inMemory()
    let crashed = makeMirror(database, home)
    let first = SessionManager(database: database, history: crashed)
    _ = try await first.beginUserTurn(now: origin)
    let reply = try await first.append(role: .assistant, content: [], status: .streaming, now: origin)
    try await first.updateStatus(messageID: reply, status: .streaming, content: [.text("Half")])
    // A relaunch starts after the old process is gone; its last write must not land after the new one.
    await crashed.flush()

    let relaunched = makeMirror(database, home)
    try await SessionManager(database: database, history: relaunched).recoverOrphanedSegments()
    await relaunched.flush()
    #expect(try json(try #require(try lines(home, try onlyFile(home)).last))["status"] as? String == "interrupted")
}

// MARK: - Reconciliation

@Test func reconcileBackfillsMissingFilesAndRewritesStaleOnes() async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let database = try RickDatabase.inMemory()
    let mirror = makeMirror(database, home)
    let a = try await seed(database, title: "Alpha", chat("one"))
    let b = try await seed(database, title: "Beta", at: origin + 3600, chat("two"))
    try await database.writer.write { db in try Segment(id: UUID().uuidString, sessionId: try String.fetchOne(db, sql: "SELECT id FROM session")!, startedAt: origin).insert(db) }
    await mirror.reconcile()
    #expect(names(home).count == 2)

    // A file went missing, and another chat changed behind the mirror's back.
    try FileManager.default.removeItem(at: home.history.appendingPathComponent(try #require(names(home).first { $0.contains(a) })))
    try await database.writer.write { db in
        try MessageRecord(id: "late", segmentId: b, seq: 2, role: .user, status: .complete, contentJson: encodeContent([.text("late")]), createdAt: origin + 9000).insert(db)
        try db.execute(sql: "UPDATE segment SET message_count = 3, last_activity_at = ? WHERE id = ?", arguments: [origin + 9000, b])
    }
    await mirror.reconcile()
    #expect(names(home).count == 2)
    let beta = try #require(names(home).first { $0.contains(b) })
    #expect(try lines(home, beta).count == 4)
    #expect(try json(try lines(home, beta)[0])["message_count"] as? Int == 3)
    #expect(names(home).contains { $0.contains(a) })
}

@Test func reconcileRemovesOrphansCollapsesDuplicatesAndLeavesForeignFilesAlone() async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let database = try RickDatabase.inMemory()
    let mirror = makeMirror(database, home)
    let id = try await seed(database, title: "Real", chat())
    await mirror.reconcile()
    let real = try onlyFile(home)

    let orphan = "2027-01-15_1330_gone__\(UUID().uuidString).jsonl"
    let duplicate = "2027-01-15_1330_before-rename__\(id).jsonl"
    try Data("{}\n".utf8).write(to: home.history.appendingPathComponent(orphan))
    try FileManager.default.copyItem(at: home.history.appendingPathComponent(real), to: home.history.appendingPathComponent(duplicate))
    let foreign = ["notes.txt", "2027-01-15_1330_x__not-an-id.jsonl", "Hello.JSONL"]
    for name in foreign { try Data("mine".utf8).write(to: home.history.appendingPathComponent(name)) }
    try FileManager.default.createDirectory(at: home.history.appendingPathComponent("folder"), withIntermediateDirectories: false)
    let temp = ".\(real).\(UUID().uuidString).tmp"
    try Data("half a li".utf8).write(to: home.history.appendingPathComponent(temp))

    await mirror.reconcile()
    #expect(names(home).filter { $0.hasSuffix(".jsonl") && HistoryFile.segmentID(inFileName: $0) != nil } == [real])
    for name in foreign { #expect(try read(home, name) == "mine") }
    #expect(FileManager.default.fileExists(atPath: home.history.appendingPathComponent("folder").path))
    #expect(try read(home, temp) == "half a li")
}

@Test func chatsWithoutActiveMessagesHaveNoFile() async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let database = try RickDatabase.inMemory()
    let mirror = makeMirror(database, home)
    await mirror.reconcile()
    #expect(names(home).isEmpty)

    let id = try await seed(database, chat())
    await mirror.reconcile()
    #expect(names(home).count == 1)
    try await database.writer.write { db in try db.execute(sql: "UPDATE message SET active = 0 WHERE segment_id = ?", arguments: [id]) }
    await mirror.reconcile()
    #expect(names(home).isEmpty)
}

@Test func reconcileIsIdempotent() async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let database = try RickDatabase.inMemory()
    let mirror = makeMirror(database, home)
    for index in 0..<5 { try await seed(database, title: "Chat \(index)", at: origin + Double(index) * 3600, chat("q\(index)")) }
    await mirror.reconcile()
    let snapshot = try names(home).map { ($0, try read(home, $0), try FileManager.default.attributesOfItem(atPath: home.history.appendingPathComponent($0).path)[.modificationDate] as? Date) }
    let writes = await mirror.writes
    #expect(writes == 5)

    await mirror.reconcile()
    await HistoryMirror(database: database, home: home, timeZone: zone).reconcile()
    #expect(await mirror.writes == writes)
    let again = try names(home).map { ($0, try read(home, $0), try FileManager.default.attributesOfItem(atPath: home.history.appendingPathComponent($0).path)[.modificationDate] as? Date) }
    #expect(snapshot.map(\.0) == again.map(\.0) && snapshot.map(\.1) == again.map(\.1) && snapshot.map(\.2) == again.map(\.2))
}

@Test func aCrashMidWriteLeavesTheOldFileWhole() async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let database = try RickDatabase.inMemory()
    let mirror = makeMirror(database, home)
    let id = try await seed(database, title: "Safe", chat())
    await mirror.reconcile()
    let name = try onlyFile(home)
    let url = home.history.appendingPathComponent(name)
    let before = try read(home, name)

    // The process died after staging the new bytes and before the rename.
    let staged = try HistoryMirror.stage(Data("{\"half".utf8), beside: url)
    #expect(try read(home, name) == before)
    #expect(names(home) == [name])

    try await database.writer.write { db in try db.execute(sql: "UPDATE segment SET title = 'Safer' WHERE id = ?", arguments: [id]) }
    await mirror.reconcile()
    #expect(names(home).count == 1 && names(home)[0].contains("safer__"))
    #expect(FileManager.default.fileExists(atPath: staged.path))
    #expect(try lines(home, names(home)[0]).count == 3)

    #expect(throws: (any Error).self) { try HistoryMirror.replace(home.history.appendingPathComponent("missing/x.jsonl"), with: Data()) }
}

@Test func noBase64IsEverWritten() async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let database = try RickDatabase.inMemory()
    let mirror = makeMirror(database, home)
    let payload = Data((0..<4096).map { UInt8(truncatingIfNeeded: $0 &* 31) })
    let encoded = payload.base64EncodedString()
    let legacy = SessionManager(database: database, history: mirror)
    _ = try await legacy.beginUserTurn(now: origin)
    try await legacy.append(role: .user, content: [.text("Look"), .image(ImageSource(mediaType: "image/png", base64Data: encoded))], status: .complete, now: origin)
    await mirror.flush()
    var text = try read(home, try onlyFile(home))
    #expect(text.contains("\"inline\":true") && text.contains("\"bytes\":4096"))
    #expect(!text.contains(String(encoded.prefix(64))))

    let moved = try await AttachmentStore(directory: home.attachments).moveInlineImages(from: database)
    #expect(moved == 1)
    await mirror.reconcile()
    text = try read(home, try onlyFile(home))
    #expect(text.contains("\"path\":\"data/attachments/") && !text.contains("inline") && !text.contains(String(encoded.prefix(64))))
    let path = try #require(try json(try lines(home, try onlyFile(home))[1])["content"] as? [[String: Any]])[1]["path"] as? String
    #expect(FileManager.default.fileExists(atPath: home.root.appendingPathComponent(try #require(path)).path))
}

@Test func manyChatsAndVeryLongMessagesStayCorrect() async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let database = try RickDatabase.inMemory()
    let mirror = makeMirror(database, home)
    try await database.writer.write { db in
        let session = Session(createdAt: origin)
        try session.insert(db)
        for index in 0..<600 {
            let id = UUID().uuidString
            let start = origin + Double(index) * 60
            try Segment(id: id, sessionId: session.id, startedAt: start, preview: "chat \(index)", messageCount: 1, lastActivityAt: start).insert(db)
            try MessageRecord(segmentId: id, seq: 0, role: .user, status: .complete, contentJson: encodeContent([.text("chat \(index)")]), createdAt: start).insert(db)
        }
        let big = UUID().uuidString
        try Segment(id: big, sessionId: session.id, startedAt: origin, title: "Big", messageCount: 1, lastActivityAt: origin).insert(db)
        try MessageRecord(segmentId: big, seq: 0, role: .assistant, status: .complete, contentJson: encodeContent([.text(String(repeating: "long line é\n", count: 300_000))]), createdAt: origin).insert(db)
    }
    await mirror.reconcile()
    #expect(names(home).count == 601)
    let big = try #require(names(home).first { $0.contains("_big__") })
    let output = try lines(home, big)
    #expect(output.count == 2)
    #expect((try json(output[1])["content"] as? [[String: Any]])?.first?["text"] as? String == String(repeating: "long line é\n", count: 300_000))

    let writes = await mirror.writes
    await mirror.reconcile()
    #expect(await mirror.writes == writes)
}

// MARK: - Delete safety

@Test func reconcileNeverDeletesLookalikesSymlinksOrFolders() async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let database = try RickDatabase.inMemory()
    let mirror = makeMirror(database, home)
    let outside = home.root.appendingPathComponent("outside", isDirectory: true)
    try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
    try Data("precious".utf8).write(to: outside.appendingPathComponent("target.txt"))
    try Data("precious".utf8).write(to: outside.appendingPathComponent("inside.txt"))

    let ghost = UUID().uuidString
    let linkName = "2027-01-15_1330_link__\(ghost).jsonl"
    try FileManager.default.createSymbolicLink(at: home.history.appendingPathComponent(linkName), withDestinationURL: outside.appendingPathComponent("target.txt"))
    let folder = home.history.appendingPathComponent("2027-01-15_1330_folder__\(UUID().uuidString).jsonl", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try Data("keep".utf8).write(to: folder.appendingPathComponent("inside.txt"))
    let folderLink = "2027-01-15_1330_dirlink__\(UUID().uuidString).jsonl"
    try FileManager.default.createSymbolicLink(at: home.history.appendingPathComponent(folderLink), withDestinationURL: outside)
    let lookalikes = ["notes__x.jsonl", "2027-01-15_1330_x__\(UUID().uuidString.lowercased()).jsonl", "2027-01-15_1330_x__\(String(repeating: "A", count: 36)).jsonl"]
    for name in lookalikes { try Data("mine".utf8).write(to: home.history.appendingPathComponent(name)) }

    await mirror.reconcile()
    await mirror.reconcile()
    #expect(try String(contentsOf: outside.appendingPathComponent("target.txt"), encoding: .utf8) == "precious")
    #expect(try String(contentsOf: outside.appendingPathComponent("inside.txt"), encoding: .utf8) == "precious")
    #expect(try String(contentsOf: folder.appendingPathComponent("inside.txt"), encoding: .utf8) == "keep")
    #expect(names(home).contains(linkName) && names(home).contains(folderLink))
    for name in lookalikes { #expect(try read(home, name) == "mine") }
}

@Test func aChatsFileIsWrittenOverASymlinkWithoutTouchingItsTarget() async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let database = try RickDatabase.inMemory()
    let id = try await seed(database, id: fixtureID, title: "Linked", chat())
    let target = home.root.appendingPathComponent("target.txt")
    try Data("precious".utf8).write(to: target)
    let name = HistoryFile.name(for: try #require(try await database.reader.read { try Segment.fetchOne($0, key: id) }), timeZone: zone)
    try FileManager.default.createSymbolicLink(at: home.history.appendingPathComponent(name), withDestinationURL: target)

    await makeMirror(database, home).reconcile()
    #expect(try String(contentsOf: target, encoding: .utf8) == "precious")
    #expect(try lines(home, name).count == 3)
    #expect((try? FileManager.default.destinationOfSymbolicLink(atPath: home.history.appendingPathComponent(name).path)) == nil)
}

@Test func aDatabaseReadErrorDuringReconcileChangesNothing() async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let database = try RickDatabase.inMemory()
    let mirror = makeMirror(database, home)
    for index in 0..<3 { try await seed(database, title: "Chat \(index)", at: origin + Double(index) * 60, chat("q\(index)")) }
    await mirror.reconcile()
    let before = names(home)
    let contents = try before.map { try read(home, $0) }
    #expect(before.count == 3)

    try await database.writer.write { db in
        try db.execute(sql: "PRAGMA foreign_keys = OFF")
        try db.execute(sql: "DROP TABLE message")
    }
    let writes = await mirror.writes
    await mirror.reconcile()
    #expect(names(home) == before)
    #expect(try before.map { try read(home, $0) } == contents)
    #expect(await mirror.writes == writes)
}

@Test func aDeleteRightAfterAnAppendLeavesNoFile() async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let database = try RickDatabase.inMemory()
    let mirror = makeMirror(database, home)
    let sessions = SessionManager(database: database, history: mirror)
    for round in 0..<25 {
        let id = try await sessions.beginUserTurn(now: origin + Double(round) * 7200).segmentID
        try await sessions.append(role: .user, content: [.text("round \(round)")], status: .complete, now: origin + Double(round) * 7200)
        try await sessions.deleteSegment(id)
    }
    await mirror.flush()
    #expect(names(home).isEmpty)
}

@Test func flushReturnsAtOnceWhenTheTimeoutIsZeroAndLosesNothingOtherwise() async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let database = try RickDatabase.inMemory()
    let mirror = makeMirror(database, home)
    let sessions = SessionManager(database: database, history: mirror)
    _ = try await sessions.beginUserTurn(now: origin)
    let reply = try await sessions.append(role: .assistant, content: [], status: .streaming, now: origin)
    try await sessions.updateStatus(messageID: reply, status: .streaming, content: [.text("first")])
    try await sessions.updateStatus(messageID: reply, status: .streaming, content: [.text("trailing")])
    await mirror.flush(timeout: .zero)
    await mirror.flush()
    #expect(try read(home, try onlyFile(home)).contains("trailing"))
}

// MARK: - Fingerprint

private func fingerprint(_ home: RickHome) throws -> String? {
    try json(try #require(try lines(home, try onlyFile(home)).first))["fingerprint"] as? String
}

@Test func theFingerprintCountsSizesAndWeighsStatusByPosition() async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let database = try RickDatabase.inMemory()
    try await seed(database, id: fixtureID, chat("one"))
    await makeMirror(database, home).reconcile()
    let rows = try await database.reader.read { try MessageRecord.order(Column("seq")).fetchAll($0) }
    let sizes = rows.map { $0.contentJson.unicodeScalars.count }
    let signature = rows.enumerated().reduce(0) { $0 + ($1.offset + 1) * (sizes[$1.offset] * 8 + 2) }
    #expect(try fingerprint(home) == "\(rows.count):\(sizes.reduce(0, +)):\(signature)")
}

@Test func aContentChangeThatLeavesTheOldHeaderIdenticalIsDetected() async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let database = try RickDatabase.inMemory()
    let mirror = makeMirror(database, home)
    let id = try await seed(database, id: fixtureID, title: "Same", chat("one"))
    await mirror.reconcile()
    let header = try #require(try lines(home, try onlyFile(home)).first)
    let before = try fingerprint(home)

    // Longer text; the segment row (title, count, activity) is untouched, so the v1 header would not change.
    try await database.writer.write { db in
        try db.execute(sql: "UPDATE message SET content_json = ? WHERE id = ?", arguments: [encodeContent([.text("one, and more")]), "\(id)#1"])
    }
    await mirror.reconcile()
    #expect(try fingerprint(home) != before)
    #expect(try read(home, try onlyFile(home)).contains("one, and more"))
    let changed = try json(try #require(try lines(home, try onlyFile(home)).first))
    let original = try json(header)
    for key in ["title", "message_count", "created_at", "updated_at", "id"] { #expect(changed[key] as? NSObject == original[key] as? NSObject) }

    // Same size, different status.
    let sized = try fingerprint(home)
    try await database.writer.write { db in try db.execute(sql: "UPDATE message SET status = 'error' WHERE id = ?", arguments: ["\(id)#1"]) }
    await mirror.reconcile()
    #expect(try fingerprint(home) != sized)
    #expect(try json(try lines(home, try onlyFile(home))[2])["status"] as? String == "error")

    // A retry hides a message and shows another with the same total size and the same count.
    try await database.writer.write { db in
        try db.execute(sql: "UPDATE message SET active = 0 WHERE id = ?", arguments: ["\(id)#0"])
        try MessageRecord(id: "swap", segmentId: id, seq: 5, role: .user, status: .complete, contentJson: encodeContent([.text("one")]), createdAt: origin + 5).insert(db)
    }
    let retried = try fingerprint(home)
    await mirror.reconcile()
    #expect(try fingerprint(home) != retried)
    #expect(try lines(home, try onlyFile(home)).count == 3)
}

@Test func versionOneFilesAreRewrittenOnceAndASecondRunIsANoOp() async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let database = try RickDatabase.inMemory()
    for index in 0..<4 { try await seed(database, title: "Chat \(index)", at: origin + Double(index) * 3600, chat("q\(index)")) }
    await makeMirror(database, home).reconcile()

    // Turn every file into what the previous release wrote: version 1, no fingerprint.
    for name in names(home) {
        var all = try lines(home, name)
        var header = try json(all[0])
        header["version"] = 1
        header["fingerprint"] = nil
        all[0] = String(decoding: try JSONSerialization.data(withJSONObject: header, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
        try Data((all.joined(separator: "\n") + "\n").utf8).write(to: home.history.appendingPathComponent(name))
    }

    let upgrade = makeMirror(database, home)
    await upgrade.reconcile()
    #expect(await upgrade.writes == 4)
    for name in names(home) {
        let header = try json(try lines(home, name)[0])
        #expect(header["version"] as? Int == 3 && header["fingerprint"] is String)
    }

    let settled = try names(home).map { try read(home, $0) }
    await upgrade.reconcile()
    let again = makeMirror(database, home)
    await again.reconcile()
    let (upgraded, untouched) = (await upgrade.writes, await again.writes)
    #expect(upgraded == 4 && untouched == 0)
    #expect(try names(home).map { try read(home, $0) } == settled)
}

@Test func aMentionHasItsOwnLineShapeAndCountsAsMessageText() throws {
    let home = try makeHome()
    let blocks: [ContentBlock] = [.text("compare "), .mention(Mention(kind: .app, name: "Slack", text: "Use the Slack app")), .text(" now")]
    let record = MessageRecord(id: "m", segmentId: "s", seq: 0, role: .user, status: .complete, contentJson: encodeContent(blocks), createdAt: origin)
    let line = try json(String(decoding: HistoryFile.message(record, home: home, timeZone: zone), as: UTF8.self))
    let content = try #require(line["content"] as? [[String: Any]])
    #expect(content.map { $0["type"] as? String } == ["text", "mention", "text"])
    #expect(content[1]["kind"] as? String == "app" && content[1]["name"] as? String == "Slack" && content[1]["text"] as? String == "Use the Slack app")
    #expect(plainText(encodeContent(blocks)) == "compare Use the Slack app now")
}

@Test func theFingerprintTheMirrorComputesMatchesTheOneSQLiteComputes() async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let database = try RickDatabase.inMemory()
    let id = try await seed(database, id: fixtureID, [(.user, [.text("é one")]), (.assistant, [.text("two")]), (.user, [.text("three")])])
    try await database.writer.write { db in
        for (index, status) in [MessageRecord.Status.streaming, .aborted, .truncated, .interrupted, .error, .limited].enumerated() {
            try MessageRecord(id: "extra\(index)", segmentId: id, seq: 10 + index * 3, role: .assistant, status: status, contentJson: encodeContent([.text(String(repeating: "x", count: index + 1))]), createdAt: origin + 20).insert(db)
        }
    }
    await makeMirror(database, home).reconcile()
    let expected = try await database.reader.read { try HistoryFile.fingerprints($0) }[id]
    #expect(try fingerprint(home) == expected)
}

@Test func aQuietChatWithAnUpToDateFileIsNotReadBackFromItsMessages() async throws {
    let home = try makeHome()
    defer { try? FileManager.default.removeItem(at: home.root) }
    let database = try RickDatabase.inMemory()
    let id = try await seed(database, id: fixtureID, at: Date(timeIntervalSince1970: 1_500_000_000), chat("one"))
    let mirror = makeMirror(database, home)
    await mirror.reconcile()
    let before = try fingerprint(home)
    try await database.writer.write { db in
        try db.execute(sql: "UPDATE message SET content_json = ? WHERE id = ?", arguments: [encodeContent([.text("one, and more")]), "\(id)#1"])
    }
    await mirror.reconcile()
    #expect(try fingerprint(home) == before, "a chat idle for days whose file is newer than its last message is trusted")

    let file = home.history.appendingPathComponent(try onlyFile(home))
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)], ofItemAtPath: file.path)
    await mirror.reconcile()
    #expect(try fingerprint(home) != before && (try read(home, try onlyFile(home))).contains("one, and more"))
}
