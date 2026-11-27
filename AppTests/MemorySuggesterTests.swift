@testable import Rick
import Foundation
import FoundationModels
import os
import RChat
import RCore
import RHome
import RStore
import XCTest

/// `propose` stands in for the model, so `backend.model` is never asked.
private let backend = LocalBackend(model: SystemLanguageModel.default, contextSize: 32_000) { _, _ in 0 }

@MainActor
final class MemorySuggesterTests: XCTestCase {
    private var root: URL!
    private var core: RickCore!
    private var sessions: SessionManager!
    private let clock = OSAllocatedUnfairLock(initialState: Date())
    private let calls = OSAllocatedUnfairLock(initialState: 0)

    override func setUp() async throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-reflect-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        core = RickCore(database: try RickDatabase.inMemory(), home: home)
        sessions = SessionManager(database: core.database)
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func suggester(admit: @escaping @Sendable () async throws(SideJobRefusal) -> LocalBackend = { backend },
                           propose: @escaping @Sendable (String) async throws -> [MemoryOps.Op] = { _ in [] }) -> MemorySuggester {
        MemorySuggester(core: core, settle: .zero, now: { [clock] in clock.withLock { $0 } }, admit: admit) { [calls] _, input in
            calls.withLock { $0 += 1 }
            return try await propose(input)
        }
    }

    private func advance(minutes: Double) { clock.withLock { $0 = $0.addingTimeInterval(minutes * 60) } }
    private var passes: Int { calls.withLock { $0 } }

    /// The person's messages in the notch chat, after Rick's `reply` when given.
    private func say(_ words: String..., after reply: String? = nil) async throws {
        _ = try await sessions.beginUserTurn()
        if let reply { try await sessions.append(role: .assistant, content: [.text(reply)], status: .complete) }
        for text in words { try await sessions.append(role: .user, content: [.text(text)], status: .complete) }
    }

    func testAPassRunsOnThreeMessagesOrTwentyIdleMinutesOrAFoldAndNeverInsideTheCooldown() async throws {
        let memory = suggester()
        try await say("I just moved into a new flat downtown")
        await memory.reflect()
        XCTAssertEqual(passes, 1, "the first pass has no last pass to wait on")

        try await say("The flat has two bedrooms", "It has a balcony too", "The balcony faces the park")
        advance(minutes: 5)
        await memory.reflect()
        XCTAssertEqual(passes, 1, "three are waiting, but the last pass was 5 minutes ago")
        advance(minutes: 6)
        await memory.reflect()
        XCTAssertEqual(passes, 2, "three waiting after the cooldown")

        try await say("I water the plants on Sundays", "The plants are ferns")
        advance(minutes: 11)
        await memory.reflect()
        XCTAssertEqual(passes, 2, "two waiting, 11 minutes since the last pass")

        advance(minutes: 10)
        await memory.reflect()
        XCTAssertEqual(passes, 3, "two waiting and 21 minutes since the last pass")

        try await say("The cello practice is at noon")
        advance(minutes: 11)
        memory.folded()
        for _ in 0..<500 where passes < 4 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(passes, 4, "a fold passes the count rule once the cooldown is over")
    }

    func testAnOpWhoseTargetChangedWhileTheModelReadIsDroppedAndTheRestApply() async throws {
        let store = try XCTUnwrap(core.toolSystem.memory)
        let flat = try await store.remember("The user lives in a flat with a red door.", source: "my flat has a red door", origin: "chat", status: .tentative)
        try await say("My flat door is blue now and my bike is named Comet")
        let memory = suggester(propose: { [id = flat.id] _ in
            _ = try await store.revise(id: id, text: "The user lives in a flat with a green door.")
            return [MemoryOps.Op(kind: .archive, message: 1, quote: "My flat door is blue now", target: id),
                    MemoryOps.Op(kind: .add, message: 1, quote: "my bike is named Comet", text: "The user has a bike named Comet.", status: .stated)]
        })
        await memory.reflect()
        let kept = await store.fact(id: flat.id)
        XCTAssertEqual(kept?.text, "The user lives in a flat with a green door.")
        let bike = await store.facts().first { $0.text == "The user has a bike named Comet." }
        XCTAssertEqual(bike?.status, .tentative, "a pass writes only inferred facts, whatever the model said")
    }

