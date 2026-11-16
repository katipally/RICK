import Foundation
import RChat
import RStore
import Testing

private let undo = WidgetAction(tool: "level", args: ["level": 20])

private func card(_ text: String, undo: WidgetAction? = nil) throws -> WidgetCard {
    let tree = try WidgetTree.notice(text, undo: undo)
    return WidgetCard(id: "w1", tree: tree, fallback: text)
}

@Test func aToolsCardAndItsStepSurviveReloadAndTheCardCanBeReplacedInPlace() async throws {
    let sessions = SessionManager(database: try RickDatabase.inMemory())
    let turn = try await sessions.beginUserTurn()
    try await sessions.append(role: .user, content: [.text("Set the level to 30")], status: .complete)
    let step = ToolStep(name: "level", argument: "set 30", status: .done, result: "Level set to 30.", call: .init(name: "level", arguments: #"{"level":30}"#, result: "Level set to 30."))
    let first = try card("Level 30", undo: undo)
    let id = try await sessions.append(role: .assistant, content: [.tool(step), .widget(first), .text("Done.")], status: .complete)

    let stored = try #require(await sessions.messages(inSegment: turn.segmentID).last)
    #expect(stored.content == [.tool(step), .widget(first), .text("Done.")])
    #expect(stored.reply.parts.contains(.widget(first)))

    var reply = stored.reply
    let next = try card("Level 20")
    reply.apply(.widgetUpdate(id: "w1", patch: WidgetPatch(target: nil, node: next.tree.root), fallback: next.fallback))
    try await sessions.updateStatus(messageID: id, status: .complete, content: reply.blocks)
    let after = try #require(await sessions.messages(inSegment: turn.segmentID).last)
    let kept = after.content.compactMap { if case .widget(let card) = $0 { card } else { nil } }
    #expect(kept.count == 1 && kept[0].tree == next.tree && kept[0].fallback == "Level 20" && !kept[0].tree.nodes.contains { $0.run != nil })
}

@Test func theModelSeesAnActionStepAndItsWordsButNotTheCard() async throws {
    let step = ToolStep(name: "level", argument: "level level=20", status: .done, result: "Level set to 20.", call: .init(name: "level", arguments: #"{"level":20}"#, result: "Level set to 20."))
    let note = transcriptMessage(role: .assistant, content: [.tool(step), .text("Level set to 20.")], status: .complete)
    #expect(note?.content.contains { if case .tool(let kept) = $0 { kept.call?.name == "level" } else { false } } == true)
    #expect(note?.plainText == "Level set to 20.")
    let cardOnly = transcriptMessage(role: .assistant, content: [.widget(try card("Level 20"))], status: .complete)
    #expect(cardOnly == nil, "a card alone is for the person; the tool's own result is what the model reads")
}

@Test func anUndoneCardMarksTheReplyAndTheMarkSurvivesReloadWhileTheModelsWordsAreLeftAlone() async throws {
    let sessions = SessionManager(database: try RickDatabase.inMemory())
    let turn = try await sessions.beginUserTurn()
    try await sessions.append(role: .user, content: [.text("Remind me to stretch")], status: .complete)
    let said = "Your reminder to stretch is set for 1:09 PM."
    let first = try card("Reminder set: Stretch", undo: undo)
    let id = try await sessions.append(role: .assistant, content: [.text(said), .widget(first)], status: .complete)

    var reply = try #require(await sessions.messages(inSegment: turn.segmentID).last).reply
    #expect(reply.reverted.isEmpty)
    let after = try card("Cancelled: Stretch")
    reply.apply(.widgetUpdate(id: "w1", patch: WidgetPatch(target: nil, node: after.tree.root), fallback: after.fallback))
    let marked = reply.markReverted(card: "w1", first.fallback), missing = reply.markReverted(card: "missing", "x")
    #expect(marked && !missing)
    try await sessions.updateStatus(messageID: id, status: .complete, content: reply.blocks)

    let stored = try #require(await sessions.messages(inSegment: turn.segmentID).last)
    #expect(stored.reply.reverted == ["Reminder set: Stretch"])
    #expect(stored.reply.text == said, "the model's own text is not edited")
    #expect(stored.reply.parts.contains { if case .widget(let card) = $0 { card.fallback == "Cancelled: Stretch" && card.tree == after.tree } else { false } })

    let seen = try #require(await sessions.modelTranscript(from: [stored]).first).plainText
    #expect(seen.hasPrefix(said) && seen.contains("the user tapped Undo") && seen.contains("no longer holds: Reminder set: Stretch"))
}

@Test func aCardSavedBeforeUndoWasRememberedStillLoadsAndReadsAsStanding() throws {
    let old = #"{"id":"w1","tree":{"type":"text","text":"Hi"},"fallback":"Hi"}"#
    let card = try JSONDecoder().decode(WidgetCard.self, from: Data(old.utf8))
    #expect(card.reverted == nil && card.undoneNote == nil)
    #expect(try String(decoding: JSONEncoder().encode(card), as: UTF8.self).contains("reverted") == false, "a card that stands is saved as it always was")
    let blocks = try JSONDecoder().decode([ContentBlock].self, from: JSONEncoder().encode([ContentBlock.text("Done."), .widget(card)]))
    #expect(Reply(blocks: blocks, end: .complete).reverted.isEmpty)
    #expect(transcriptMessage(role: .assistant, content: [.widget(card)], status: .complete) == nil)
}
