@testable import Rick
import FoundationModels
import RChat
import RHome
import RStore
import RTools
import XCTest

@MainActor
final class SlashCommandTests: XCTestCase {
    private func parse(_ text: String) -> String? { SlashTrigger.parse([.text(text)])?.query }

    func testASlashOnlyOpensTheListWhenTheWholeDraftIsTheCommandWord() {
        XCTAssertEqual(parse("/"), "")
        XCTAssertEqual(parse("/rou"), "rou")
        XCTAssertNil(parse("hello /routine"), "not at the start")
        XCTAssertNil(parse(" /routine"), "a leading space is text")
        XCTAssertNil(parse("/routine every day"), "a space ends the word, so what follows is a message")
        XCTAssertNil(parse("//routine"), "a doubled slash is a literal slash")
        XCTAssertNil(parse("/Users/me/notes.txt"), "a path is not a command")
        XCTAssertNil(parse("/tmp2"), "digits are not part of a command word")
        XCTAssertNil(parse("and/or"))
        XCTAssertNil(SlashTrigger.parse([]))
        XCTAssertNil(SlashTrigger.parse([.text("/"), .mention(Mention(kind: .skill, name: "x", text: "$x"))]), "a chip makes it a message")
        XCTAssertEqual(SlashTrigger.parse([.text("/ro"), .text("u")])?.query, "rou", "split runs read as one")
    }

    func testALongRunAfterASlashIsPlainTextAndCostsNothingToCheck() {
        XCTAssertNil(parse("/" + String(repeating: "a", count: SlashTrigger.longest + 1)))
        XCTAssertEqual(parse("/" + String(repeating: "a", count: SlashTrigger.longest))?.count, SlashTrigger.longest)
        XCTAssertNil(parse("/" + String(repeating: "word ", count: 20_000)))
    }

    func testTheListMatchesCommandsWithTheSharedPickerRowsAndANameThatMatchesNothingShowsNone() throws {
        XCTAssertEqual(Set(SlashCommand.rows(for: "").map(\.item.title)), ["/routine", "/reply", "/proofread", "/explain"])
        XCTAssertEqual(SlashCommand.rows(for: "rep").map(\.item.title), ["/reply"])
        XCTAssertEqual(SlashCommand.rows(for: "expl").map(\.item.title), ["/explain"])
        XCTAssertEqual(SlashCommand.command(for: try XCTUnwrap(SlashCommand.rows(for: "expl").first)), .explain)
        XCTAssertEqual(SlashCommand.command(for: try XCTUnwrap(SlashCommand.rows(for: "proof").first)), .proofread)
        let row = try XCTUnwrap(SlashCommand.rows(for: "rou").first)
        XCTAssertEqual(row.item.group, .commands)
        XCTAssertEqual(SlashCommand.command(for: row), .routine)
        XCTAssertTrue(SlashCommand.rows(for: "zzz").isEmpty)
        XCTAssertNil(MentionItem.Group.commands.mentionKind, "a command never becomes a chip")
        XCTAssertTrue(SlashTrigger(query: "rou").isSameToken(as: SlashTrigger(query: "ro")))
        XCTAssertFalse(SlashTrigger(query: "x").isSameToken(as: SlashTrigger(query: "ro")))
    }

