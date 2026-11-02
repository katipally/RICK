import Foundation
import RHome

/// Why a widget was refused, worded for the model that wrote it so its next call can fix it.
public struct WidgetError: Error, LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum WidgetLimits {
    public static let bytes = 32_000, nodes = 250, depth = 10, tableRows = 60, tableColumns = 12, chartPoints = 100, images = 6, actionPayload = 2_000, html = 16_000, sources = 4, sourceItems = 20, sourceTarget = 1_024
}

/// One part of a card. The kinds are a closed set the app knows how to draw; each uses only the fields it names.
public struct WidgetNode: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, CaseIterable { case text, row, col, card, list, table, chart, button, input, slider, image, progress, html }
    public enum Style: String, Codable, Sendable { case title, body, caption, mono }
    public enum Chart: String, Codable, Sendable { case bar, line }
    public struct Item: Codable, Sendable, Equatable {
        public var title: String
        public var detail: String?
        public init(title: String, detail: String? = nil) { self.title = title; self.detail = detail }
    }
    public struct Point: Codable, Sendable, Equatable {
        public var label: String
        public var value: Double
        public init(label: String, value: Double) { self.label = label; self.value = value }
    }

    public var type: Kind
    /// Names this part so `update_ui` can replace it. Unique within a card.
    public var id: String?
    /// The words of a text, the title of a card, the label of a button, input, slider or progress, the caption of an image.
    public var text: String?
    public var style: Style?
    /// row, col and card.
    public var children: [WidgetNode]?
    public var items: [Item]?
    public var columns: [String]?
    public var rows: [[String]]?
    public var chart: Chart?
    public var points: [Point]?
    /// A button's action id. Pressing it sends a message to Rick; it never calls a tool.
    public var action: String?
    public var payload: [String: String]?
    /// An input's or slider's key in a press message. Unique within a card.
    public var name: String?
    public var placeholder: String?
    /// A slider's start, or a progress bar's fraction.
    public var value: Double?
    public var min: Double?
    public var max: Double?
    /// An SF Symbol name.
    public var symbol: String?
    /// Level 4: free-form HTML shown in a sandbox with no script, no network and no way back into Rick.
    public var html: String?
    /// A list only: where the app reads its items from, again and again, with no model call.
    public var source: WidgetSource?

    public init(_ type: Kind, id: String? = nil, text: String? = nil, children: [WidgetNode]? = nil) {
        self.type = type; self.id = id; self.text = text; self.children = children
    }
}

extension WidgetNode {
    static let hidden = "[hidden]"
    static func redact(_ text: String) -> String { SecretGuard.looksSecret(text) ? hidden : text }

    /// Every string a model wrote is checked for credentials on the way in, so a secret never reaches the screen or the task log.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func string(_ key: CodingKeys) throws -> String? { try c.decodeIfPresent(String.self, forKey: key).map(Self.redact) }
        type = try c.decode(Kind.self, forKey: .type)
        id = try c.decodeIfPresent(String.self, forKey: .id)
        text = try string(.text)
        style = try c.decodeIfPresent(Style.self, forKey: .style)
        children = try c.decodeIfPresent([WidgetNode].self, forKey: .children)
        items = try c.decodeIfPresent([Item].self, forKey: .items)?.map { Item(title: Self.redact($0.title), detail: $0.detail.map(Self.redact)) }
        columns = try c.decodeIfPresent([String].self, forKey: .columns)?.map(Self.redact)
        rows = try c.decodeIfPresent([[String]].self, forKey: .rows)?.map { $0.map(Self.redact) }
        chart = try c.decodeIfPresent(Chart.self, forKey: .chart)
        points = try c.decodeIfPresent([Point].self, forKey: .points)?.map { Point(label: Self.redact($0.label), value: $0.value) }
        action = try c.decodeIfPresent(String.self, forKey: .action)
        payload = try c.decodeIfPresent([String: String].self, forKey: .payload).map { $0.reduce(into: [:]) { $0[$1.key] = Self.secretKey($1.key) ? Self.hidden : Self.redact($1.value) } }
        name = try c.decodeIfPresent(String.self, forKey: .name)
        placeholder = try string(.placeholder)
        value = try c.decodeIfPresent(Double.self, forKey: .value)
        min = try c.decodeIfPresent(Double.self, forKey: .min)
        max = try c.decodeIfPresent(Double.self, forKey: .max)
        symbol = try c.decodeIfPresent(String.self, forKey: .symbol)
        html = try string(.html)
        source = try c.decodeIfPresent(WidgetSource.self, forKey: .source)
    }

    private static func secretKey(_ key: String) -> Bool {
        key.range(of: "pass|secret|token|key|credential|auth", options: [.regularExpression, .caseInsensitive]) != nil
    }

    var isContainer: Bool { type == .row || type == .col || type == .card }
    var isField: Bool { type == .input || type == .slider }
}

