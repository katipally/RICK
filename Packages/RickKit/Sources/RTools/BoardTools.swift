import Foundation
import FoundationModels
import RChat
import RComputer

@Generable public enum BoardKindArgument: String, Sendable { case arrow, box, circle, line, freehand, label, panel, image }

@Generable public enum BoardColorArgument: String, Sendable { case red, orange, yellow, green, blue, purple }

@Generable public enum BoardInsertArgument: String, Sendable { case copyOnly, insert, replaceSelection, replaceAll }

@Generable public struct BoardItemArguments: Sendable {
    @Guide(description: "arrow points at at (or runs from at to to), box outlines it, circle rings it, line underlines it (or runs from at to to), freehand follows points, label is a few words at at. Cards: panel is text with Copy and Insert, image shows a saved picture") public var kind: BoardKindArgument
    @Guide(description: "Where it goes. Omit for near the mouse. First choice: text:<label> with the label as written on screen, such as text:Downloads (a file or folder, icon, button, menu item, or text on a page). It finds the best visible match on any display in about a second, needs no read first, and the result names what matched; a match that is covered or off screen is listed, not drawn on. Or an element_token such as s0000002a:11 from a get_window_state read with tree_format \"elements\" (it expires when that window is read again); focused, the focused text field; cursor, the mouse; screen, the middle of the display holding the mouse; or x y / x y width height as window pixels when window is set, else screen points. Box and circle on a point, cursor or screen are sized from the display. Not used by freehand.") public var at: String?
    @Guide(description: "Window id from list_windows that the pixels in at, to and points are in; that window needs a get_window_state read first (it attaches the screenshot). Omit for tokens, the words above and screen points.") public var window: Int?
    @Guide(description: "arrow: where the head points, and at is the tail. line: where it ends. Same forms as at, including text:<label>. Without it an arrow's head is at at, and a line underlines at.") public var to: String?
    @Guide(description: "freehand: at least two points as x y x y x y ..., in the same coordinates as at") public var points: String?
    @Guide(description: "Ink color. Default red.") public var color: BoardColorArgument?
    @Guide(description: "panel and image: short heading") public var title: String?
    @Guide(description: "label: the words. arrow, box, circle, line: an optional note beside it. panel: exactly what Copy and Insert use. image: a caption.") public var text: String?
    @Guide(description: "image: the file path generate_image saved") public var imagePath: String?
    @Guide(description: "panel: what Insert does. It writes into the field that was focused when the panel was drawn, so the insert modes need at focused. insert adds at the caret, replaceSelection swaps the selected text, replaceAll rewrites the whole field (get_window_state lists a focused field's whole value), copyOnly leaves Copy only. Default insert with at focused, else copyOnly.") public var insert: BoardInsertArgument?
    @Guide(description: "Name for redrawing or removing this item later. Omit for a new one.") public var id: String?
}

@Generable public struct BoardArguments: Sendable {
    @Guide(description: "Up to 8 items to draw, or redraw by id") public var items: [BoardItemArguments]?
    @Guide(description: "Ids to remove from the screen; [] removes everything on the board. Not together with items.") public var clear: [String]?
}

public struct BoardTool: Tool {
    public let name = "board"
    public let description = "Draw on the user's screen, on any display, or clear it. Ink (arrow, box, circle, line, freehand, label) points and guides; panels hold text with Copy and Insert; images too. No earlier read is needed unless the target is on screen; with no at, an item goes near the mouse. Ink stays until the user presses the Clear pill or clear removes it; draw with the same id to move or change an item. Ink and panels do not appear in screenshots, so never verify by looking. The result gives each item's position in screen points (not the window pixels of get_window_state), its display (from 1, primary first), what is on screen under it and what a text: label matched; if that is wrong, redraw with the same id using text: or a token, not edited coordinates. A panel hands text to the user: they press Copy or Insert, and you do not type it into the app unless they asked you to edit in place. To point at or mark something on screen, draw at text:<label> using the label as written on screen; do not read coordinates first. Say something is on screen only if the result lists it, and check its \"over\" part is what you meant; give anything it reports as not visible in chat."
    static let limit = 8
    static let pointLimit = 400
    let gate: ToolGate
    let computer: ComputerTurn