    func testAnUpdateKeepsTheOldFactsWordsAndNeedsOnlyTheNewOnesFromTheQuote() async throws {
        let store = try XCTUnwrap(core.toolSystem.memory)
        let dog = try await store.remember("The user's dog Max is 4 years old.", source: "Max is 4", origin: "chat", status: .tentative)
        try await say("Max turned 5 today")
        let memory = suggester(propose: { [id = dog.id] _ in
            [MemoryOps.Op(kind: .update, message: 1, quote: "Max turned 5 today", text: "The user's dog Max is 5 years old.", target: id)]
        })
        await memory.reflect()
        let texts = await store.facts().map(\.text)
        XCTAssertEqual(texts, ["The user's dog Max is 5 years old."])
    }

    func testOnlyAWindowTheModelCannotReadCountsTowardSkippingIt() async throws {
        let store = try XCTUnwrap(core.toolSystem.memory)
        try await say("I just moved into a new flat downtown")
        let locked = suggester(propose: { _ in throw HTTPFailure(status: 401) })
        for _ in 0..<3 {
            await locked.reflect()
            advance(minutes: 21)
        }
        let afterAuth = await store.reflectMark()
        XCTAssertNil(afterAuth, "an expired key is the provider's fault, not the window's")

        let garbled = suggester(propose: { _ in throw MemoryOps.Rejection.tooMany })
        for _ in 0..<3 {
            await garbled.reflect()
            advance(minutes: 21)
        }
        let afterBad = await store.reflectMark()
        XCTAssertNotNil(afterBad, "three answers that fail the checks skip the window")
    }

    func testArchivingAStatedFactAndUpdatingAHandWrittenOneAreOnlyOffered() async throws {
        let store = try XCTUnwrap(core.toolSystem.memory)
        let job = try await store.remember("The user works at the bakery on Elm.", source: "I work at the bakery on Elm", origin: "chat", status: .stated)
        let van = try await store.remember("The user drives a grey van.", source: "I drive a grey van")
        try await say("I no longer work at the bakery on Elm, and I drive a green van now")
        let memory = suggester(propose: { [job = job.id, van = van.id] _ in
            [MemoryOps.Op(kind: .archive, message: 1, quote: "I no longer work at the bakery on Elm", target: job),
             MemoryOps.Op(kind: .update, message: 1, quote: "I drive a green van now", text: "The user drives a green van.", target: van)]
        })
        await memory.reflect()
        let stillThere = await (store.fact(id: job.id), store.fact(id: van.id))
        XCTAssertNotNil(stillThere.0)
        XCTAssertEqual(stillThere.1?.text, van.text)
        XCTAssertEqual(memory.suggestions.count, 2)
        let archive = try XCTUnwrap(memory.suggestions.first { $0.fact.isEmpty })
        XCTAssertEqual(archive.archives, [job.id])
        XCTAssertEqual(archive.about, job.text)
        let update = try XCTUnwrap(memory.suggestions.first { !$0.fact.isEmpty })
        XCTAssertEqual(update.replacing, van.id)
        XCTAssertEqual(update.fact, "The user drives a green van.")
        memory.chatMoved()
        XCTAssertEqual(memory.suggestions.count, 2, "sending the next message keeps what is still unanswered")
    }

