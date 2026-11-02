import Foundation
import Testing
@testable import RChat
@testable import RTools

@MainActor
struct WidgetToolTests {
    private func tools(_ h: Harness) -> (RenderUITool, UpdateUITool) {
        let board = WidgetBoard(trace: h.trace)
        return (RenderUITool(gate: h.gate, board: board), UpdateUITool(gate: h.gate, board: board))
    }

    private func widgets(_ h: Harness) -> [RickEvent] {
        h.log.all.compactMap { if case .child(let event) = $0, case .widget = event { event } else if case .child(let event) = $0, case .widgetUpdate = event { event } else { nil } }
    }

    private let list = #"{"type":"card","id":"c","text":"Today","children":[{"type":"text","id":"t","text":"Standup"}]}"#

    @Test func renderingShowsACardWithoutAskingAnyone() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let (render, _) = tools(h)
        let reply = try await render.call(arguments: .init(tree: list, summary: "Today's plan."))
        #expect(reply.contains("card w") && h.presenter.asked.isEmpty)
        guard case .widget(let id, let tree, let fallback)? = widgets(h).first else { Issue.record("no card event"); return }
        #expect(reply.contains(id) && tree.root.text == "Today" && fallback == "Today's plan.")
    }

    @Test func aRefusedCardTellsTheModelWhyAndShowsNothing() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let (render, _) = tools(h)
        let big = #"{"type":"col","children":[\#(Array(repeating: #"{"type":"text","text":"a"}"#, count: 251).joined(separator: ","))]}"#
        let reply = try await render.call(arguments: .init(tree: big, summary: ""))
        #expect(reply.contains("250") && reply.contains("render_ui") && widgets(h).isEmpty)
        #expect(try await render.call(arguments: .init(tree: "{", summary: "")).contains("JSON"))
    }

    @Test func updatingChangesThePartAndRefusesCardsFromOtherTurns() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let (render, update) = tools(h)
        _ = try await render.call(arguments: .init(tree: list, summary: "Today."))
        guard case .widget(let id, _, _)? = widgets(h).first else { Issue.record("no card event"); return }
        #expect(try await update.call(arguments: .init(card: id, part: "t", tree: #"{"type":"text","text":"Done"}"#, summary: "")).contains("changed"))
        guard case .widgetUpdate(_, let patch, _)? = widgets(h).last else { Issue.record("no update event"); return }
        #expect(patch.target == "t" && patch.node.text == "Done" && patch.node.id == nil)
        #expect(try await update.call(arguments: .init(card: "w000000", part: "", tree: list, summary: "")).contains("No card"))
        #expect(widgets(h).count == 2)
    }

    @Test func aTurnCannotFloodTheChatWithCards() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let (render, _) = tools(h)
        for _ in 0..<WidgetBoard.perTurn { _ = try await render.call(arguments: .init(tree: list, summary: "")) }
        #expect(try await render.call(arguments: .init(tree: list, summary: "")).contains("already showed"))
        #expect(widgets(h).count == WidgetBoard.perTurn)
    }

    @Test func aReadOnlyTurnStillShowsCardsBecauseNothingChanges() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let gate = ToolGate(approver: h.approver, trace: h.trace, readOnly: true)
        let render = RenderUITool(gate: gate, board: WidgetBoard(trace: h.trace))
        #expect(try await render.call(arguments: .init(tree: list, summary: "")).contains("card w"))
    }
}
