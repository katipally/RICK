import Foundation
import FoundationModels
import RChat
import os

/// The cards one turn has shown, so `update_ui` can change them and a turn cannot fill the chat.
final class WidgetBoard: Sendable {
    static let perTurn = 6
    private let cards = OSAllocatedUnfairLock(initialState: [String: WidgetCard]())
    private let trace: ToolTrace

    init(trace: ToolTrace) { self.trace = trace }

    func show(_ tree: WidgetTree, summary: String) throws -> WidgetCard {
        let card = WidgetCard(id: "w" + UUID().uuidString.prefix(6).lowercased(), tree: tree, fallback: WidgetCard.fallback(summary, for: tree))
        let kept = cards.withLock { cards in
            guard cards.count < Self.perTurn else { return false }
            cards[card.id] = card
            return true
        }
        guard kept else { throw ChatError.invalidRequest("This turn already showed \(Self.perTurn) cards. Use update_ui to change one, or answer in text.") }
        trace.report(child: .widget(id: card.id, tree: card.tree, fallback: card.fallback))
        return card
    }

    func update(_ id: String, _ patch: WidgetPatch, summary: String) throws {
        guard let card = cards.withLock({ $0[id] }) else {
            throw ChatError.invalidRequest("No card \(id) was shown this turn. Cards: \(cards.withLock { $0.keys.sorted().joined(separator: ", ") }).")
        }
        let next = try card.applying(patch, fallback: summary)
        cards.withLock { $0[id] = next }
        trace.report(child: .widgetUpdate(id: id, patch: patch, fallback: next.fallback))
    }
}

private let nodeTypes = "text(text,style title|body|caption|mono) row col card(text=title) list(items:[{title,detail}]) table(columns,rows) chart(chart bar|line,points:[{label,value}]) button(text,action,payload) input(name,text,placeholder) slider(name,text,min,max,value) image(symbol) progress(text,value 0 to 1) html(html: plain HTML and CSS, no script, no network)"

@Generable public struct RenderUIArguments: Sendable {
    @Guide(description: "One JSON object, for example {\"type\":\"col\",\"children\":[{\"type\":\"text\",\"text\":\"Hi\"}]}. Parts: \(nodeTypes). Give ids to parts you may change. Limits: 32 KB, 250 parts, 10 deep, 60 table rows, 100 chart points, 6 images.") public var tree: String
    @Guide(description: "One or two plain sentences saying what the card shows. Later turns see only this.") public var summary: String
}

public struct RenderUITool: Tool {
    public let name = "render_ui"
    public let description = "Show a card in the chat for a schedule, list, table, chart, form or buttons. Most answers need no card. A button press comes back as the user's message."
    let gate: ToolGate
    let board: WidgetBoard

    public func call(arguments a: RenderUIArguments) async throws -> String {
        try await gate.run(name, "show", Page.clip(a.summary, 60), ask: { nil }) {
            let card = try board.show(try WidgetTree(json: a.tree), summary: a.summary)
            return "Shown to the user as card \(card.id). Do not repeat its content in text. Change it with update_ui."
        }
    }
}

@Generable public struct UpdateUIArguments: Sendable {
    @Guide(description: "The card id render_ui returned") public var card: String
    @Guide(description: "Id of the part to replace. Empty replaces the whole card.") public var part: String
    @Guide(description: "JSON for the replacement part, in the same form as render_ui") public var tree: String
    @Guide(description: "A new one or two sentence description of the whole card, or empty to keep the words from its text.") public var summary: String
}

public struct UpdateUITool: Tool {
    public let name = "update_ui"
    public let description = "Change a card render_ui showed this turn by replacing one of its parts, or all of it. Same limits as render_ui."
    let gate: ToolGate
    let board: WidgetBoard

    public func call(arguments a: UpdateUIArguments) async throws -> String {
        try await gate.run(name, "change", a.card, ask: { nil }) {
            let node = try WidgetTree(json: a.tree).root
            try board.update(a.card, WidgetPatch(target: a.part.isEmpty ? nil : a.part, node: node), summary: a.summary)
            return "Card \(a.card) changed."
        }
    }
}
