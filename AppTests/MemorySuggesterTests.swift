@testable import Rick
import Foundation
import os
import RChat
import RCore
import RHome
import RStore
import XCTest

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

    /// `reply` stands in for the model's text answer, in `LearnerProtocol`'s lines. No on-device stand-in, so a failure is the selected model's alone.
    private func suggester(refusal: SideJobRefusal? = nil, reply: @escaping @Sendable (String) async throws -> String = { _ in "NONE" }) -> MemorySuggester {
        let model = LearnerModel(name: "test", window: 32_000, remote: false) { [calls] _, prompt in
            calls.withLock { $0 += 1 }
            return try await reply(prompt)
        }
        return MemorySuggester(core: core, settle: .zero, now: { [clock] in clock.withLock { $0 } }, ask: { () async throws(SideJobRefusal) -> LearnerModel in
            if let refusal { throw refusal }
            return model
        }, askOnDevice: nil)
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
        let memory = suggester(reply: { [id = flat.id] _ in
            _ = try await store.revise(id: id, text: "The user lives in a flat with a green door.")
            return "ARCHIVE | \(id) | 1 | \"My flat door is blue now\" | superseded\nADD | fact | 1 | \"my bike is named Comet\" | The user has a bike named Comet."
        })
        await memory.reflect()
        let kept = await store.fact(id: flat.id)
        XCTAssertEqual(kept?.text, "The user lives in a flat with a green door.")
        let bike = await store.facts().first { $0.text == "The user has a bike named Comet." }
        XCTAssertEqual(bike?.status, .learned, "a pass writes only learned facts, which wait for a pin or a Yes to be always in mind")
    }

    func testAnUpdateKeepsTheOldFactsWordsAndNeedsOnlyTheNewOnesFromTheQuote() async throws {
        let store = try XCTUnwrap(core.toolSystem.memory)
        let dog = try await store.remember("The user's dog Max is 4 years old.", source: "Max is 4", origin: "chat", status: .tentative)
        try await say("Max turned 5 today")
        let memory = suggester(reply: { [id = dog.id] _ in "UPDATE | \(id) | 1 | \"Max turned 5 today\" | The user's dog Max is 5 years old." })
        await memory.reflect()
        let texts = await store.facts().map(\.text)
        XCTAssertEqual(texts, ["The user's dog Max is 5 years old."])
    }

    func testNeitherAProviderFailureNorAnAnswerThatCannotBeReadMovesTheMark() async throws {
        let store = try XCTUnwrap(core.toolSystem.memory)
        try await say("I just moved into a new flat downtown")
        let locked = suggester(reply: { _ in throw HTTPFailure(status: 401) })
        for _ in 0..<3 {
            await locked.reflect()
            advance(minutes: 21)
        }
        let afterAuth = await store.reflectMark()
        XCTAssertNil(afterAuth, "an expired key is the provider's fault, not the window's")

        let garbled = suggester(reply: { _ in "Sure! Here is what I found about the flat." })
        let before = passes
        await garbled.reflect()
        XCTAssertEqual(passes - before, 2, "one repair retry")
        let afterBad = await store.reflectMark()
        XCTAssertNil(afterBad, "a failure never skips a message")
        let state = await garbled.learner?.state
        guard case .paused = state else { return XCTFail("an answer that cannot be read pauses learning, got \(String(describing: state))") }
    }

    func testArchivingAConfirmedFactAndUpdatingAHandWrittenOneAreOnlyOffered() async throws {
        let store = try XCTUnwrap(core.toolSystem.memory)
        let job = try await store.remember("The user works at the bakery on Elm.", source: "I work at the bakery on Elm", origin: "chat", status: .confirmed)
        let van = try await store.remember("The user drives a grey van.", source: "I drive a grey van")
        try await say("I no longer work at the bakery on Elm, and I drive a green van now")
        let memory = suggester(reply: { [job = job.id, van = van.id] _ in
            "ARCHIVE | \(job) | 1 | \"I no longer work at the bakery on Elm\" | superseded\nUPDATE | \(van) | 1 | \"I drive a green van now\" | The user drives a green van."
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

    func testAnUpdateToAConfirmedFactIsOfferedAndAYesKeepsItConfirmedByThePerson() async throws {
        let store = try XCTUnwrap(core.toolSystem.memory)
        let dog = try await store.remember("The user's dog Max is 4 years old.", source: "Max is 4", origin: "chat", status: .confirmed)
        try await say("Max turned 5 today")
        let memory = suggester(reply: { [id = dog.id] _ in "UPDATE | \(id) | 1 | \"Max turned 5 today\" | The user's dog Max is 5 years old." })
        await memory.reflect()
        let untouched = await store.fact(id: dog.id)
        XCTAssertEqual(untouched?.text, dog.text, "a pass never rewrites a confirmed fact on its own")
        let offer = try XCTUnwrap(memory.suggestions.first)
        XCTAssertEqual(offer.replacing, dog.id)
        XCTAssertEqual(offer.status, .confirmed)

        memory.accept(offer)
        var updated: MemoryFact?
        for _ in 0..<500 where updated == nil {
            updated = await store.facts().first { $0.text == "The user's dog Max is 5 years old." }
            if updated == nil { try await Task.sleep(for: .milliseconds(10)) }
        }
        let saved = try XCTUnwrap(updated)
        XCTAssertEqual(saved.status, .confirmed)
        XCTAssertEqual(saved.writer?.path, .tool, "the Yes records the person as the one who confirmed it")
        let replaced = await store.fact(id: dog.id)
        XCTAssertNil(replaced)
    }

    func testMergingTwoTentativeFactsArchivesTheSecondAsMergedByTheNewOne() async throws {
        let store = try XCTUnwrap(core.toolSystem.memory)
        let first = try await store.remember("The user has a dog named Rex.", source: "my dog is Rex", origin: "chat", status: .tentative)
        let second = try await store.remember("The user owns a dog called Rex.", source: "I own a dog called Rex", origin: "chat", status: .tentative)
        try await say("Rex my dog loves the beach")
        let memory = suggester(reply: { [a = first.id, b = second.id] _ in "MERGE | \(a) | \(b) | The user has a dog named Rex." })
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
        let memory = suggester(reply: { [id = old.id] _ in
            "LESSON | 1 | \"use my Home calendar for family events\" | Use the Home calendar for family events. | \"added the picnic to your Work calendar\" | replaces=\(id)"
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
        let memory = suggester(reply: { _ in
            """
            - ADD | fact | 1 | "my sister Mia is visiting" | The user's sister Mia is visiting.
            - LESSON | 1 | "use my Home calendar for family events" | Use the Home calendar for family events. | "added the picnic to your Work calendar"
            """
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
        let broke = suggester(refusal: .budgetSpent)
        await broke.reflect()
        XCTAssertEqual(passes, 0)
        let unread = await store.reflectMark()
        XCTAssertNil(unread)

        let offline = suggester(reply: { _ in throw NetworkOffline() })
        for _ in 0..<3 {
            await offline.reflect()
            advance(minutes: 21)
        }
        XCTAssertEqual(passes, 3)
        let mark = await store.reflectMark()
        XCTAssertNil(mark, "an offline model never moves the mark")
    }
}