    public func call(arguments a: BoardArguments) async throws -> String {
        let items = a.items ?? []
        return try await gate.run(name, a.clear == nil ? "draw" : "clear", a.clear.map { $0.joined(separator: " ").nonEmpty ?? "all" } ?? "\(items.count) items", ask: { gate.readOnly ? Ask("Draw on the screen", .reversibleWrite) : nil }) {
            switch (items.isEmpty, a.clear) {
            case (false, nil): return try await draw(items)
            case (true, let ids?): return await clear(ids)
            default: throw ChatError.invalidRequest("Give either items to draw or clear to remove, not both.")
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
        guard (1...Self.limit).contains(arguments.count) else { throw ChatError.invalidRequest("Draw 1 to \(Self.limit) items per call.") }
        var items: [BoardItem] = []
        var matched: [String] = []
        for argument in arguments {
            let (drawn, found) = try await item(argument)
            items.append(drawn)
            matched.append(found)
        }
        let toDraw = items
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
        for ((id, item), found) in zip(zip(ids, toDraw), matched) where onScreen.contains(id) {
            let head = "\(item.kind.rawValue) \(id)\(found)"
            guard let spot = placed[id] else { drawn.append(head); continue }
            let beneath = item.kind.isInk ? await ScreenLocator.under(Self.target(of: item, drawn: spot.frame)) : nil
            drawn.append("\(head) at \(Self.position(spot.frame)) on display \(spot.display)" + (beneath.map { ", over \($0)" } ?? ""))
        }
        var result = drawn.isEmpty ? "" : "On screen:\n" + drawn.joined(separator: "\n")
        result += hidden.isEmpty ? "\nDo not repeat panel text in chat." : "\nNOT visible: \(hidden.joined(separator: ", ")); give that content in chat instead."
        if !evicted.isEmpty { result += " The board was full, so \(evicted.joined(separator: ", ")) was removed." }
        let insertsElsewhere = zip(ids, toDraw).filter { $0.1.target == .focusedElement && $0.1.anchor != .focusedElement && !withoutField.contains($0.0) }.map(\.0)
        if !insertsElsewhere.isEmpty { result += " Insert on \(insertsElsewhere.joined(separator: ", ")) writes into the field focused now, not the field it points at." }
        if !withoutField.isEmpty { result += " No focused text field was found, so \(withoutField.joined(separator: ", ")) has Copy only. Tell the user." }
        result += "\nInk is invisible to your screen reads; this list is what is on screen."
        return result
    }

    /// The point an ink item marks: where an arrow's head or a line's end lands, else the middle of its anchor, else of what was drawn.
    private static func target(of item: BoardItem, drawn: CGRect) -> CGPoint {
        switch item.to ?? item.anchor {
        case .rect(let frame): CGPoint(x: frame.midX, y: frame.midY)
        case .point(let point): point
        default: CGPoint(x: drawn.midX, y: drawn.midY)
        }
    }

    private static func position(_ frame: CGRect) -> String {
        let origin = String(format: "x=%.0f y=%.0f", frame.minX, frame.minY)
        return frame.size == .zero ? origin : origin + String(format: " w=%.0f h=%.0f", frame.width, frame.height)
    }

    /// The item, and ` on "label" (...)` / ` to "label" (...)` for each end that `text:` found.
    private func item(_ a: BoardItemArguments) async throws -> (BoardItem, String) {
        guard let kind = BoardItem.Kind(rawValue: a.kind.rawValue) else { throw ChatError.invalidRequest("Unknown kind.") }
        let text = a.text.nonEmpty, path = a.imagePath.nonEmpty
        switch kind {
        case .panel where text == nil: throw ChatError.invalidRequest("A panel needs text.")
        case .label where text == nil: throw ChatError.invalidRequest("A label needs text.")
        case .image where path == nil: throw ChatError.invalidRequest("An image needs imagePath, the file generate_image saved.")
        default: break
        }
        let window = a.window.flatMap { $0 > 0 ? $0 : nil }
        var strokes: [CGPoint] = []
        if kind == .freehand { strokes = try await points(a.points.nonEmpty ?? "", window: window) }
        let start: BoardAnchor
        var found = ""
        if let first = strokes.first {
            start = .point(first)
        } else {
            let (anchor, note) = try await resolve(a.at.nonEmpty ?? "cursor", window: window)
            start = anchor
            found += note.map { " on " + $0 } ?? ""
        }
        var end: BoardAnchor?
        if kind == .arrow || kind == .line, let to = a.to.nonEmpty {
            let (anchor, note) = try await resolve(to, window: window)
            end = anchor
            found += note.map { " to " + $0 } ?? ""
        }
        let choice = a.insert ?? (start == .focusedElement ? .insert : .copyOnly)
        let drawn = BoardItem(id: a.id.nonEmpty ?? "", kind: kind, anchor: start, to: end, points: strokes, color: a.color.flatMap { BoardColor(rawValue: $0.rawValue) } ?? .red,
                              title: a.title.nonEmpty, text: text, imagePath: path.map { ($0 as NSString).expandingTildeInPath },
                              target: kind == .panel && choice != .copyOnly ? .focusedElement : nil,
                              insertMode: BoardInsertMode(rawValue: choice.rawValue) ?? .insert)
        return (drawn, found)
    }

    /// `x y x y ...` as screen points: window pixels with `window`, else points already. O(length of spec).
    private func points(_ spec: String, window: Int?) async throws -> [CGPoint] {
        let words = spec.split(whereSeparator: { " ,".contains($0) })
        let values = words.compactMap { Double($0) }
        guard values.count == words.count, values.count >= 4, values.count.isMultiple(of: 2), values.allSatisfy(\.isFinite) else {
            throw ChatError.invalidRequest("A freehand stroke needs points as x y x y ..., at least two.")
        }
        guard values.count <= 2 * Self.pointLimit else { throw ChatError.invalidRequest("Give at most \(Self.pointLimit) points.") }
        var unit = CGRect(x: 0, y: 0, width: 1, height: 1)
        if let window {
            // The window mapping is a scale and an offset, so mapping one unit square maps every point.
            guard let mapped = await computer.screenRect(window: window, pixels: unit) else {
                throw ChatError.invalidRequest("Window \(window) has no screenshot yet. Run get_window_state on it, then use the coordinates of its screenshot.")
            }
            unit = mapped
        }
        return stride(from: 0, to: values.count, by: 2).map { CGPoint(x: unit.minX + values[$0] * unit.width, y: unit.minY + values[$0 + 1] * unit.height) }
    }

    /// `focused`, `cursor`, `screen`, `text:<label>`, an element token, or window pixels (or screen points without a window) as `x y` or `x y width height`.
    /// The note describes what a label matched. O(length of spec) except `text:`, which is `ScreenLocator.find`.
    private func resolve(_ spec: String, window: Int?) async throws -> (BoardAnchor, String?) {
        let word = spec.trimmingCharacters(in: .whitespacesAndNewlines)
        switch word.lowercased() {
        case "focused": return (.focusedElement, nil)
        case "cursor": return (.cursor, nil)
        case "screen": return (.screen, nil)
        default: break
        }
        if word.lowercased().hasPrefix("text:") {
            let match = try await ScreenLocator.find(word.dropFirst(5).trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"'"))))
            return (.rect(match.frame), match.note)
        }
        let numbers = word.split(whereSeparator: { " ,x".contains($0) }).map { Double($0) }
        guard !numbers.isEmpty, !numbers.contains(where: { $0 == nil }) else {
            guard let frame = await computer.frame(ofToken: word) else {
                let reason = await computer.hasDriver
                    ? "has no known position: it is stale, or its window was last read without tree_format \"elements\". Read that window again with get_window_state tree_format \"elements\" (or \"both\") and use a token from it"
                    : "cannot be used because no get_window_state has run this turn. Run it with tree_format \"elements\" and use a token from it"
                throw ChatError.invalidRequest("\(Page.clip(word, 40)) \(reason), or use at: text:<label>, cursor, screen or focused.")
            }
            return (.rect(frame), nil)
        }
        let values = numbers.compactMap { $0 }
        guard values.count == 2 || values.count == 4 else { throw ChatError.invalidRequest("Give pixels as x y or x y width height.") }
        let pixels = CGRect(x: values[0], y: values[1], width: values.count == 4 ? values[2] : 0, height: values.count == 4 ? values[3] : 0)
        var screen = pixels
        if let window {
            guard let mapped = await computer.screenRect(window: window, pixels: pixels) else {
                throw ChatError.invalidRequest("Window \(window) has no screenshot yet. Run get_window_state on it, then use the coordinates of its screenshot.")
            }
            screen = mapped
        }
        return (values.count == 2 ? .point(screen.origin) : .rect(screen), nil)
    }
}

extension RickTools {
    /// `board`, built for one turn. Drawing only shows something, so it never asks: Insert is the user's own click on the panel.
    /// It takes the turn's computer session to turn its element tokens and window pixels into screen points. Kept out of `make` because the board is AppKit and lives in the app.
    public static func board(computer: ComputerTurn, approver: Approver, trace: ToolTrace, results: ResultBudget = .fallback, readOnly: Bool = false, taskID: TaskID? = nil, caller: String = "chat") -> [any Tool] {
        let gate = ToolGate(approver: approver, trace: trace, results: results, readOnly: readOnly, taskID: taskID, caller: caller)
        return [BoardTool(gate: gate, computer: computer)]
    }
}