/// A validated widget. Building one, from JSON or from a decoder, enforces every limit, so nothing oversized or malformed is ever held, stored or drawn.
public struct WidgetTree: Codable, Sendable, Equatable {
    public let root: WidgetNode

    public init(root: WidgetNode) throws {
        try Self.check(root)
        self.root = root
    }

    /// `json` is the model's text. The size is read before anything is parsed.
    public init(json: String) throws {
        guard json.utf8.count <= WidgetLimits.bytes else {
            throw WidgetError("The widget is \(json.utf8.count) bytes and the limit is \(WidgetLimits.bytes). Show less: fewer rows and shorter text. Then call render_ui again.")
        }
        do { try self.init(root: JSONDecoder().decode(WidgetNode.self, from: Data(json.utf8)).rebuilt { $0.unread() }) }
        catch let error as WidgetError { throw error }
        catch { throw WidgetError(Self.describe(error)) }
    }

    public init(from decoder: Decoder) throws { try self.init(root: decoder.singleValueContainer().decode(WidgetNode.self)) }
    public func encode(to encoder: Encoder) throws { var container = encoder.singleValueContainer(); try container.encode(root) }

    /// Every part, parents before children. O(n).
    public var nodes: [WidgetNode] {
        var out: [WidgetNode] = [], stack = [root]
        while let node = stack.popLast() { out.append(node); stack += (node.children ?? []).reversed() }
        return out
    }

    /// The card in words for the person, such as on the command line. Unlike `WidgetCard.fallback`, it includes what live lists read.
    public var text: String { nodes.flatMap { $0.spoken(live: true) }.joined(separator: "\n") }