    func testAnUpdateToAStatedFactIsOfferedAndAYesKeepsItStatedAsConfirmedByThePerson() async throws {
        let store = try XCTUnwrap(core.toolSystem.memory)
        let dog = try await store.remember("The user's dog Max is 4 years old.", source: "Max is 4", origin: "chat", status: .stated)
        try await say("Max turned 5 today")
        let memory = suggester(propose: { [id = dog.id] _ in
            [MemoryOps.Op(kind: .update, message: 1, quote: "Max turned 5 today", text: "The user's dog Max is 5 years old.", target: id)]
        })
        await memory.reflect()
        let untouched = await store.fact(id: dog.id)
        XCTAssertEqual(untouched?.text, dog.text, "a pass never rewrites a stated fact on its own")
        let offer = try XCTUnwrap(memory.suggestions.first)
        XCTAssertEqual(offer.replacing, dog.id)
        XCTAssertEqual(offer.status, .stated)

        memory.accept(offer)
        var updated: MemoryFact?
        for _ in 0..<500 where updated == nil {
            updated = await store.facts().first { $0.text == "The user's dog Max is 5 years old." }
            if updated == nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        let saved = try XCTUnwrap(updated)
        XCTAssertEqual(saved.status, .stated)
        XCTAssertEqual(saved.writer?.path, .tool, "the Yes records the person as the one who confirmed it")
        let replaced = await store.fact(id: dog.id)
        XCTAssertNil(replaced)
    }

    func testMergingTwoTentativeFactsArchivesTheSecondAsMergedByTheNewOne() async throws {
        let store = try XCTUnwrap(core.toolSystem.memory)
        let first = try await store.remember("The user has a dog named Rex.", source: "my dog is Rex", origin: "chat", status: .tentative)
        let second = try await store.remember("The user owns a dog called Rex.", source: "I own a dog called Rex", origin: "chat", status: .tentative)
        try await say("Rex my dog loves the beach")
        let memory = suggester(propose: { [a = first.id, b = second.id] _ in
            [MemoryOps.Op(kind: .merge, message: 0, quote: "", text: "The user has a dog named Rex.", target: a, other: b)]
        })
        await memory.reflect()
        let facts = await store.facts()
        let merged = try XCTUnwrap(facts.first { $0.text == "The user has a dog named Rex." })
        XCTAssertNotEqual(merged.id, first.id)
        let archived = await store.archived()
        let gone = try XCTUnwrap(archived.first { $0.id == second.id }?.archive)
        XCTAssertEqual(gone.reason, .merged)
        XCTAssertEqual(gone.by, merged.id)
        XCTAssertEqual(archived.first { $0.id == first.id }?.archive?.reason, .superseded)
    }

    func testALessonWithATargetReplacesIt() async throws {
        let old = try await core.lessons.remember("Use the Work calendar for family events.", source: "use the Work calendar for family events", origin: "chat", status: .tentative)
        try await say("No, use my Home calendar for family events", after: "I added the picnic to your Work calendar.")
        let memory = suggester(propose: { [id = old.id] _ in
            [MemoryOps.Op(kind: .lesson, message: 1, quote: "use my Home calendar for family events", text: "Use the Home calendar for family events.", target: id,
                          did: "added the picnic to your Work calendar")]
        })
        await memory.reflect()
        let replaced = await core.lessons.fact(id: old.id)
        XCTAssertNil(replaced)
        let archived = await core.lessons.archived()
        XCTAssertEqual(archived.first { $0.id == old.id }?.archive?.reason, .superseded)
        let lessons = await core.lessons.facts()
        let lesson = try XCTUnwrap(lessons.first { $0.text == "Use the Home calendar for family events." })
        XCTAssertEqual(lesson.did, "added the picnic to your Work calendar")
        XCTAssertEqual(lesson.writer?.path, .reflect)
    }

    func testUndoOnTheNoticeTakesBackTheWholePassInBothStores() async throws {
        let store = try XCTUnwrap(core.toolSystem.memory)
        try await say("No, use my Home calendar for family events, my sister Mia is visiting", after: "I added the picnic to your Work calendar.")
        let memory = suggester(propose: { _ in
            [MemoryOps.Op(kind: .add, message: 1, quote: "my sister Mia is visiting", text: "The user's sister Mia is visiting.", status: .stated),
             MemoryOps.Op(kind: .lesson, message: 1, quote: "use my Home calendar for family events", text: "Use the Home calendar for family events.",
                          did: "added the picnic to your Work calendar")]
        })
        await memory.reflect()
        let learned = await (store.facts().count, core.lessons.facts().count)
        XCTAssertEqual(learned.0, 1)
        XCTAssertEqual(learned.1, 1)
        let id = "memory-learned-\(Int(Date.now.timeIntervalSince1970 / 3_600))"
        let proactive = core.proactive
        try XCTSkipUnless(([proactive.current].compactMap { $0 } + proactive.queue + proactive.briefQueue).contains { $0.id == id }, "The proactive policy held the notice back here.")
        await proactive.perform("undo", on: id)
        let left = await (store.facts().count, core.lessons.facts().count)
        XCTAssertEqual(left.0, 0)
        XCTAssertEqual(left.1, 0)
        XCTAssertTrue(memory.declined.contains("the user's sister mia is visiting."))
    }

    func testASpentBudgetMovesNoMarkAndAnOfflineModelCountsNoFailure() async throws {
        let store = try XCTUnwrap(core.toolSystem.memory)
        try await say("I just moved into a new flat downtown")
        let broke = suggester(admit: { () async throws(SideJobRefusal) -> LocalBackend in throw .budgetSpent })
        await broke.reflect()
        XCTAssertEqual(passes, 0)
        let unread = await store.reflectMark()
        XCTAssertNil(unread)

        let offline = suggester(propose: { _ in throw NetworkOffline() })
        for _ in 0..<3 {
            await offline.reflect()
            advance(minutes: 21)
        }
        XCTAssertEqual(passes, 3)
        let mark = await store.reflectMark()
        XCTAssertNil(mark, "three offline failures would skip the window if they counted")
    }
}
