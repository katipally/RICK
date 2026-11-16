import CryptoKit
import Foundation
import GRDB
import RChat
import RCore
import RHome
import RMeetings
import RSources
import RStore
import Testing
@testable import RHome
@testable import RMeetings
@testable import RSources

/// Eight deterministic dimensions per word, so semantic search has real vectors to rank without loading the system model.
private let fakeEmbedder = MemoryEmbedder(revision: "stress-1") { text in
    var vector = [Float](repeating: 0.01, count: 32)
    for word in text.lowercased().split(whereSeparator: { !$0.isLetter }) { vector[Int(Array(SHA256.hash(data: Data(word.utf8)))[0] % 32)] += 1 }
    return vector
}

@Suite(.serialized, .tags(.stress), .enabled(if: Stress.enabled)) @MainActor
struct ScaleStoreTests {
    @Test func tenThousandMemories() async throws {
        let home = try Stress.home("scale-memory")
        defer { try? FileManager.default.removeItem(at: home.root) }
        let store = MemoryStore(directory: home.memory, embedder: fakeEmbedder)
        try FileManager.default.createDirectory(at: home.memory, withIntermediateDirectories: true)
        for index in 0..<9_900 {
            try "Fact \(index) about topic\(index % 97) and person\(index % 331) who likes thing\(index % 53)\n".write(to: home.memory.appendingPathComponent("seed\(index).md"), atomically: false, encoding: .utf8)
        }
        var saves = Latencies()
        var ids: [String] = []
        let cold = try await timed { _ = try await store.remember("Cold start fact", source: "stress") }.seconds
        Stress.report("memory first remember (cold index, 10k on disk)", String(format: "%.0f ms", cold * 1000))
        for index in 0..<100 {
            let text = "Fresh fact \(index) about topic\(index % 97) and person\(index % 331)"
            saves.add(try await timed { ids.append(try await store.remember(text, source: "stress \(index)").id) }.seconds)
        }
        Stress.report("memory remember with 10k on disk", saves.summary)
        let search = try await sample(40) { index in _ = await store.search("person\(index % 331) topic\(index % 97)", limit: 8) }
        let find = try await sample(40) { index in _ = await store.find("thing\(index % 53)") }
        let snapshot = try await sample(20) { _ in _ = await store.snapshot(matching: "topic5 person7", characters: 4000) }
        let listing = try await sample(20) { _ in _ = await store.list() }
        Stress.report("memory read", "search \(search.summary); find \(find.summary); snapshot \(snapshot.summary); list \(listing.summary)")
        var revisions = Latencies(), forgets = Latencies(), undos = Latencies()
        for id in ids.suffix(100) {
            revisions.add(try await timed { _ = try await store.revise(id: id, text: "Revised fact for \(id)") }.seconds)
            let entry = try #require(await store.lastChange(of: id))
            undos.add(try await timed { try await store.undo(entry.id) }.seconds)
            forgets.add(try await timed { _ = try await store.forget(id: id) }.seconds)
            #expect(await store.fact(id: id) == nil)
        }
        Stress.report("memory revise/undo/forget", "revise \(revisions.summary); undo \(undos.summary); forget \(forgets.summary)")
        // A save updates the cached index in place, so only the first read after a hand edit or another process's save lists and stats the folder, O(F) with F at 10k and bounded by scanLimit for the reads: a known cost, so the bound is looser than the hot paths'.
        for latencies in [saves, revisions, forgets, search] { #expect(latencies.percentile(0.99) < 0.25, "\(latencies.summary)") }
        let journal = await store.journal()
        #expect(journal.count <= MemoryStore.journalLimit)
        let files = try FileManager.default.contentsOfDirectory(atPath: home.memory.path).filter { $0.hasSuffix(".md") }
        #expect(files.count == 9_901, "files on disk \(files.count)")
    }

    @Test func fiftyThousandMessagesAcrossFiveHundredChats() async throws {
        let home = try Stress.home("scale-chats")
        defer { try? FileManager.default.removeItem(at: home.root) }
        try home.prepare()
        let database = try await RickDatabase.open(directory: home.data)
        let mirror = HistoryMirror(database: database, home: home, interval: .seconds(60))
        let sessions = SessionManager(database: database, history: mirror)
        let base = Date.now.addingTimeInterval(-86_400 * 30)
        var ids: [String] = []
        var appends = Latencies()
        let words = ["alpha", "bravo", "charlie", "delta", "echo", "foxtrot", "golf", "hotel", "india", "juliet"]
        for chat in 0..<500 {
            let id = try await sessions.createSideChat(title: "Chat \(chat)", now: base.addingTimeInterval(Double(chat) * 60))
            ids.append(id)
            for message in 0..<100 {
                let text = "message \(message) of chat \(chat) about \(words[(chat + message) % 10]) \(words[(chat * 7 + message) % 10]) needle\(chat % 50)"
                appends.add(try await timed {
                    try await sessions.append(role: message % 2 == 0 ? .user : .assistant, content: [.text(text)], status: .complete, to: id, now: base.addingTimeInterval(Double(chat) * 60 + Double(message)))
                }.seconds)
            }
        }
        Stress.report("chats append x50k", appends.summary)
        #expect(appends.percentile(0.99) < Stress.hotPath)
        let open = try await sample(50) { index in _ = try await sessions.resumeConversation(ids[index * 10]) }
        let pageNewest = try await sample(100) { index in _ = try await sessions.page(inSegment: ids[index * 5], before: nil, limit: 30) }
        let pageDeep = try await sample(100) { index in _ = try await sessions.page(inSegment: ids[index * 5], before: 50, limit: 30) }
        var list = Latencies(), cursor: SessionManager.SegmentCursor?
        repeat {
            let page = try await timed { try await sessions.segments(after: cursor, limit: 40) }
            list.add(page.seconds); cursor = page.value.next
        } while cursor != nil
        let earlier = try await sample(30) { _ in _ = try await sessions.earlierMessages(excluding: nil, before: nil, limit: 30) }
        let search = try await sample(40) { index in _ = try await sessions.search("needle\(index % 50)") }
        let searchPhrase = try await sample(20) { _ in _ = try await sessions.search("alpha bravo charlie") }
        Stress.report("chats read", "open \(open.summary); page(newest) \(pageNewest.summary); page(deep) \(pageDeep.summary); segment list \(list.summary); earlierMessages \(earlier.summary); search \(search.summary); multi-word \(searchPhrase.summary)")
        for latencies in [open, pageNewest, pageDeep, list, earlier, search] { #expect(latencies.percentile(0.99) < Stress.hotPath, "\(latencies.summary)") }
        let (_, reconcile) = await timed { await mirror.reconcile() }
        Stress.report("history mirror reconcile 500 chats", String(format: "%.0f ms", reconcile * 1000))
        let files = try FileManager.default.contentsOfDirectory(atPath: home.history.path)
        #expect(files.count == 500, "one file per chat, found \(files.count)")
        let count = try await database.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM message")! }
        #expect(count == 50_000)
        try await database.close()
    }

    @Test func tenThousandTasksWithEvents() async throws {
        let home = try Stress.home("scale-tasks")
        defer { try? FileManager.default.removeItem(at: home.root) }
        try home.prepare()
        let database = try await RickDatabase.open(directory: home.data)
        var retention = TaskRetention()
        retention.keepFinished = 20_000
        let store = TaskStore(database: database, retention: retention)
        var creates = Latencies(), updates = Latencies()
        var ids: [TaskID] = []
        for index in 0..<10_000 {
            let record = TaskRecord(origin: index % 3 == 0 ? "routine" : "cli", goal: "task \(index) " + String(repeating: "g", count: 200), status: .running)
            let made = try await timed { try await store.create(record, events: [.taskCreated(goal: record.goal, origin: record.origin)] + (0..<4).map { .textDelta(text: "chunk \($0)") }) }
            creates.add(made.seconds); ids.append(made.value.id)
            if index % 2 == 0 {
                updates.add(try await timed { _ = try await store.update(record.id) { $0.status = .completed; $0.outcome = .completed; return [.turnEnded(status: .completed, outcome: .completed)] } }.seconds)
            }
        }
        Stress.report("tasks create/update x10k (5 events each)", "create \(creates.summary); update \(updates.summary)")
        let recent = try await sample(100) { _ in _ = try await store.recent(limit: 50) }
        let recentSkip = try await sample(50) { _ in _ = try await store.recent(limit: 50, excluding: "routine") }
        let events = try await sample(100) { index in _ = try await store.events(of: ids[index * 90], limit: 500) }
        let newest = try await sample(100) { index in _ = try await store.newestEvents(of: ids[index * 90], limit: 200) }
        let allEvents = try await sample(50) { _ in _ = try await store.events(since: 25_000, limit: 500) }
        let queued = try await sample(50) { _ in _ = try await store.queued(); _ = try await store.parked() }
        let finished = try await sample(50) { _ in _ = try await store.lastFinished(excluding: "routine") }
        Stress.report("tasks read", "recent \(recent.summary); recent(excluding) \(recentSkip.summary); events \(events.summary); newestEvents \(newest.summary); events(since) \(allEvents.summary); queued+parked \(queued.summary); lastFinished \(finished.summary)")
        for latencies in [creates, updates, recent, recentSkip, events, newest, allEvents, queued, finished] { #expect(latencies.percentile(0.99) < Stress.hotPath, "\(latencies.summary)") }
        let (_, recovery) = await timed { try? await store.recoverInterrupted() }
        let (pruned, retentionTime) = await timed { try? await store.enforceRetention() }
        Stress.report("tasks recoverInterrupted / retention", String(format: "recover %.0f ms; retention pruned %d in %.0f ms", recovery * 1000, pruned ?? -1, retentionTime * 1000))
        try await database.close()

        let capped = try await RickDatabase.open(directory: try Stress.home("scale-tasks-default").data)
        let keeper = TaskStore(database: capped)
        for index in 0..<2_000 {
            let record = TaskRecord(origin: "cli", goal: "t\(index)", status: .completed, outcome: .completed)
            _ = try await keeper.create(record, events: [.taskCreated(goal: "t", origin: "cli")])
        }
        let left = try await keeper.recent(limit: 5_000).count
        #expect(left <= 500 + 64 + 1, "retention bounds finished tasks, left \(left)")
        let orphans = try await capped.reader.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM task_events WHERE task_id NOT IN (SELECT id FROM tasks)") ?? 0 }
        #expect(orphans == 0, "no orphan events after pruning")
        try await capped.close()
    }

    @Test func twoHundredMeetingsTwoThousandLinesEach() async throws {
        let home = try Stress.home("scale-meetings")
        defer { try? FileManager.default.removeItem(at: home.root) }
        let database = try await MeetingDatabase.open(directory: home.meetings)
        let store = MeetingStore(database: database, directory: home.meetings)
        var ids: [String] = []
        var seed = Latencies()
        let words = (0..<2_000).map { "w\($0)x" }
        var generator = SystemRandomNumberGenerator()
        for meeting in 0..<200 {
            let record = try await store.create(NewMeeting(title: "Meeting \(meeting) \(words[meeting % 10])", started: Date.now.addingTimeInterval(-Double(meeting) * 3600)))
            ids.append(record.id)
            let lines = (0..<2_000).map { MeetingLine(channel: $0 % 2 == 0 ? .me : .them, startMS: $0 * 3_000, endMS: $0 * 3_000 + 2_500, text: "we should talk about \((0..<8).map { _ in words.randomElement(using: &generator)! }.joined(separator: " ")) item\($0) in m\(meeting)") }
            seed.add(try await timed { try await store.replaceLines(meeting: record.id, lines) }.seconds)
        }
        Stress.report("meetings seed 400k lines", seed.summary)
        let search = try await sample(40) { index in _ = try await store.search(words[index * 37 % 2_000], from: nil, to: nil, limit: 10) }
        let ubiquitous = try await sample(5) { _ in _ = try await store.search("should talk about", from: nil, to: nil, limit: 10) }
        let searchRare = try await sample(40) { index in _ = try await store.search("item\(index * 37) m\(index)", from: nil, to: nil, limit: 10) }
        let short = try await sample(20) { _ in _ = try await store.search("ab", from: nil, to: nil, limit: 10) }
        let empty = try await sample(40) { _ in _ = try await store.search("", from: nil, to: nil, limit: 10) }
        let recent = try await sample(40) { _ in _ = try await store.meetings(limit: 50) }
        let detail = try await sample(20) { index in _ = try await store.meeting(id: ids[index]) }
        Stress.report("meetings read", "search \(search.summary); every-line phrase (report only) \(ubiquitous.summary); rare \(searchRare.summary); 2-char \(short.summary); empty \(empty.summary); list \(recent.summary); detail(2k lines) \(detail.summary)")
        for latencies in [search, searchRare, empty, recent] { #expect(latencies.percentile(0.99) < Stress.hotPath, "\(latencies.summary)") }
        #expect(detail.percentile(0.99) < 0.25)
        try await database.close()
    }

    /// 200 first names by 250 surnames, so a common name is shared by a few hundred entities, as in a real address book.
    private static func person(_ n: Int) -> String { "First\(n % 200) Last\(n / 200 % 250)" }

    @Test func personalGraphWithLargeTables() async throws {
        let home = try Stress.home("scale-graph")
        defer { try? FileManager.default.removeItem(at: home.root) }
        try FileManager.default.createDirectory(at: home.sources, withIntermediateDirectories: true)
        let database = try await SourceDatabase.open(directory: home.sources)
        let graph = PersonalGraph(database: database)
        let now = Date.now
        var records = Latencies()
        for batch in 0..<100 {
            let groups = (0..<500).map { index -> [RSources.Mention] in
                let n = batch * 500 + index
                return [RSources.Mention(kind: .person, key: "mail:p\(n)@x.com", aliases: ["tel:\(5_550_000 + n)"], name: Self.person(n), origin: .messages, at: now),
                        RSources.Mention(kind: .person, key: "mail:p\((n * 7) % 50_000)@x.com", name: Self.person((n * 7) % 50_000), origin: .mail, at: now),
                        RSources.Mention(kind: .topic, key: "topic:t\(n % 500)", name: "Topic \(n % 500)", origin: .browser, at: now)]
            }
            records.add(try await timed { try await graph.record(groups) }.seconds)
        }
        Stress.report("graph record 50k entities in 100 batches of 500 groups", records.summary)
        let find = try await sample(50) { index in _ = try await graph.find(Self.person(index * 13), kinds: [.person], allowed: 255, from: nil, to: nil, limit: 10) }
        let findTop = try await sample(20) { _ in _ = try await graph.find("", kinds: PersonalKind.allCases, allowed: 255, from: nil, to: nil, limit: 20) }
        let neighbors = try await sample(50) { index in _ = try await graph.neighbors(of: Int64(index + 1), allowed: 255, limit: 10) }
        let mentioned = try await sample(50) { index in _ = try await graph.mentioned(in: "Did \(Self.person(index * 11)) call about Topic 3", allowed: 255, limit: 10) }
        Stress.report("graph read", "find \(find.summary); top \(findTop.summary); neighbors \(neighbors.summary); mentioned \(mentioned.summary)")
        for latencies in [find, neighbors, mentioned] { #expect(latencies.percentile(0.99) < Stress.hotPath, "\(latencies.summary)") }
        try await database.close()
    }
}