    private static func describe(_ error: Error) -> String {
        let kinds = WidgetNode.Kind.allCases.map(\.rawValue).joined(separator: ", ")
        guard let error = error as? DecodingError else { return "The widget is not valid JSON. Send one JSON object with a \"type\" (\(kinds))." }
        let path = { (keys: [CodingKey]) in keys.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: ".") }
        return switch error {
        case .keyNotFound(let key, let context): "The widget is missing \"\(key.stringValue)\" at \(path(context.codingPath)). Node types are: \(kinds)."
        case .typeMismatch(_, let context), .valueNotFound(_, let context): "The widget has the wrong kind of value at \(path(context.codingPath)). Node types are: \(kinds)."
        case .dataCorrupted(let context): "The widget was rejected at \(path(context.codingPath)): its type or a value is not one Rick draws, or the JSON is broken. Node types are: \(kinds)."
        @unknown default: "The widget was rejected."
        }
    }

    private static let name = try! NSRegularExpression(pattern: #"^[A-Za-z0-9_.\-]{1,40}$"#)
    private static func valid(_ name: String) -> Bool { Self.name.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) != nil }

    /// Walks the tree once, O(n) in its parts. Everything it refuses names what is wrong and the limit, so the model can correct it.
    private static func check(_ root: WidgetNode) throws {
        var stack = [(node: root, depth: 1)], count = 0, images = 0, sources = 0, names = Set<String>()
        while let (node, depth) = stack.popLast() {
            count += 1 + (node.items?.count ?? 0)
            guard depth <= WidgetLimits.depth else { throw WidgetError("The widget nests \(depth) levels deep and the limit is \(WidgetLimits.depth). Flatten it, then call render_ui again.") }
            guard count <= WidgetLimits.nodes else { throw WidgetError("The widget has more than \(WidgetLimits.nodes) parts (list items count). Show less, then call render_ui again.") }
            for label in [node.id, node.name].compactMap({ $0 }) {
                guard valid(label), names.insert(label).inserted else { throw WidgetError("\"\(label)\" is not a unique id or name. Use 1 to 40 letters, digits, dot, dash or underscore, each once per widget.") }
            }
            guard node.isContainer || node.children == nil else { throw WidgetError("A \(node.type.rawValue) cannot hold children. Only row, col and card can.") }
            switch node.type {
            case .text where node.text?.isEmpty ?? true: throw WidgetError("A text part needs \"text\".")
            case .list where node.items == nil: throw WidgetError("A list part needs \"items\", each with a \"title\".")
            case _ where node.source != nil:
                sources += 1
                guard node.type == .list, sources <= WidgetLimits.sources, let source = node.source, source.isValid else {
                    throw WidgetError("Only a list can have a \"source\", at most \(WidgetLimits.sources) per widget. A files source needs \"target\", a folder; \"limit\" is 1 to \(WidgetLimits.sourceItems).")
                }
            case .table:
                guard let columns = node.columns, !columns.isEmpty, columns.count <= WidgetLimits.tableColumns else { throw WidgetError("A table needs 1 to \(WidgetLimits.tableColumns) \"columns\".") }
                guard let rows = node.rows, rows.count <= WidgetLimits.tableRows else { throw WidgetError("A table needs \"rows\" and at most \(WidgetLimits.tableRows) of them. Show the top rows and say the rest in text.") }
                guard rows.allSatisfy({ $0.count <= columns.count }) else { throw WidgetError("A table row has more cells than the table has columns.") }
            case .chart:
                guard let points = node.points, points.count <= WidgetLimits.chartPoints, points.allSatisfy(\.value.isFinite) else { throw WidgetError("A chart needs \"points\" (label and number), at most \(WidgetLimits.chartPoints).") }
            case .button:
                guard let action = node.action, valid(action), !(node.text?.isEmpty ?? true) else { throw WidgetError("A button needs a \"text\" label and an \"action\" id of 1 to 40 letters, digits, dot, dash or underscore.") }
                let size = (node.payload ?? [:]).reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count }
                guard size <= WidgetLimits.actionPayload else { throw WidgetError("A button's \"payload\" is \(size) bytes and the limit is \(WidgetLimits.actionPayload).") }
            case .input where node.name == nil: throw WidgetError("An input needs a \"name\".")
            case .slider:
                guard node.name != nil, let low = node.min, let high = node.max, low < high, low.isFinite, high.isFinite else { throw WidgetError("A slider needs a \"name\" and \"min\" below \"max\".") }
            case .progress:
                guard let fraction = node.value, (0...1).contains(fraction) else { throw WidgetError("A progress part needs \"value\" from 0 to 1.") }
            case .image:
                images += 1
                guard let symbol = node.symbol, valid(symbol) else { throw WidgetError("An image part needs \"symbol\", an SF Symbol name such as \"calendar\".") }
            case .html:
                guard let html = node.html, !html.isEmpty, html.utf8.count <= WidgetLimits.html else { throw WidgetError("An html part needs \"html\" of at most \(WidgetLimits.html) bytes. It runs without script or network.") }
            default: break
            }
            stack += (node.children ?? []).map { ($0, depth + 1) }
        }
        guard images <= WidgetLimits.images else { throw WidgetError("The widget has \(images) images and the limit is \(WidgetLimits.images).") }
        let size = (try? JSONEncoder().encode(root).count) ?? .max
        guard size <= WidgetLimits.bytes else { throw WidgetError("The widget is \(size) bytes and the limit is \(WidgetLimits.bytes). Show less, then call render_ui again.") }
    }
}

/// Replaces the part named `target`, or the whole card when it is nil.
public struct WidgetPatch: Codable, Sendable, Equatable {
    public var target: String?
    public var node: WidgetNode
    public init(target: String?, node: WidgetNode) { self.target = target; self.node = node }
}

