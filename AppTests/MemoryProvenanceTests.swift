@testable import Rick
import Foundation
import RChat
import RHome
import RStore
import XCTest

@MainActor
final class MemoryProvenanceTests: XCTestCase {
    private func store() throws -> (MemoryStore, URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("rick-memory-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (MemoryStore(directory: directory, embedder: nil), directory)
    }

    func testABlockMapsBackToTheFactsItListsInBlockOrder() async throws {
        let (memory, directory) = try store()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cat = try await memory.remember("The user's cat is named Pixel.", source: "remember my cat is Pixel", kind: .preference)
        let tea = try await memory.remember("The user drinks green tea.", source: "remember I drink green tea", kind: .preference)
        let core = await memory.core(instructions: "", limit: 4_000)
        let block = MemorySnapshot.take(core, now: .now).text
        let facts = await memory.facts()
        let ids = MemoryProvenance.ids(in: "\n" + block, facts: facts)
        XCTAssertEqual(Set(ids), [cat.id, tea.id])
        XCTAssertEqual(ids, core.facts.map(\.id))
    }

    func testAFactForgottenSinceMatchesNothing() async throws {
        let (memory, directory) = try store()
        defer { try? FileManager.default.removeItem(at: directory) }
        let tea = try await memory.remember("The user drinks green tea.", source: "remember tea", kind: .preference)
        let cat = try await memory.remember("The user owns a cat.", source: "remember cat", kind: .preference)
        let block = "\n" + MemorySnapshot.take(await memory.core(instructions: "", limit: 4_000), now: .now).text
        try await memory.forget(id: cat.id)
        let facts = await memory.facts()
        XCTAssertEqual(MemoryProvenance.ids(in: block, facts: facts), [tea.id])
        XCTAssertEqual(MemoryProvenance.ids(in: block, facts: []), [])
        XCTAssertEqual(MemoryProvenance.ids(in: "", facts: facts), [])
    }

    func testTheHeaderLineIsNeverTakenForAFact() {
        XCTAssertEqual(MemoryProvenance.ids(in: "\nWhat you remember:\n- Likes tea", facts: []), [])
    }

    func testAFactForgottenBeforeTheReplyIsSavedKeepsNoText() async throws {
        let (memory, directory) = try store()
        defer { try? FileManager.default.removeItem(at: directory) }
        let tea = try await memory.remember("The user drinks green tea.", source: "remember tea", kind: .preference)
        let cat = try await memory.remember("The user owns a cat.", source: "remember cat", kind: .preference)
        let dog = try await memory.remember("The user owns a dog.", source: "remember dog")
        try await memory.forget(id: cat.id)
        try await memory.forget(id: dog.id)
        let use = await MemoryUse.recording(snapshot: [tea.id, cat.id], recalled: [dog.id], in: memory)
        XCTAssertEqual(use.texts, [tea.id: "The user drinks green tea.", cat.id: "", dog.id: ""])
        XCTAssertEqual(use.stored.map(\.factID), [dog.id, tea.id, cat.id])
        XCTAssertTrue(use.isForgotten(cat.id))
        XCTAssertTrue(use.isForgotten(dog.id))
        XCTAssertFalse(use.isForgotten(tea.id))
    }

    func testRecalledFactsComeFirstAndNoIdRepeats() {
        let use = MemoryUse(snapshot: ["a", "b", "c"], recalled: ["c", "d"])
        XCTAssertEqual(use.ids, ["c", "d", "a", "b"])
        XCTAssertFalse(use.isEmpty)
        XCTAssertTrue(MemoryUse(snapshot: [], recalled: []).isEmpty)
    }

    func testRecallIsKeptPerTaskAndTakenOnce() async throws {
        let (memory, directory) = try store()
        defer { try? FileManager.default.removeItem(at: directory) }
        await memory.noteRecalled(["a", "b"], task: "t1")
        await memory.noteRecalled(["b", "c"], task: "t1")
        await memory.noteRecalled(["z"], task: "t2")
        await memory.noteRecalled([], task: "t3")
        let first = await memory.takeRecalled(task: "t1")
        let again = await memory.takeRecalled(task: "t1")
        let other = await memory.takeRecalled(task: "t3")
        XCTAssertEqual(first, ["a", "b", "c"])
        XCTAssertEqual(again, [])
        XCTAssertEqual(other, [])
        let second = await memory.takeRecalled(task: "t2")
        XCTAssertEqual(second, ["z"])
    }

    func testRecallKeepsOnlyTheNewestTasks() async throws {
        let (memory, directory) = try store()
        defer { try? FileManager.default.removeItem(at: directory) }
        for index in 0..<100 { await memory.noteRecalled(["f\(index)"], task: "t\(index)") }
        let oldest = await memory.takeRecalled(task: "t0")
        let newest = await memory.takeRecalled(task: "t99")
        XCTAssertEqual(oldest, [])
        XCTAssertEqual(newest, ["f99"])
    }

    func testTheTurnLogHandsABlockToTheChatOnceAndStaysBounded() {
        let log = TurnMemoryLog()
        log.note("\n- a", for: "t1")
        log.note("", for: "t2")
        log.note("\n- b", for: nil)
        XCTAssertEqual(log.take("t1"), "\n- a")
        XCTAssertNil(log.take("t1"))
        XCTAssertNil(log.take("t2"))
        for index in 0...TurnMemoryLog.kept { log.note("\n- \(index)", for: "task\(index)") }
        XCTAssertNil(log.take("task0"))
        XCTAssertEqual(log.take("task\(TurnMemoryLog.kept)"), "\n- \(TurnMemoryLog.kept)")
    }

    func testWhatAReplyUsedSurvivesTheTripThroughTheStore() {
        let use = MemoryUse(snapshot: ["a", "b"], recalled: ["c", "a"], texts: ["a": "likes tea", "b": "owns a cat", "c": "lives in Oslo", "x": "unused"])
        XCTAssertEqual(use.stored.map(\.factID), ["c", "a", "b"])
        let back = MemoryUse(stored: use.stored)
        XCTAssertEqual(back?.ids, use.ids)
        XCTAssertEqual(back?.recalled, ["c", "a"])
        XCTAssertEqual(back?.texts["b"], "owns a cat")
        XCTAssertNil(back?.texts["x"])
        XCTAssertNil(MemoryUse(stored: []))
        XCTAssertTrue(MemoryUse(snapshot: ["gone"], recalled: [], texts: [:]).stored.isEmpty, "a fact with no known text is not saved")
    }

    func testAReplyReloadedFromHistoryStillShowsTheMemoryNote() async throws {
        let sessions = SessionManager(database: try RickDatabase.inMemory())
        let turn = try await sessions.beginUserTurn()
        try await sessions.append(role: .user, content: [.text("What is my cat called?")], status: .complete)
        let reply = try await sessions.append(role: .assistant, content: [.text("Pixel.")], status: .complete)
        let use = MemoryUse(snapshot: ["a"], recalled: ["b"], texts: ["a": "The user's cat is named Pixel.", "b": "The user drinks green tea."])
        try await sessions.recordMemory(use.stored, for: [reply])

        let rows = DisplayMessage.rows(from: try await sessions.resumeConversation(turn.segmentID))
        XCTAssertNil(rows.first?.memory, "a question has no memory note")
        let loaded = try XCTUnwrap(rows.last?.memory)
        XCTAssertEqual(loaded, use)
        XCTAssertEqual(loaded.texts["a"], "The user's cat is named Pixel.", "the note reads as the reply used it, whatever the fact says now")
    }

    func testForgettingFromTheNoteScrubsTheSavedTextAndTheReloadedNoteShowsAPlaceholder() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-forget-home-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let home = RickHome(root: root)
        try home.prepare()
        let database = try RickDatabase.inMemory()
        let sessions = SessionManager(database: database)
        let chat = ChatStore(core: RickCore(database: database, home: home), sessions: sessions)
        let live = try XCTUnwrap(chat.core.toolSystem.memory)
        await chat.watchForgetting()
        let tea = try await live.remember("The user drinks green tea.", source: "remember tea", kind: .preference)
        let cat = try await live.remember("The user owns a cat.", source: "remember cat", kind: .preference)

        let turn = try await sessions.beginUserTurn()
        try await sessions.append(role: .user, content: [.text("What do I drink?")], status: .complete)
        let reply = try await sessions.append(role: .assistant, content: [.text("Green tea.")], status: .complete)
        let use = MemoryUse(snapshot: [tea.id, cat.id], recalled: [], texts: [tea.id: tea.text, cat.id: cat.text])
        try await sessions.recordMemory(use.stored, for: [reply])
        var shown = DisplayMessage(id: reply, role: .assistant)
        shown.memory = use
        chat.messages = [shown]

        let pane = MemoryModel(core: chat.core)
        await pane.forget(tea, reason: "")

        var rows = DisplayMessage.rows(from: try await sessions.resumeConversation(turn.segmentID))
        var loaded = try XCTUnwrap(rows.last?.memory)
        XCTAssertTrue(loaded.isForgotten(tea.id), "the reloaded note shows the placeholder")
        XCTAssertEqual(loaded.texts[tea.id], "", "the saved text is gone")
        XCTAssertFalse(loaded.isForgotten(cat.id))
        XCTAssertEqual(loaded.texts[cat.id], cat.text)
        XCTAssertEqual(chat.messages.first?.memory?.texts[tea.id], "", "the reply on screen lets go of it too")
        XCTAssertEqual(chat.messages.first?.memory?.texts[cat.id], cat.text)

        await pane.load()
        let forgot = try XCTUnwrap(pane.changes.first)
        XCTAssertFalse(forgot.undone)
        await pane.undo(forgot)
        await pane.load()
        let undone = try XCTUnwrap(pane.changes.first { $0.id == forgot.id })
        XCTAssertTrue(undone.undone, "Recent changes marks the forget it took back")
        XCTAssertNil(undone.undo, "and offers no second Undo")
        rows = DisplayMessage.rows(from: try await sessions.resumeConversation(turn.segmentID))
        loaded = try XCTUnwrap(rows.last?.memory)
        XCTAssertTrue(loaded.isForgotten(tea.id), "undoing the forget does not bring the old note text back")
        let restored = await live.fact(id: tea.id)
        XCTAssertEqual(restored?.text, tea.text, "the fact itself is back")
    }
}
