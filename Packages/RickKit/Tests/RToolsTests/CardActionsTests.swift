import Foundation
import FoundationModels
import Testing
@testable import RChat
@testable import RTools

@Generable private struct LevelArguments: Sendable { var level: Int }

/// A tool that changes a setting and shows the change as a card with an Undo, the way any tool attaches one.
private struct LevelTool: Tool {
    let name = "level"
    let description = "Sets the level."
    let gate: ToolGate
    var fails = false

    func call(arguments a: LevelArguments) async throws -> String {
        try await gate.run(name, "set", "\(a.level)", ask: { Ask("Set the level to \(a.level)", .reversibleWrite) }) {
            if fails { throw ChatError.invalidRequest("Cannot set it.") }
            gate.attach(try .notice("Level \(a.level)", undo: WidgetAction(tool: "level", args: ["level": 20])), fallback: "The level is \(a.level).")
            return "Level set to \(a.level)."
        }
    }
}

@MainActor
struct CardActionsTests {
    private func widgets(_ h: Harness) -> [(id: String, tree: WidgetTree, fallback: String)] {
        h.log.all.compactMap { if case .child(.widget(let id, let tree, let fallback)) = $0 { (id, tree, fallback) } else { nil } }
    }

    private func actions(_ h: Harness, level: Bool = false, fails: Bool = false) -> CardActions {
        let (system, approver) = (h.system, h.approver)
        let gateless = { @Sendable (trace: ToolTrace) -> [any Tool] in
            RickTools.make(system, approver: approver, trace: trace, results: ResultBudget(contextTokens: 16_384))
                + (level ? [LevelTool(gate: ToolGate(approver: approver, trace: trace), fails: fails)] : [])
        }
        return CardActions(tools: gateless)
    }

    @Test func anyToolCanAttachACardThatReachesTheStreamAndTheModelKnowsItIsThere() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let tool = LevelTool(gate: h.gate)
        let reply = try await tool.call(arguments: .init(level: 30))
        #expect(reply.hasPrefix("Level set to 30.") && reply.contains("card with this result is shown"))
        let card = try #require(widgets(h).first)
        #expect(card.tree.root.text == "Level 30" && card.fallback == "The level is 30." && card.id.hasPrefix("w"))
        #expect(card.tree.nodes.contains { $0.run?.tool == "level" && $0.run?.args["level"] == .number(20) })
    }

    @Test func aCallThatFailsOrIsDeclinedShowsNoCard() async throws {
        let h = Harness([.deny])
        defer { h.cleanUp() }
        _ = try await LevelTool(gate: h.gate).call(arguments: .init(level: 30))
        #expect(widgets(h).isEmpty && h.log.statuses == [.denied])
        let broken = Harness()
        defer { broken.cleanUp() }
        _ = try await LevelTool(gate: broken.gate, fails: true).call(arguments: .init(level: 30))
        #expect(widgets(broken).isEmpty && broken.log.statuses == [.failed])
    }

    @Test func aTapRunsTheToolAndReturnsTheStepAndTheCardTheToolAttached() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let result = await actions(h, level: true).run(WidgetAction(tool: "level", args: ["level": 40]), origin: .cardTap)
        #expect(result.step.status == .done && result.step.name == "level" && result.step.argument == "level level=40")
        #expect(result.step.call?.arguments == #"{"level":40}"# && result.step.call?.result.hasPrefix("Level set to 40.") == true)
        #expect(result.card?.tree.root.text == "Level 40" && result.card?.fallback == "The level is 40.")
        #expect(h.presenter.asked.map(\.caller) == ["chat"], "a reversible write is asked about, as a model call is")
    }

    @Test func aTapOnAReadRunsWithNoQuestion() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        try Data("hi".utf8).write(to: h.home.appending(path: "note.txt"))
        let result = await actions(h).run(WidgetAction(tool: "files", args: ["action": "list", "path": "~"]), origin: .cardTap)
        #expect(result.step.status == .done && result.step.call?.result.contains("note.txt") == true && h.presenter.asked.isEmpty && result.card == nil)
    }

    @Test func aTapOnADestructiveToolStillNeedsApprovalAndADenialChangesNothing() async throws {
        let h = Harness([.deny, .allowOnce])
        defer { h.cleanUp() }
        let file = h.home.appending(path: "old.txt")
        try Data("x".utf8).write(to: file)
        let trash = WidgetAction(tool: "files", args: ["action": "trash", "path": "old.txt"])
        let denied = await actions(h).run(trash, origin: .cardTap)
        #expect(denied.step.status == .denied && h.workspace.trashed.isEmpty && h.presenter.asked.count == 1)
        #expect(h.presenter.asked.first?.caller == "chat" && h.presenter.asked.first?.risk != Risk.read)
        let allowed = await actions(h).run(trash, origin: .cardTap)
        #expect(allowed.step.status == .done && h.workspace.trashed == [file] && h.presenter.asked.count == 2)
    }

    @Test func theHardlineAndAskEveryTimeHoldForATap() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        let bomb = await actions(h).run(WidgetAction(tool: "shell", args: ["command": "sudo rm -rf /"]), origin: .cardTap)
        #expect(bomb.step.status == .denied && bomb.step.result.contains("Blocked") && h.presenter.asked.isEmpty && h.process.specs.isEmpty)
    }

    @Test func aTapCannotMakeCardsOrReachAToolThatIsNotThere() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let card = await actions(h).run(WidgetAction(tool: "card", args: ["op": "show"]), origin: .cardTap)
        let missing = await actions(h).run(WidgetAction(tool: "nope"), origin: .cardTap)
        #expect(card.step.status == .failed && missing.step.status == .failed && missing.step.result.contains("no tool named nope"))
        #expect(h.presenter.asked.isEmpty && widgets(h).isEmpty)
    }

    @Test func anArgumentTheToolCannotReadIsAFailureNotACrash() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let result = await actions(h, level: true).run(WidgetAction(tool: "level", args: ["level": "high"]), origin: .cardTap)
        #expect(result.step.status == .failed && !result.step.result.isEmpty)
    }

    @Test func aSecretInAnActionIsRedactedFromTheRecordedStep() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let key = "sk-ant-api03-abcdefghijklmnopqrstuvwxyz0123456789"
        let result = await actions(h).run(WidgetAction(tool: "files", args: ["action": "read", "path": .text(key)]), origin: .cardTap)
        #expect(!result.step.argument.contains(key) && result.step.call?.arguments.contains(key) == false)
    }

    @Test func theRecordedStepRoundTripsThroughHistory() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let result = await actions(h, level: true).run(WidgetAction(tool: "level", args: ["level": 40]), origin: .cardTap)
        let blocks: [ContentBlock] = [.tool(result.step), .widget(try #require(result.card)), .text("Level 40")]
        let back = try JSONDecoder().decode([ContentBlock].self, from: JSONEncoder().encode(blocks))
        #expect(back == blocks)
    }
}

@MainActor
struct CardActionsHardeningTests {
    @Test func anActionWhoseValuesCannotBeEncodedIsRefusedNotRunWithNoArguments() async throws {
        let h = Harness(); defer { h.cleanUp() }
        let (system, approver) = (h.system, h.approver)
        let result = await CardActions(tools: { RickTools.make(system, approver: approver, trace: $0) }).run(WidgetAction(tool: "clipboard", args: ["action": "read", "n": .number(.nan)]), origin: .cardTap)
        #expect(result.step.status == .failed && result.step.result.contains("cannot be sent"))
    }
}