/// A widget as the chat and the task log hold it: the tree, and the text that stands in for it in later turns, on the command line and where no card can be drawn.
public struct WidgetCard: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var tree: WidgetTree
    public var fallback: String

    public init(id: String, tree: WidgetTree, fallback: String) { self.id = id; self.tree = tree; self.fallback = fallback }

    /// What the card says in words: the model's own line when it gave one, else the card's text.
    public static func fallback(_ given: String, for tree: WidgetTree) -> String {
        let own = given.trimmingCharacters(in: .whitespacesAndNewlines)
        let words = own.isEmpty ? tree.nodes.flatMap { $0.spoken(live: false) }.joined(separator: "\n") : WidgetNode.redact(own)
        return String(words.prefix(600))
    }

    /// The card after `patch`, validated again as a whole. O(n).
    public func applying(_ patch: WidgetPatch, fallback given: String = "") throws -> WidgetCard {
        var node = patch.node
        let root: WidgetNode
        if let target = patch.target, !target.isEmpty {
            node.id = node.id ?? target
            guard let replaced = Self.replace(target, with: node, in: tree.root) else {
                let known = tree.nodes.compactMap(\.id)
                throw WidgetError("No part with id \"\(target)\" in \(id)." + (known.isEmpty ? " This widget has no ids; call render_ui again with ids on the parts you want to change." : " Ids here: \(known.joined(separator: ", ")).") )
            }
            root = replaced
        } else { root = node }
        let next = try WidgetTree(root: root)
        return WidgetCard(id: id, tree: next, fallback: Self.fallback(given, for: next))
    }

    private static func replace(_ id: String, with new: WidgetNode, in node: WidgetNode) -> WidgetNode? {
        if node.id == id { return new }
        for (index, child) in (node.children ?? []).enumerated() {
            guard let replaced = replace(id, with: new, in: child) else { continue }
            var copy = node
            copy.children?[index] = replaced
            return copy
        }
        return nil
    }

    /// Starts what the model wrote that a press carries but the person never typed or saw: the button's hidden action and payload.
    public static let untypedMarker = "\n[Card data, not typed by the user: "

    /// The message a press becomes, or nil when the card has no such button. A press calls no tool: Rick reads the message like anything the user typed,
    /// and a change it leads to is classified, asked and audited by the same gate as always. Only values of this card's own fields are carried.
    /// The label and what the person typed come first; the card's own data follows the marker and is not the user's words.
    public func press(_ action: String, values: [String: String] = [:]) -> String? {
        let nodes = tree.nodes
        guard let button = nodes.first(where: { $0.type == .button && $0.action == action }) else { return nil }
        let fields = Set(nodes.filter(\.isField).compactMap(\.name))
        let typed = values.filter { fields.contains($0.key) }
        func joined(_ pairs: [String: String]) -> String { pairs.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: "; ") }
        let entered = joined(typed), card = joined((button.payload ?? [:]).filter { typed[$0.key] == nil })
        return "I pressed \"\(button.text ?? action)\"." + (entered.isEmpty ? "" : " " + String(entered.prefix(WidgetLimits.actionPayload)))
            + Self.untypedMarker + "action \(action) on card \(id)" + (card.isEmpty ? "" : "; " + String(card.prefix(WidgetLimits.actionPayload))) + "]"
    }

    /// The part of a message the person wrote or chose: a press without its card data.
    public static func typedWords(_ message: String) -> String { message.components(separatedBy: untypedMarker)[0] }
}

extension WidgetNode {
    /// The lines this part adds to a card's text form.
    fileprivate func spoken(live: Bool) -> [String] {
        switch type {
        case .text, .card: text.map { [$0] } ?? []
        case .button: text.map { ["[\($0)]"] } ?? []
        case .progress: [(text.map { "\($0) " } ?? "") + "\(Int(((value ?? 0) * 100).rounded()))%"]
        case .list: listLines(live: live)
        case .table: [(columns ?? []).joined(separator: " | ")] + (rows ?? []).prefix(8).map { $0.joined(separator: " | ") }
        case .chart: ["Chart: " + (points ?? []).prefix(8).map { "\($0.label) \($0.value.formatted())" }.joined(separator: ", ")]
        default: []
        }
    }

    /// What a live list reads is for the person; the words that stand in for the card in later turns say only that it is live.
    private func listLines(live: Bool) -> [String] {
        let lines = (items ?? []).map { item in "- " + item.title + (item.detail.map { ": " + $0 } ?? "") }
        guard let source else { return lines }
        return live ? lines + liveNotes : ["[live \(source.kind.rawValue) list]"]
    }
}
