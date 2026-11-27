import Foundation
import FoundationModels
import RChat
import RComputer
import RToolsCore

@Generable public enum BoardKindArgument: String, Sendable { case panel, image }

@Generable public enum BoardInsertArgument: String, Sendable { case copyOnly, insert, replaceSelection, replaceAll }

@Generable public struct BoardItemArguments: Sendable {
    @Guide(description: "panel: text with Copy and Insert. image: shows a saved picture") public var kind: BoardKindArgument
    @Guide(description: "panel: focused to anchor the panel to the focused text field, which the insert modes need. Omit for near the mouse.") public var at: String?
    @Guide(description: "panel and image: short heading") public var title: String?
    @Guide(description: "panel: exactly what Copy and Insert use. image: a caption.") public var text: String?
    @Guide(description: "image: the file path generate_image saved") public var imagePath: String?
    @Guide(description: "panel: what Insert does. It writes into the field that was focused when the panel was drawn, so the insert modes need at focused. insert adds at the caret, replaceSelection swaps the selected text, replaceAll rewrites the whole field (get_window_state lists a focused field's whole value), copyOnly leaves Copy only. Default insert with at focused, else copyOnly.") public var insert: BoardInsertArgument?
    @Guide(description: "Name for redrawing or removing this item later. Omit for a new one.") public var id: String?
}

@Generable public struct BoardArguments: Sendable {
    @Guide(description: "Up to 8 cards to show, or redraw by id") public var items: [BoardItemArguments]?
    @Guide(description: "Ids to remove from the screen; [] removes everything on the board. Not together with items.") public var clear: [String]?
}

public struct BoardTool: Tool {
    public let name = "board"
    public let description = "Hand the user a card on screen, or clear the board. A panel holds text with Copy and Insert; an image card shows a saved picture. Cards stay until the user presses the Clear pill or clear removes them; show with the same id to change one. Cards do not appear in screenshots, so never verify by looking. The result gives each card's position in screen points and its display (from 1, primary first). A panel hands text to the user: they press Copy or Insert, and you do not type it into the app unless they asked you to edit in place. Pointing and drawing on the screen are done with reply tags, not this tool. Give anything the result reports as not visible in chat. Lists, tables and buttons inside the chat are card."
    static let limit = 8
    let gate: ToolGate

    public func call(arguments a: BoardArguments) async throws -> String {
        let items = a.items ?? []
        return try await gate.run(name, a.clear == nil ? "show" : "clear", a.clear.map { $0.joined(separator: " ").nonEmpty ?? "all" } ?? "\(items.count) items", ask: { gate.readOnly ? Ask("Show a card on the screen", .reversibleWrite) : nil }) {
            switch (items.isEmpty, a.clear) {
            case (false, nil): return try await draw(items)
            case (true, let ids?): return await clear(ids)
            default: throw ChatError.invalidRequest("Give either items to show or clear to remove, not both.")
            }
        }
    }

    private func clear(_ ids: [String]) async -> String {
        let (removed, left) = await MainActor.run {
            let before = Board.shared.items.count
            Board.shared.clear(ids.isEmpty ? nil : ids)
            return (before - Board.shared.items.count, Board.shared.items.count)
        }
        return removed == 0 ? "Nothing matched; the board holds \(left) items." : "Removed \(removed) items; \(left) left."
    }

    private func draw(_ arguments: [BoardItemArguments]) async throws -> String {
        guard (1...Self.limit).contains(arguments.count) else { throw ChatError.invalidRequest("Show 1 to \(Self.limit) items per call.") }
        let toDraw = try arguments.map(item)
        let (ids, withoutField, evicted) = await MainActor.run {
            let before = Board.shared.items.map(\.id)
            let ids = Board.shared.draw(toDraw)
            let held = Dictionary(Board.shared.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return (ids, zip(ids, toDraw).filter { $0.1.target == .focusedElement && held[$0.0]?.target != .focusedElement }.map { $0.0 }, before.filter { held[$0] == nil })
        }
        try await Task.sleep(for: .milliseconds(600))
        let onScreen = Set(await MainActor.run { Board.shared.shown(ids) })
        let placed = await MainActor.run { Board.shared.placed(ids) }
        let hidden = ids.filter { !onScreen.contains($0) }
        var drawn: [String] = []
        for (id, item) in zip(ids, toDraw) where onScreen.contains(id) {
            let head = "\(item.kind.rawValue) \(id)"
            guard let spot = placed[id] else { drawn.append(head); continue }
            drawn.append("\(head) at \(Self.position(spot.frame)) on display \(spot.display)")
        }
        var result = drawn.isEmpty ? "" : "On screen:\n" + drawn.joined(separator: "\n")
        result += hidden.isEmpty ? "\nDo not repeat panel text in chat." : "\nNOT visible: \(hidden.joined(separator: ", ")); give that content in chat instead."
        if !evicted.isEmpty { result += " The board was full, so \(evicted.joined(separator: ", ")) was removed." }
        let insertsElsewhere = zip(ids, toDraw).filter { $0.1.target == .focusedElement && $0.1.anchor != .focusedElement && !withoutField.contains($0.0) }.map(\.0)
        if !insertsElsewhere.isEmpty { result += " Insert on \(insertsElsewhere.joined(separator: ", ")) writes into the field focused now, not the field it points at." }
        if !withoutField.isEmpty { result += " No focused text field was found, so \(withoutField.joined(separator: ", ")) has Copy only. Tell the user." }
        result += "\nCards are invisible to your screen reads; this list is what is on screen."
        return result
    }

    private static func position(_ frame: CGRect) -> String {
        let origin = String(format: "x=%.0f y=%.0f", frame.minX, frame.minY)
        return frame.size == .zero ? origin : origin + String(format: " w=%.0f h=%.0f", frame.width, frame.height)
    }

    private func item(_ a: BoardItemArguments) throws -> BoardItem {
        guard let kind = BoardItem.Kind(rawValue: a.kind.rawValue) else { throw ChatError.invalidRequest("Unknown kind.") }
        let text = a.text.nonEmpty, path = a.imagePath.nonEmpty
        switch kind {
        case .panel where text == nil: throw ChatError.invalidRequest("A panel needs text.")
        case .image where path == nil: throw ChatError.invalidRequest("An image needs imagePath, the file generate_image saved.")
        default: break
        }
        let start: BoardAnchor = a.at.nonEmpty?.lowercased() == "focused" ? .focusedElement : .cursor
        let choice = a.insert ?? (start == .focusedElement ? .insert : .copyOnly)
        return BoardItem(id: a.id.nonEmpty ?? "", kind: kind, anchor: start, title: a.title.nonEmpty, text: text, imagePath: path.map { ($0 as NSString).expandingTildeInPath },
                         target: kind == .panel && choice != .copyOnly ? .focusedElement : nil,
                         insertMode: BoardInsertMode(rawValue: choice.rawValue) ?? .insert)
    }
}

extension RickTools {
    /// `board`, built for one turn. Showing a card only shows something, so it never asks: Insert is the user's own click on the panel.
    /// Kept out of `make` because the board is AppKit and lives in the app.
    public static func board(approver: Approver, trace: ToolTrace, results: ResultBudget = .fallback, readOnly: Bool = false, taskID: TaskID? = nil, caller: String = "chat") -> [any Tool] {
        let gate = ToolGate(approver: approver, trace: trace, results: results, readOnly: readOnly, taskID: taskID, caller: caller)
        return [BoardTool(gate: gate)]
    }
}
