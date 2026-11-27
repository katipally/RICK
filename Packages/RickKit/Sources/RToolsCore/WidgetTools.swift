import Foundation
import FoundationModels
import RChat
import os

/// The cards one turn has shown, so `card update` can change them and a turn cannot fill the chat.
package final class WidgetBoard: Sendable {
    package static let perTurn = 6
    private let cards = OSAllocatedUnfairLock(initialState: [String: WidgetCard]())
    private let trace: ToolTrace
    private let sources: CardSources?
    private let taskID: TaskID?
    private let userWords: String
    private let lookups = OSAllocatedUnfairLock(initialState: 0)
    private let clock: (@Sendable () -> Date)?

    package init(trace: ToolTrace, sources: CardSources? = nil, taskID: TaskID? = nil, userWords: String = "", now: (@Sendable () -> Date)? = nil) {
        self.trace = trace; self.sources = sources; self.taskID = taskID; self.userWords = userWords; clock = now
    }

    /// The shapes a tree made only of part and mode names asks for, or nil when `request` is a card. A turn gets `WidgetGuide.lookupsPerTurn` of them, so a small model cannot loop on help.
    package func lookup(_ request: String) throws -> String? {
        guard !request.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("{"), let shapes = WidgetGuide.shapes(for: request) else { return nil }
        guard lookups.withLock({ $0 += 1; return $0 <= WidgetGuide.lookupsPerTurn }) else {
            throw ChatError.invalidRequest("Shapes were already given \(WidgetGuide.lookupsPerTurn) times this turn. Use what they said, then call card show with a JSON card, or answer in text.")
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

    package func show(_ tree: WidgetTree, summary: String) async throws -> WidgetCard {
        let tree = try stamped(try await read(tree))
        let card = WidgetCard(id: "w" + UUID().uuidString.prefix(6).lowercased(), tree: tree, fallback: WidgetCard.fallback(summary, for: tree))
        let kept = cards.withLock { cards in
            guard cards.count < Self.perTurn else { return false }
            cards[card.id] = card
            return true
        }
        guard kept else { throw ChatError.invalidRequest("This turn already showed \(Self.perTurn) cards. Use card update to change one, or answer in text.") }
        trace.report(child: .widget(id: card.id, tree: card.tree, fallback: card.fallback))
        return card
    }

    package func update(_ id: String, _ patch: WidgetPatch, summary: String) async throws {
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

@Generable public enum CardOp: String, Sendable { case show, update }

@Generable public struct CardArguments: Sendable {
    public var op: CardOp
    @Guide(description: "\(WidgetGuide.manual)") public var tree: String
    @Guide(description: "show: a sentence or two on what it shows; later turns see only this. update: new words, or omit") public var summary: String?
    @Guide(description: "update: the id show returned") public var card: String?
    @Guide(description: "update: id to replace; omit for all") public var part: String?
}

public struct CardTool: Tool {
    public let name = "card"
    public let description = "show puts a card in the chat for a schedule, list, table, chart, stat, choice, form or buttons; most answers need none. A press comes back as the user's message. update changes a card shown this turn. Text to paste into another app goes on screen with board."
    let gate: ToolGate
    let board: WidgetBoard

    package init(gate: ToolGate, board: WidgetBoard) { self.gate = gate; self.board = board }

    public func call(arguments a: CardArguments) async throws -> String {
        let summary = a.summary ?? ""
        return try await gate.run(name, a.op.rawValue, a.op == .show ? Page.clip(summary, 60) : a.card ?? "", ask: { nil }) {
            switch a.op {
            case .show:
                if let shapes = try board.lookup(a.tree) { return shapes }
                let card = try await board.show(try WidgetTree(json: a.tree), summary: summary)
                return "Shown to the user as card \(card.id). Do not repeat its content in text. Change it with card update."
            case .update:
                guard let id = a.card.nonEmpty else { throw ChatError.invalidRequest("Give card, the id show returned.") }
                let node = try WidgetTree(json: a.tree).root
                try await board.update(id, WidgetPatch(target: a.part.nonEmpty, node: node), summary: summary)
                return "Card \(id) changed."
            }
        }
    }
}