    func testTheFormBecomesTheScheduleAddCallTheToolReads() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        var form = RoutineSlashForm(what: "  Call the vet  ", when: calendar.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 15, minute: 30))!)
        XCTAssertEqual(form.line, "/routine Call the vet")
        var action = form.action(calendar: calendar)
        XCTAssertEqual(action, WidgetAction(tool: "schedule", args: ["action": "add", "does": "remind", "title": "Call the vet", "when": "2026-11-20T15:30"]))
        form.runs = true
        form.repeats = true
        form.pattern = .weekdays
        form.what = "Brief me on my calendar\nand the weather"
        action = form.action(calendar: calendar)
        let args = try ScheduleArguments(GeneratedContent(json: action.json))
        XCTAssertEqual(args.action, .add)
        XCTAssertEqual(args.does, .run)
        XCTAssertEqual(args.repeats, .weekdays)
        XCTAssertEqual(args.title, "Brief me on my calendar")
        XCTAssertEqual(args.note, "Brief me on my calendar\nand the weather")
        XCTAssertEqual(args.when, "2026-11-20T15:30")
        XCTAssertFalse(RoutineSlashForm().canCreate)
        XCTAssertFalse(RoutineSlashForm(what: " \n ").canCreate)
    }

    func testAVeryLongWhatIsClippedToTheNameAndKeptWholeInTheNote() {
        let long = String(repeating: "word ", count: 400)
        let remind = RoutineSlashForm(what: long).action().args
        XCTAssertEqual(remind["title"], .text(String(long.trimmingCharacters(in: .whitespaces).prefix(RoutineStore.maxTitle))))
        XCTAssertEqual(remind["note"], .text(String(long.trimmingCharacters(in: .whitespaces).prefix(RoutineStore.maxWhy))))
        let run = RoutineSlashForm(what: long, runs: true).action().args
        XCTAssertEqual(run["title"], .text(String(long.trimmingCharacters(in: .whitespaces).prefix(RoutineStore.maxName))))
        XCTAssertEqual(run["note"], .text(long.trimmingCharacters(in: .whitespaces)))
    }

    private func store() throws -> (ChatStore, cleanUp: () -> Void) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-slash-test-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        let database = try RickDatabase.inMemory()
        return (ChatStore(core: RickCore(database: database, home: home), sessions: SessionManager(database: database)), { try? FileManager.default.removeItem(at: root) })
    }

    /// Answers the next question the person would see, and waits for the queue to move on so the next one is not mistaken for this.
    private func answerNext(_ chat: ChatStore, _ decision: ApprovalDecision) async throws -> String? {
        for _ in 0..<500 where chat.core.approvals.current == nil || !chat.core.approvals.isArmed { try await Task.sleep(for: .milliseconds(10)) }
        let tool = chat.core.approvals.current?.request.tool
        chat.core.approvals.decide(decision)
        for _ in 0..<500 where chat.core.approvals.current != nil { try await Task.sleep(for: .milliseconds(10)) }
        return tool
    }

    func testACardTapCanReachSchedule() async throws {
        let (chat, cleanUp) = try store()
        defer { cleanUp() }
        let result = await chat.core.cardActions.run(WidgetAction(tool: "schedule", args: ["action": "list"]), origin: .cardTap)
        XCTAssertEqual(result.step.status, .done, result.step.result)
        XCTAssertEqual(result.step.call?.result, "Nothing is scheduled.")
    }

    func testCreatingFromTheFormRunsScheduleThroughTheGateWithNoModelAndLeavesACompactCardInTheChat() async throws {
        let (chat, cleanUp) = try store()
        defer { cleanUp() }
        var form = RoutineSlashForm(what: "Call the vet", when: Date.now.addingTimeInterval(86_400))
        form.repeats = true
        let created = await chat.runDirect(form.action(), line: form.line)
        XCTAssertTrue(created, chat.errorText ?? "")
        XCTAssertNil(chat.core.approvals.current, "a reminder the person made with their own form asks nobody")
        XCTAssertEqual(chat.messages.map(\.role), [.user, .assistant])
        let reply = try XCTUnwrap(chat.messages.last?.reply)
        guard case .widget(let card)? = reply.parts.last else { return XCTFail("no card") }
        XCTAssertEqual(card.tree.root.text, "Reminder set: Call the vet")
        XCTAssertEqual(PillReply.state(for: reply, maxWidth: 504), .card(card.id), "the routine card is small enough for the pill")
        XCTAssertNotNil(card.run("undo"))
        let tapped = try XCTUnwrap(card.run("repeats", value: "once"))
        let step = await chat.runCard(card, tapped)
        XCTAssertEqual(step.status, .done, step.result)
        XCTAssertNil(chat.core.approvals.current, "a tap on the card is the person's own change to a reminder")
        XCTAssertEqual(chat.card(card.id)?.tree.root.text, "Updated: Call the vet", "the card in the chat is replaced in place")
        XCTAssertEqual(chat.messages.last?.reply.parts.count, 1, "the tap leaves its step for the model and no raw line for the person")
        let undone = await chat.runCard(card, try XCTUnwrap(card.run("undo")))
        XCTAssertEqual(undone.status, .done, undone.result)
        XCTAssertNil(chat.core.approvals.current)
    }

    func testAPromptRoutineFromTheFormStillAsks() async throws {
        let (chat, cleanUp) = try store()
        defer { cleanUp() }
        let form = RoutineSlashForm(what: "Summarize my inbox", when: Date.now.addingTimeInterval(86_400), runs: true)
        let creating = Task { await chat.runDirect(form.action(), line: form.line) }
        let asked = try await answerNext(chat, .allowOnce)
        XCTAssertEqual(asked, "schedule", "a routine runs a prompt later, so the tap on its form shows the whole card")
        let created = await creating.value
        XCTAssertTrue(created, chat.errorText ?? "")
    }

    func testAnActionFromTheGreetingLandsInTheMainThreadOnceNotTwice() async throws {
        let (chat, cleanUp) = try store()
        defer { cleanUp() }
        let main = try await chat.sessions.beginUserTurn().segmentID
        XCTAssertTrue(chat.messages.isEmpty)
        let created = await chat.runDirect(RoutineSlashForm(what: "Call the vet", when: Date.now.addingTimeInterval(86_400)).action(), line: "/routine Call the vet")
        XCTAssertTrue(created, chat.errorText ?? "")
        XCTAssertEqual(chat.activeSegmentID, main)
        XCTAssertEqual(chat.messages.map(\.role), [.user, .assistant])
        let stored = await chat.sessions.messages(inSegment: main)
        XCTAssertEqual(stored.count, 2)
    }

    func testADeclinedFormChangesNothingAndLeavesTheChatAlone() async throws {
        let (chat, cleanUp) = try store()
        defer { cleanUp() }
        let creating = Task { await chat.runDirect(RoutineSlashForm(what: "x", when: Date.now.addingTimeInterval(3_600), runs: true).action(), line: "/routine x") }
        _ = try await answerNext(chat, .deny)
        let created = await creating.value
        XCTAssertFalse(created)
        XCTAssertTrue(chat.messages.isEmpty)
        XCTAssertNotNil(chat.errorText)
    }
    func testAdversarialDraftsNeverOpenTheListAndAnEnormousFormTextIsCutTheSameWayEveryTime() {
        for text in ["/" + String(repeating: "a", count: 100_000), "/" + String(repeating: "\u{0301}", count: 10_000), "/ro\u{0}u", "/\u{202E}routine", "/rou\nrou", "/\u{FF0F}", "/\u{1F600}", "/rou\tx", "/"  + String(repeating: "a", count: 25)] {
            XCTAssertNil(parse(text), String(text.prefix(12)))
        }
        for long in [String(repeating: "x", count: 100_000), "$value", "a\n" + String(repeating: "b", count: 100_000)] {
            for runs in [false, true] {
                let action = RoutineSlashForm(what: long, runs: runs).action()
                guard case .text(let title)? = action.args["title"] else { return XCTFail("no title") }
                XCTAssertLessThanOrEqual(title.count, runs ? RoutineStore.maxName : RoutineStore.maxTitle)
                XCTAssertEqual(action.args["action"], "add")
                XCTAssertEqual(action.tool, "schedule")
                XCTAssertEqual(action, RoutineSlashForm(what: long, runs: runs).action(), "the same words always make the same call")
                if case .text(let note)? = action.args["note"], !runs { XCTAssertLessThanOrEqual(note.count, RoutineStore.maxWhy) }
            }
        }
        XCTAssertFalse(RoutineSlashForm(what: " \n\t ").canCreate)
    }
}
