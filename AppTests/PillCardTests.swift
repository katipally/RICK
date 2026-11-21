@testable import Rick
import RChat
import RHome
import RStore
import RTools
import SwiftUI
import XCTest

@MainActor
final class PillCardTests: XCTestCase {
    private let undo = WidgetAction(tool: "level", args: ["level": 20])

    private func reply(_ parts: [ContentBlock]) -> Reply { Reply(blocks: parts, end: .complete) }
    private func card(_ id: String = "w1", json: String) throws -> ContentBlock { .widget(WidgetCard(id: id, tree: try WidgetTree(json: json), fallback: "")) }
    private func state(_ blocks: [ContentBlock], width: CGFloat = 504) -> PillState? { PillReply.state(for: reply(blocks), maxWidth: width) }

    private var small: String { #"{"type":"callout","tone":"success","text":"Level 30","children":[{"type":"button","text":"Undo","action":"undo","run":{"tool":"level","args":{"level":20}}}]}"# }
    private var big: String { #"{"type":"table","columns":["a"],"rows":[["1"],["2"],["3"],["4"],["5"],["6"],["7"],["8"],["9"],["10"]]}"# }

    func testASmallCardIsShownInThePillAndABigOneBecomesTheOpenChatChip() throws {
        XCTAssertEqual(state([try card(json: small)]), .card("w1"))
        XCTAssertEqual(state([try card(json: big)]), .cardReady)
        XCTAssertEqual(state([try card(json: #"{"type":"html","html":"<p>x</p>"}"#)]), .cardReady, "a kind that cannot be small is not")
        XCTAssertEqual(state([try card(json: #"{"type":"text","text":"\#(String(repeating: "word ", count: 120))"}"#)]), .cardReady, "size comes from the content, not the kind")
    }

    func testTheWordsAroundACardAndAnyOtherPartDecideWhetherItStillFitsThePill() throws {
        let small = try card(json: small)
        XCTAssertEqual(state([.text("Done."), small]), .card("w1"))
        XCTAssertEqual(state([.text(String(repeating: "word ", count: 80)), small]), .cardReady)
        XCTAssertEqual(state([.text("One."), .text("Two."), small]), .cardReady)
        XCTAssertEqual(state([small, try card("w2", json: self.small)]), .cardReady, "two cards do not both fit")
        XCTAssertEqual(state([small, .image(ImageSource(mediaType: "image/png", base64Data: ""))]), .cardReady)
        XCTAssertEqual(state([.text("Opened Safari.")]), .reply("Opened Safari."), "a reply with no card is as it was")
        XCTAssertNil(state([]))
    }

    func testACardPillIsACardThatFloatsAndIsActedOnNotSpokenOverOrOpened() {
        XCTAssertTrue(PillState.card("w1").isCard && PillState.card("w1").floatsWhenClosed && PillState.card("w1").isAnswer)
        XCTAssertNil(PillState.card("w1").spoken(), "the card's own accessibility label speaks")
        XCTAssertEqual(PillState.card("w1").contentIdentity, "card(\"w1\")")
        XCTAssertFalse(PillState.cardReady.isCard)
        XCTAssertTrue(PillState.cardReady.isChip && PillState.replyReady.isChip && !PillState.card("w1").isChip)
        XCTAssertEqual(PillState.cardReady.spoken(), "Open chat")
    }

    func testACardPillSpansTheComposerAndNeverGrowsPastTheRoomItHas() {
        let tall = PillFit.size(.card("w1"), ideal: CGSize(width: 90, height: 900), fieldHeight: 0, maxWidth: 504, maxHeight: 300)
        XCTAssertEqual(tall, CGSize(width: 504, height: 300))
        let short = PillFit.size(.card("w1"), ideal: CGSize(width: 90, height: 80), fieldHeight: 0, maxWidth: 504, maxHeight: 300)
        XCTAssertEqual(short, CGSize(width: 504, height: 80))
        let none = PillFit.size(.card("w1"), ideal: .zero, fieldHeight: 0, maxWidth: 0, maxHeight: 0)
        XCTAssertEqual(none, CGSize(width: PillFit.lineHeight, height: PillFit.lineHeight), "no room still leaves a line")
    }

    func testACardStaysLongerThanAChipAndASpokenChipGoesAtOnceButACardStays() {
        XCTAssertEqual(ClosedPill.dwell(.card("w1")), ClosedPill.cardSeconds)
        XCTAssertEqual(ClosedPill.dwell(.cardReady), ClosedPill.readySeconds)
        XCTAssertGreaterThan(ClosedPill.cardSeconds, ClosedPill.readySeconds)
        let spokenChip = ClosedPill(userActive: { false })
        spokenChip.follow(.replying, finishedCleanly: false)
        spokenChip.follow(.speaking, finishedCleanly: false)
        spokenChip.follow(nil, finishedCleanly: true, answer: .cardReady)
        XCTAssertNil(spokenChip.target, "a big card that was spoken about waits in the chat")
        let spokenCard = ClosedPill(userActive: { false })
        spokenCard.follow(.replying, finishedCleanly: false)
        spokenCard.follow(.speaking, finishedCleanly: false)
        spokenCard.follow(nil, finishedCleanly: true, answer: .card("w1"))
        XCTAssertEqual(spokenCard.target, .card("w1"), "a small card stays to be tapped")
    }

    func testATapTurnsTheCardIntoItsResultWithAnUndoOrKeepsItWhenNothingWasMadeOfIt() throws {
        let original = WidgetCard(id: "w1", tree: try WidgetTree(json: small), fallback: "")
        let run = WidgetCard.Run(key: "undo", action: WidgetAction(tool: "level", args: ["level": 40]), undo: undo, label: "Set 40")
        let done = ToolStep(name: "level", status: .done, result: "Level set to 40.")
        let withUndo = try XCTUnwrap(ChatStore.replacement(for: original, after: .init(step: done), run))
        XCTAssertEqual(withUndo.id, "w1")
        XCTAssertEqual(withUndo.tree.root.text, "Level set to 40.")
        XCTAssertEqual(withUndo.tree.nodes.first { $0.action == "undo" }?.run, undo)
        let made = WidgetCard(id: "wx", tree: try WidgetTree.notice("Level 40"), fallback: "Level 40.")
        let tools = try XCTUnwrap(ChatStore.replacement(for: original, after: .init(step: done, card: made), run))
        XCTAssertEqual(tools.id, "w1", "the tool's own card replaces the tapped one in place")
        XCTAssertEqual(tools.fallback, "Level 40.")
        XCTAssertNil(ChatStore.replacement(for: original, after: .init(step: ToolStep(name: "level", status: .denied, result: "Declined.")), run))
        XCTAssertNil(ChatStore.replacement(for: original, after: .init(step: done), WidgetCard.Run(key: "go", action: undo, undo: nil, label: "Go")), "no undo and no card of its own leaves the card as it is")
    }

    func testATapRunsInTheChatAndTheCardThereIsReplacedInPlaceWhileAReadNeedsNoQuestion() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-card-test-\(UUID().uuidString)")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rick-card-folder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: folder) }
        let home = RickHome(root: root)
        try home.prepare()
        let database = try RickDatabase.inMemory()
        let chat = ChatStore(core: RickCore(database: database, home: home), sessions: SessionManager(database: database))
        let list = #"{"type":"callout","text":"Folder","children":[{"type":"button","text":"List","action":"list","run":{"tool":"files","args":{"action":"list","path":"\#(folder.path)"}},"undo":{"tool":"level","args":{"level":20}}}]}"#
        let card = WidgetCard(id: "w1", tree: try WidgetTree(json: list), fallback: "")
        chat.messages = [DisplayMessage(id: "m1", role: .assistant, reply: Reply(blocks: [.widget(card)], end: .complete))]
        let run = try XCTUnwrap(card.run("list"))
        let step = await chat.runCard(card, run)
        XCTAssertEqual(step.status, .done, step.result)
        XCTAssertTrue(chat.core.approvals.current == nil, "a read asks nobody")
        XCTAssertNotEqual(chat.card("w1")?.tree, card.tree)
        XCTAssertEqual(chat.card("w1")?.tree.nodes.first { $0.action == "undo" }?.run, undo)
        XCTAssertNil(chat.card("missing"))
    }

    func testATapOnUndoLeavesAResultWithNoUndoSoItCannotRunTwice() throws {
        let original = WidgetCard(id: "w1", tree: try WidgetTree(json: small), fallback: "")
        let tap = WidgetCard.Run(key: "undo", action: WidgetAction(tool: "level", args: ["level": 20]), label: "Undo")
        let next = try XCTUnwrap(ChatStore.replacement(for: original, after: .init(step: ToolStep(name: "level", status: .done, result: "Undone.")), tap))
        XCTAssertEqual(next.tree.root.text, "Undone.")
        XCTAssertNil(next.tree.nodes.first { $0.action == "undo" })
        XCTAssertEqual(next.tree.root.tone, .neutral, "a reversed change is a status, no longer the green success the card first showed")
        XCTAssertTrue(next.fallback.hasPrefix("Undone"))
        let change = WidgetCard.Run(key: "undo", action: undo, undo: WidgetAction(tool: "level", args: ["level": 40]), label: "Set 40")
        XCTAssertEqual(try XCTUnwrap(ChatStore.replacement(for: original, after: .init(step: ToolStep(name: "level", status: .done, result: "Level 40.")), change)).tree.root.tone, .neutral)
        let applied = WidgetCard.Run(key: "set", action: undo, undo: undo, label: "Set 20")
        XCTAssertEqual(try XCTUnwrap(ChatStore.replacement(for: original, after: .init(step: ToolStep(name: "level", status: .done, result: "Level 20.")), applied)).tree.root.tone, .success)
    }

    func testAnExpiredButtonAndASecondTapOnTheSameCardRunNothing() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-card-test-\(UUID().uuidString)")
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rick-card-folder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: folder) }
        let home = RickHome(root: root)
        try home.prepare()
        let database = try RickDatabase.inMemory()
        let chat = ChatStore(core: RickCore(database: database, home: home), sessions: SessionManager(database: database))
        let list = #"{"type":"callout","text":"Folder","children":[{"type":"button","text":"List","action":"list","run":{"tool":"files","args":{"action":"list","path":"\#(folder.path)"}}}]}"#
        let card = WidgetCard(id: "w1", tree: try WidgetTree(json: list), fallback: "")
        chat.messages = [DisplayMessage(id: "m1", role: .assistant, reply: Reply(blocks: [.widget(card)], end: .complete))]
        var run = try XCTUnwrap(card.run("list"))
        run.expiry = .now.addingTimeInterval(-1)
        let late = await chat.runCard(card, run)
        XCTAssertEqual(late.status, .failed)
        XCTAssertNil(late.call, "the tool was never called")
        run.expiry = nil
        let ready = run
        async let first = chat.runCard(card, ready)
        async let second = chat.runCard(card, ready)
        let steps = await [first, second]
        XCTAssertEqual(steps.filter { $0.status == .done }.count, 1, steps.map(\.result).joined(separator: " | "))
        XCTAssertEqual(steps.filter { $0.status == .failed }.count, 1)
        let again = await chat.runCard(card, ready)
        XCTAssertEqual(again.status, .done, "a finished tap frees the card for the next one")
    }

    func testACardActionNoteIsNotAReplyToRetryOrAnswer() {
        let step = ToolStep(id: ToolStep.cardActionPrefix + "1", name: "level", status: .done, result: "ok")
        let note = DisplayMessage(id: "n", role: .assistant, reply: Reply(blocks: [.tool(step), .text("Undo: ok")], end: .complete))
        let answer = DisplayMessage(id: "a", role: .assistant, reply: Reply(blocks: [.tool(ToolStep(name: "level", status: .done, result: "ok")), .text("Done")], end: .complete))
        let bare = DisplayMessage(id: "b", role: .assistant, reply: Reply(blocks: [.tool(step)], end: .complete))
        XCTAssertTrue(note.isNote)
        XCTAssertTrue(bare.isNote, "a finished tap leaves only its step, which the card already explains")
        XCTAssertFalse(answer.isNote)
    }

    private func makeChat() throws -> (ChatStore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-card-test-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        let database = try RickDatabase.inMemory()
        return (ChatStore(core: RickCore(database: database, home: home), sessions: SessionManager(database: database)), root)
    }

    func testAnUndoMarksTheReplyAsUndoneAndTheMarkSurvivesAReloadAndReachesTheModel() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("rick-card-folder-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: folder) }
        let said = "Your reminder to stretch is set for 1:09 PM."
        let json = #"{"type":"callout","text":"Reminder set: Stretch","children":[{"type":"button","text":"Undo","action":"undo","run":{"tool":"files","args":{"action":"list","path":"\#(folder.path)"}}}]}"#
        let card = WidgetCard(id: "w1", tree: try WidgetTree(json: json), fallback: "Reminder set: Stretch\nin 30 minutes")
        let segment = try await chat.sessions.beginUserTurn().segmentID
        try await chat.sessions.append(role: .user, content: [.text("remind me in 30 minutes to stretch")], status: .complete)
        try await chat.sessions.append(role: .assistant, content: [.text(said), .widget(card)], status: .complete)
        chat.activeSegmentID = segment
        chat.messages = DisplayMessage.rows(from: await chat.sessions.messages(inSegment: segment))
        XCTAssertTrue(chat.messages.last?.reply.reverted.isEmpty == true)

        let step = await chat.runCard(card, try XCTUnwrap(card.run("undo")))
        XCTAssertEqual(step.status, .done, step.result)
        let shown = try XCTUnwrap(chat.messages.first { $0.reply.parts.count == 2 })
        XCTAssertEqual(shown.reply.reverted, ["Reminder set: Stretch\nin 30 minutes"])
        XCTAssertEqual(shown.text, said, "the model's words are not edited")
        XCTAssertNil(chat.card("w1")?.tree.nodes.first { $0.action == "undo" })

        let stored = await chat.sessions.messages(inSegment: segment)
        let reloaded = DisplayMessage.rows(from: stored)
        XCTAssertEqual(reloaded.first { $0.id == shown.id }?.reply.reverted, shown.reply.reverted, "the mark is in the saved chat")
        let model = await chat.sessions.modelTranscript(from: stored).map(\.plainText).joined(separator: "\n")
        XCTAssertTrue(model.contains(said) && model.contains("no longer holds: Reminder set: Stretch"), model)
    }

    func testACardControlReadsTheSettingNowBecauseTheChatHandsItsSourcesTheLiveSettings() async throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = WidgetSource(.setting, target: "spoken_progress")
        XCTAssertTrue(chat.core.settingsFile.value.spokenProgress)
        let on = await chat.core.cardSources.read(source)
        XCTAssertEqual(on?.value, 1)
        try chat.core.settingsFile.update { $0.spokenProgress = false }
        let off = await chat.core.cardSources.read(source)
        XCTAssertEqual(off?.value, 0)
    }
}
