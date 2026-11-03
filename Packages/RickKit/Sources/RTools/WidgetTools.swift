import Foundation
import FoundationModels
import RChat
import os

/// The cards one turn has shown, so `update_ui` can change them and a turn cannot fill the chat.
final class WidgetBoard: Sendable {
    static let perTurn = 6
    private let cards = OSAllocatedUnfairLock(initialState: [String: WidgetCard]())
    private let trace: ToolTrace
    private let sources: CardSources?
    private let taskID: TaskID?
    private let userWords: String
    private let lookups = OSAllocatedUnfairLock(initialState: 0)
    private let clock: (@Sendable () -> Date)?

    init(trace: ToolTrace, sources: CardSources? = nil, taskID: TaskID? = nil, userWords: String = "", now: (@Sendable () -> Date)? = nil) {
        self.trace = trace; self.sources = sources; self.taskID = taskID; self.userWords = userWords; clock = now
    }

    /// The shapes a tree made only of part and mode names asks for, or nil when `request` is a card. A turn gets `WidgetGuide.lookupsPerTurn` of them, so a small model cannot loop on help.
    func lookup(_ request: String) throws -> String? {
        guard !request.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{"), let shapes = WidgetGuide.shapes(for: request) else { return nil }
        guard lookups.withLock({ $0 += 1; return $0 <= WidgetGuide.lookupsPerTurn }) else {
            throw ChatError.invalidRequest("Shapes were already given \(WidgetGuide.lookupsPerTurn) times this turn. Use what they said, then call render_ui with a JSON card, or answer in text.")
        }
        return shapes
    }

    /// A timer counts to a deadline Rick sets when the card is shown, so a card opened later counts to the same moment. O(n).
    private func stamped(_ tree: WidgetTree) throws -> WidgetTree {
        guard tree.nodes.contains(where: { $0.type == .timer && $0.from == nil }) else { return tree }
        let start = clock?() ?? sources?.now() ?? Date()
        return try WidgetTree(root: tree.root.mapped { node in
            guard node.type == .timer, node.from == nil, let seconds = node.value else { return }
            node.from = WidgetDates.string(from: start)
            node.to = WidgetDates.string(from: start.addingTimeInterval(seconds))
        })
    }

    /// Reads the card's live lists once, with the person present. With no sources they stay unread and say "Not available".
    private func read(_ tree: WidgetTree) async throws -> WidgetTree {
        guard let sources, !tree.sources.isEmpty else { return tree }
        try sources.vet(tree, userWords: userWords)
        let own = try WidgetTree(root: tree.root.rebuilt { if $0.source?.kind == .task, $0.source?.target.nonEmpty == nil { $0.source?.target = taskID } })
        return await own.filled(at: sources.now()) { await sources.read($0, opening: true) }.tree
    }

    func show(_ tree: WidgetTree, summary: String) async throws -> WidgetCard {
        let tree = try stamped(try await read(tree))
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

    func update(_ id: String, _ patch: WidgetPatch, summary: String) async throws {
        guard let card = cards.withLock({ $0[id] }) else {
            throw ChatError.invalidRequest("No card \(id) was shown this turn. Cards: \(cards.withLock { $0.keys.sorted().joined(separator: ", ") }).")
        }
        let applied = try card.applying(patch, fallback: summary)
        var next: WidgetCard, sent: WidgetPatch
        if applied.tree.sources.isEmpty { next = applied; sent = patch } else {
            // Reading changes what the card holds beyond the part the model replaced, so the whole card goes out.
            let tree = try await read(applied.tree)
            next = WidgetCard(id: id, tree: tree, fallback: WidgetCard.fallback(summary, for: tree))
            sent = WidgetPatch(target: nil, node: tree.root)
        }
        let timed = try stamped(next.tree)
        if timed != next.tree {
            next = WidgetCard(id: id, tree: timed, fallback: next.fallback)
            sent = WidgetPatch(target: nil, node: timed.root)
        }
        let stored = next
        cards.withLock { $0[id] = stored }
        trace.report(child: .widgetUpdate(id: id, patch: sent, fallback: stored.fallback))
    }
}

@Generable public struct RenderUIArguments: Sendable {
    @Guide(description: "\(WidgetGuide.manual)") public var tree: String
    @Guide(description: "One or two plain sentences saying what the card shows. Later turns see only this.") public var summary: String
}

public struct RenderUITool: Tool {
    public let name = "render_ui"
    public let description = "Show a card in the chat for a schedule, list, table, chart, stat, progress, timeline, alert, rating, sources, choice, form or buttons. Most answers need no card. A button press comes back as the user's message."
    let gate: ToolGate
    let board: WidgetBoard

    public func call(arguments a: RenderUIArguments) async throws -> String {
        try await gate.run(name, "show", Page.clip(a.summary, 60), ask: { nil }) {
            if let shapes = try board.lookup(a.tree) { return shapes }
            let card = try await board.show(try WidgetTree(json: a.tree), summary: a.summary)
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
            try await board.update(a.card, WidgetPatch(target: a.part.isEmpty ? nil : a.part, node: node), summary: a.summary)
            return "Card \(a.card) changed."
        }
    }
}
