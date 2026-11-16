import Foundation
import RHome

/// Why a widget was refused, worded for the model that wrote it so its next call can fix it.
public struct WidgetError: Error, LocalizedError, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

public enum WidgetLimits {
    public static let bytes = 32_000, nodes = 250, depth = 10, tableRows = 60, tableColumns = 12, chartPoints = 100, images = 6, actionPayload = 2_000, html = 16_000, sources = 4, sourceItems = 20, sourceTarget = 1_024, ringPoints = 12, timelineItems = 30, stepItems = 12, choiceItems = 20, ratingMax = 10
    public static let heatDays = 366, heatSpanDays = 371, flashcards = 30, cardSideChars = 400, galleryItems = 12, peopleItems = 12, prompts = 6, promptChars = 80, slots = 48, dateSpanDays = 366, timerMax = 86_400, timers = 3, tagChars = 24, checkItems = 30, stepTicks = 10_000, valueChars = 400
    public static let segmentItems = 5, segmentChars = 16, swatchItems = 12, titleChars = 120, unitChars = 16, outcomeChildren = 4
}

/// One part of a card. The kinds are a closed set the app knows how to draw; each uses only the fields it names.
public struct WidgetNode: Codable, Sendable, Equatable {
    public enum Kind: String, Codable, Sendable, CaseIterable { case text, row, col, card, list, table, chart, button, input, slider, image, progress, html, stat, ring, timeline, callout, steps, rating, sources, choice, heatmap, flashcards, date, prompts, timer }
    /// A variant of the kinds in `Kind.modes`. `range` is both a date's and a slider's.
    public enum Mode: String, Codable, Sendable, CaseIterable { case chips, segments, swatch, checks, slots, strip, range, stepper, amount, hold, toggle, gallery, people, outcome }
    public enum Tone: String, Codable, Sendable { case neutral, success, warning, error, accent }
    public enum Status: String, Codable, Sendable { case pending, current, complete, failed }
    public enum Style: String, Codable, Sendable { case title, body, caption, mono }
    public enum Chart: String, Codable, Sendable { case bar, line }
    public struct Item: Codable, Sendable, Equatable {
        public var title: String
        public var detail: String?
        /// A timeline step's state.
        public var status: Status?
        /// An SF Symbol name.
        public var symbol: String?
        public var value: Double?
        /// A source's https link.
        public var url: String?
        public init(title: String, detail: String? = nil, status: Status? = nil, symbol: String? = nil, value: Double? = nil, url: String? = nil) {
            self.title = title; self.detail = detail; self.status = status; self.symbol = symbol; self.value = value; self.url = url
        }
    }
    public struct Point: Codable, Sendable, Equatable {
        public var label: String
        public var value: Double
        public init(label: String, value: Double) { self.label = label; self.value = value }
    }

    public var type: Kind
    /// Names this part so `card update` can replace it. Unique within a card.
    public var id: String?
    /// The words of a text, the title of a card, the label of a button, input, slider or progress, the caption of an image.
    public var text: String?
    public var style: Style?
    /// row, col, card and callout.
    public var children: [WidgetNode]?
    public var items: [Item]?
    public var columns: [String]?
    public var rows: [[String]]?
    public var chart: Chart?
    public var points: [Point]?
    /// A button's action id. Without `run`, pressing it sends a message to Rick and calls no tool.
    public var action: String?
    public var payload: [String: String]?
    /// A tool call this part runs when tapped (a button, toggle, stepper or single choice), through the same gate as the model's own call.
    public var run: WidgetAction?
    /// The call that reverses `run`. After `run` works, the card turns into its result with an Undo button for `WidgetTree.undoWindow` seconds.
    public var undo: WidgetAction?
    /// An input's or slider's key in a press message. Unique within a card.
    public var name: String?
    public var placeholder: String?
    /// A slider's start, a progress bar's fraction, a stat's number, a steps part's current index, a rating's score, or a choice's preselected item index.
    public var value: Double?
    /// A slider's low end, or nothing else.
    public var min: Double?
    /// A slider's high end, or a rating's top score.
    public var max: Double?
    /// A callout's color.
    public var tone: Tone?
    /// A stat's unit, such as "USD".
    public var unit: String?
    /// A stat's change as a fraction, so 0.12 reads +12%.
    public var delta: Double?
    /// A choice that lets several items be picked.
    public var multi: Bool?
    /// An SF Symbol name.
    public var symbol: String?
    /// Level 4: free-form HTML shown in a sandbox with no script, no network and no way back into Rick.
    public var html: String?
    /// A list only: where the app reads its items from, again and again, with no model call.
    public var source: WidgetSource?
    /// A variant of the part, such as a choice's chips. Which ones each kind takes is `Kind.modes`.
    public var mode: Mode?
    /// A slider's smallest move.
    public var step: Double?
    /// A day or an ISO 8601 time: a date's or heatmap's bound, and a timer's start and deadline, which only Rick sets. A button's `to` is when it goes away.
    public var from: String?
    public var to: String?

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
        items = try c.decodeIfPresent([Item].self, forKey: .items)?.map(\.redacted)
        columns = try c.decodeIfPresent([String].self, forKey: .columns)?.map(Self.redact)
        rows = try c.decodeIfPresent([[String]].self, forKey: .rows)?.map { $0.map(Self.redact) }
        chart = try c.decodeIfPresent(Chart.self, forKey: .chart)
        points = try c.decodeIfPresent([Point].self, forKey: .points)?.map { Point(label: Self.redact($0.label), value: $0.value) }
        action = try c.decodeIfPresent(String.self, forKey: .action)
        run = try c.decodeIfPresent(WidgetAction.self, forKey: .run)?.redacted()
        undo = try c.decodeIfPresent(WidgetAction.self, forKey: .undo)?.redacted()
        payload = try c.decodeIfPresent([String: String].self, forKey: .payload).map { $0.reduce(into: [:]) { $0[$1.key] = Self.secretKey($1.key) ? Self.hidden : Self.redact($1.value) } }
        name = try c.decodeIfPresent(String.self, forKey: .name)
        placeholder = try string(.placeholder)
        value = try c.decodeIfPresent(Double.self, forKey: .value)
        min = try c.decodeIfPresent(Double.self, forKey: .min)
        max = try c.decodeIfPresent(Double.self, forKey: .max)
        symbol = try c.decodeIfPresent(String.self, forKey: .symbol)
        tone = try c.decodeIfPresent(Tone.self, forKey: .tone)
        unit = try string(.unit)
        delta = try c.decodeIfPresent(Double.self, forKey: .delta)
        multi = try c.decodeIfPresent(Bool.self, forKey: .multi)
        html = try string(.html)
        source = try c.decodeIfPresent(WidgetSource.self, forKey: .source)
        mode = try c.decodeIfPresent(Mode.self, forKey: .mode)
        step = try c.decodeIfPresent(Double.self, forKey: .step)
        from = try string(.from)
        to = try string(.to)
    }

    private static func secretKey(_ key: String) -> Bool {
        key.range(of: "pass|secret|token|key|credential|auth", options: [.regularExpression, .caseInsensitive]) != nil
    }

    var isContainer: Bool { type == .row || type == .col || type == .card || type == .callout }
    var isField: Bool { type == .input || type == .slider || type == .choice || type == .date || (type == .rating && name != nil) }
}

extension WidgetNode.Item {
    fileprivate var redacted: Self {
        Self(title: WidgetNode.redact(title), detail: detail.map(WidgetNode.redact), status: status, symbol: symbol.map(WidgetNode.redact), value: value, url: url.map { attachmentFile == nil ? WidgetNode.redact($0) : $0 })
    }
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
            throw WidgetError("The widget is \(json.utf8.count) bytes and the limit is \(WidgetLimits.bytes). Show less: fewer rows and shorter text. Then call card show again.")
        }
        do { try self.init(root: JSONDecoder().decode(WidgetNode.self, from: Data(json.utf8)).mapped { node in
                if node.source?.kind == .setting { node.source = nil } else if node.source != nil { node.unread() }
                if node.type == .timer { node.from = nil; node.to = nil }
            }) }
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
        guard let error = error as? DecodingError else { return "The widget is not valid JSON. Send one JSON object with a \"type\" (\(kinds)) and, for some, a \"mode\"." }
        let path = { (keys: [CodingKey]) in keys.map { $0.intValue.map(String.init) ?? $0.stringValue }.joined(separator: ".") }
        return switch error {
        case .keyNotFound(let key, let context): "The widget is missing \"\(key.stringValue)\" at \(path(context.codingPath)). Node types are: \(kinds)."
        case .typeMismatch(_, let context), .valueNotFound(_, let context): "The widget has the wrong kind of value at \(path(context.codingPath)). Node types are: \(kinds)."
        case .dataCorrupted(let context) where context.codingPath.last?.stringValue == "mode": "The widget's \"mode\" at \(path(context.codingPath)) is not one Rick draws. Modes are: \(WidgetNode.Mode.allCases.map(\.rawValue).joined(separator: ", ")); each belongs to certain parts."
        case .dataCorrupted(let context): "The widget was rejected at \(path(context.codingPath)): its type or a value is not one Rick draws, or the JSON is broken. Node types are: \(kinds)."
        @unknown default: "The widget was rejected."
        }
    }

    static func valid(_ name: String) -> Bool { name.wholeMatch(of: /[A-Za-z0-9_.\-]{1,40}/) != nil }

    /// Walks the tree once, O(n) in its parts. Everything it refuses names what is wrong and the limit, so the model can correct it.
    private static func check(_ root: WidgetNode) throws {
        var stack = [(node: root, depth: 1)], count = 0, images = 0, sources = 0, timers = 0, prompts = 0, names = Set<String>()
        while let (node, depth) = stack.popLast() {
            count += 1 + (node.items?.count ?? 0)
            guard depth <= WidgetLimits.depth else { throw WidgetError("The widget nests \(depth) levels deep and the limit is \(WidgetLimits.depth). Flatten it, then call card show again.") }
            guard count <= WidgetLimits.nodes else { throw WidgetError("The widget has more than \(WidgetLimits.nodes) parts (list items count). Show less, then call card show again.") }
            for label in [node.id, node.name].compactMap({ $0 }) {
                guard valid(label), names.insert(label).inserted else { throw WidgetError("\"\(label)\" is not a unique id or name. Use 1 to 40 letters, digits, dot, dash or underscore, each once per widget.") }
            }
            guard node.isContainer || node.children == nil else { throw WidgetError("A \(node.type.rawValue) cannot hold children. Only row, col, card and callout can.") }
            do {
                try node.validateVariant()
                try node.validateRun()
                switch node.type {
                case .text where node.text?.isEmpty ?? true: throw WidgetError("A text part needs \"text\".")
                case .list where node.items == nil: throw WidgetError("A list part needs \"items\", each with a \"title\".")
                case _ where node.source != nil:
                    sources += 1
                    guard sources <= WidgetLimits.sources, let source = node.source, source.isValid, source.kind == .setting ? node.runsOnChange : node.type == .list else {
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
                    try node.validateKind()
                case .html:
                    guard let html = node.html, !html.isEmpty, html.utf8.count <= WidgetLimits.html else { throw WidgetError("An html part needs \"html\" of at most \(WidgetLimits.html) bytes. It runs without script or network.") }
                case .stat, .ring, .timeline, .callout, .steps, .rating, .sources, .choice, .heatmap, .flashcards, .date, .prompts, .timer:
                    if node.type == .timer { timers += 1 }
                    if node.type == .prompts { prompts += 1 }
                    try node.validateKind()
                case .text, .row, .col, .card, .list, .input: break
                }
            } catch let error as WidgetError { throw error.teaching(node) }
            stack += (node.children ?? []).map { ($0, depth + 1) }
        }
        guard images <= WidgetLimits.images else { throw WidgetError("The widget has \(images) images and the limit is \(WidgetLimits.images).") }
        guard timers <= WidgetLimits.timers else { throw WidgetError("The widget has \(timers) timers and the limit is \(WidgetLimits.timers). " + WidgetGuide.teaching(WidgetNode(.timer))) }
        guard prompts <= 1 else { throw WidgetError("The widget has \(prompts) prompts parts; put all the chips in one. " + WidgetGuide.teaching(WidgetNode(.prompts))) }
        let size = (try? JSONEncoder().encode(root).count) ?? .max
        guard size <= WidgetLimits.bytes else { throw WidgetError("The widget is \(size) bytes and the limit is \(WidgetLimits.bytes). Show less, then call card show again.") }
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
    /// What the card first reported, once the person has undone it with the card's Undo. The card then shows only the result of the undo, so this is what keeps the earlier claim, and the words around it, known to be superseded. Cards saved before it existed have none.
    public var reverted: String?

    public init(id: String, tree: WidgetTree, fallback: String) { self.id = id; self.tree = tree; self.fallback = fallback }

    /// What a later turn reads beside the reply's own words once the person has undone this card: that what the reply said it reported no longer holds. Nil for a card that stands.
    public var undoneNote: String? { reverted.map { "\n[Rick log: the user tapped Undo on the card for this, so it no longer holds: \($0)]\n" } }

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
                throw WidgetError("No part with id \"\(target)\" in \(id)." + (known.isEmpty ? " This widget has no ids; call card show again with ids on the parts you want to change." : " Ids here: \(known.joined(separator: ", ")).") )
            }
            root = replaced
        } else { root = node }
        let next = try WidgetTree(root: root)
        var card = WidgetCard(id: id, tree: next, fallback: Self.fallback(given, for: next))
        card.reverted = reverted
        return card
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

    /// The message a press becomes, or nil when the card has no such button. A press of a part with no `run` calls no tool: Rick reads the message like anything the user typed,
    /// and a change it leads to is classified, asked and audited by the same gate as always. Only values of this card's own fields are carried.
    /// The label and what the person typed come first; the card's own data follows the marker and is not the user's words.
    public func press(_ action: String, values: [String: String] = [:]) -> String? {
        let nodes = tree.nodes
        if let index = Self.promptIndex(action) {
            guard let title = nodes.first(where: { $0.type == .prompts })?.items.flatMap({ $0.indices.contains(index) ? $0[index].title : nil }) else { return nil }
            return "I pressed \"\(WidgetValue.clean(title, limit: WidgetLimits.promptChars))\"." + Self.untypedMarker + "action \(action) on card \(id)]"
        }
        guard let button = nodes.first(where: { $0.type == .button && $0.action == action }) else { return nil }
        let fields = Set(nodes.filter(\.isField).compactMap(\.name))
        let typed = values.filter { fields.contains($0.key) }.mapValues { WidgetValue.clean($0) }.filter { !$0.value.trimmingCharacters(in: .whitespaces).isEmpty }
        func joined(_ pairs: [String: String]) -> String { pairs.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: "; ") }
        let entered = joined(typed), card = joined((button.payload ?? [:]).filter { typed[$0.key] == nil })
        return "I pressed \"\(WidgetValue.clean(button.text ?? action, limit: WidgetLimits.promptChars))\"." + (entered.isEmpty ? "" : " " + String(entered.prefix(WidgetLimits.actionPayload)))
            + Self.untypedMarker + "action \(action) on card \(id)" + (card.isEmpty ? "" : "; " + String(card.prefix(WidgetLimits.actionPayload))) + "]"
    }

    /// The chip a `prompt.<index>` press names. Chips are not buttons, so they share one reserved action id.
    private static func promptIndex(_ action: String) -> Int? {
        guard action.hasPrefix("prompt.") else { return nil }
        let digits = action.dropFirst("prompt.".count)
        return digits.utf8.allSatisfy { (48...57).contains($0) } ? Int(digits) : nil
    }

    /// The part of a message the person wrote or chose: a press without its card data.
    public static func typedWords(_ message: String) -> String { message.components(separatedBy: untypedMarker)[0] }
}

extension WidgetNode {
    /// This part alone in words, for a view's accessibility label.
    public var summary: String { spoken(live: false).joined(separator: "\n") }

    /// The lines this part adds to a card's text form.
    fileprivate func spoken(live: Bool) -> [String] {
        switch type {
        case .text, .card: text.map { [$0] } ?? []
        case .button: text.map { ["[\($0)]" + (mode == .hold ? " (hold to confirm)" : mode == .toggle ? (value == 1 ? " (on)" : " (off)") : "")] } ?? []
        case .progress: [(text.map { "\($0) " } ?? "") + "\(Int(((value ?? 0) * 100).rounded()))%"]
        case .list: listLines(live: live)
        case .table: [(columns ?? []).joined(separator: " | ")] + (rows ?? []).prefix(8).map { $0.joined(separator: " | ") }
        case .chart: ["Chart: " + (points ?? []).prefix(8).map { "\($0.label) \($0.value.formatted())" }.joined(separator: ", ")]
        case .stat: [statLine]
        case .ring: [labeled(text, "Breakdown") + (points ?? []).prefix(8).map { "\($0.label) \(Self.number($0.value))" }.joined(separator: ", ")]
        case .timeline: [labeled(text, "Timeline") + (items ?? []).prefix(8).map { $0.title + ($0.status.map { " (\($0.rawValue))" } ?? "") }.joined(separator: ", ")]
        case .callout: text.map { [(tone.map { $0 == .neutral ? "" : "\($0.rawValue.capitalized): " } ?? "") + $0] } ?? []
        case .steps: [stepsLine]
        case .rating: [labeled(text, "Rating") + (value.map { "\(Self.number($0)) of \(Self.number(max ?? 5))" } ?? "rate out of \(Self.number(max ?? 5))")]
        case .sources: [labeled(text, "Sources") + (items ?? []).prefix(8).map { $0.title + ($0.sourceHost.map { " (\($0))" } ?? "") }.joined(separator: ", ")]
        case .choice where mode == .checks: [checklistLine]
        case .choice: [labeled(text, "Choice") + (items ?? []).prefix(12).enumerated().map { $1.title + (value == Double($0) ? " (selected)" : "") }.joined(separator: ", ") + (multi ?? (mode == .chips) ? " (pick any)" : "")]
        case .heatmap: [heatmapLine]
        case .flashcards: [prefixed("Flashcards", text) + "\(items?.count ?? 0) card\(items?.count == 1 ? "" : "s") (" + (items ?? []).prefix(3).map(\.title).joined(separator: ", ") + ")"]
        case .date: [dateLine]
        case .prompts: ["Suggestions: " + (items ?? []).map(\.title).joined(separator: " | ")]
        case .timer: [prefixed("Timer", text) + (value.map { Self.duration(Int($0)) } ?? "")]
        case .slider where mode != nil: [prefixed(mode == .stepper ? "Number" : "Range", text) + (min.flatMap { low in max.map { Self.number(low) + " to " + Self.number($0) } } ?? "")]
        case .input where mode == .amount: ["Amount: " + (text ?? "") + (unit.map { " (\($0))" } ?? "")]
        case .image where mode != nil: [pictureLine]
        case .image: [text.flatMap { $0.isEmpty ? nil : $0 } ?? symbol.map { $0.replacingOccurrences(of: ".", with: " ") } ?? "Image"]
        case .row, .col, .input, .slider, .html: []
        }
    }

    /// A gallery's or people part's first five titles, or how many there are when none is titled.
    private var pictureLine: String {
        let all = items ?? [], label = mode == .people ? "People: " : "Pictures: "
        guard all.contains(where: { !$0.title.isEmpty }) else { return label + (all.isEmpty ? "none" : "\(all.count) \(mode == .people ? (all.count == 1 ? "person" : "people") : (all.count == 1 ? "image" : "images"))") }
        return label + all.prefix(5).map(\.title).joined(separator: ", ") + (all.count > 5 ? " (+\(all.count - 5))" : "")
    }

    /// A kind's name and, when the model titled it, the title: `Timer: Tea, `.
    private func prefixed(_ label: String, _ title: String?) -> String { label + ": " + (title?.isEmpty == false ? title! + ", " : "") }

    private var checklistLine: String {
        "Checklist: " + (text?.isEmpty == false ? text! + ": " : "") + (items ?? []).prefix(12).map { $0.title + ($0.status == .complete ? " (done)" : "") }.joined(separator: ", ")
    }

    private var heatmapLine: String {
        let window = heatWindow
        var days: [WidgetDates.Day: Double] = [:]
        for point in points ?? [] {
            guard let day = WidgetDates.Day(point.label), window.map({ $0.from <= day && day <= $0.to }) ?? true else { continue }
            days[day, default: 0] += point.value
        }
        let active = days.filter { $0.value > 0 }
        guard let top = active.max(by: { $0.value != $1.value ? $0.value < $1.value : $0.key > $1.key }) else { return prefixed("Heatmap", text) + "no activity" }
        return prefixed("Heatmap", text) + "\(active.count) active day\(active.count == 1 ? "" : "s"), most on \(top.key.text) (\(Self.number(top.value)))"
    }

    private var dateLine: String {
        switch mode {
        case .strip?: return labeled(text, "Pick a day") + (from.flatMap { first in to.map { first + " to " + $0 } } ?? "the next 14 days")
        case .slots?:
            let times = (items ?? []).compactMap { item in WidgetDates.Moment(item.title).map { (key: $0.key, title: item.title) } }
            let span = times.min { $0.key < $1.key }.flatMap { first in times.max { $0.key < $1.key }.map { ", \(first.title) to \($0.title)" } } ?? ""
            return labeled(text, "Pick a time") + "\(items?.count ?? 0) slots" + span
        case .range?: return labeled(text, "Pick dates") + "pick between \(from ?? "") and \(to ?? "")" + (max.map { " (up to \(Self.number($0)) days)" } ?? "")
        default: return labeled(text, "Pick a date")
        }
    }

    private static func duration(_ seconds: Int) -> String {
        [(seconds / 3_600, "h"), (seconds % 3_600 / 60, "min"), (seconds % 60, "sec")].filter { $0.0 > 0 }.map { "\($0.0) \($0.1)" }.joined(separator: " ")
    }

    /// Numbers read the same on every device, since this text goes back to the model.
    private static func number(_ value: Double) -> String { value.formatted(.number.precision(.fractionLength(0...2)).locale(Locale(identifier: "en_US"))) }

    private func labeled(_ label: String?, _ fallback: String) -> String { (label?.isEmpty == false ? label! : fallback) + ": " }

    private var statLine: String {
        let change = delta.map { " (\($0 < 0 ? "" : "+")\(Self.number($0 * 100))%)" } ?? ""
        return labeled(text, "Stat") + Self.number(value ?? 0) + (unit.map { " " + $0 } ?? "") + change
    }

    private var stepsLine: String {
        let all = items ?? [], index = Int(value ?? 0)
        return "Step \(index + 1) of \(all.count)" + (all.indices.contains(index) ? ": " + all[index].title : "")
    }

    /// What a live list reads is for the person; the words that stand in for the card in later turns say only that it is live.
    private func listLines(live: Bool) -> [String] {
        let lines = (items ?? []).map { item in "- " + item.title + (item.detail.map { ": " + $0 } ?? "") }
        guard let source else { return lines }
        return live ? lines + liveNotes : ["[live \(source.kind.rawValue) list]"]
    }
}

extension WidgetNode.Item {
    /// The host of a source's link, or the detail the model gave when it has no usable link.
    fileprivate var sourceHost: String? { url.flatMap { URL(string: $0)?.host } ?? detail }
}

extension WidgetNode {
    /// What the new kinds must have to be drawn, worded for the model. One walk per part, O(items).
    fileprivate func validateKind() throws {
        let count = items?.count ?? 0, kind = type.rawValue
        guard [value, min, max, delta, step].allSatisfy({ $0?.isFinite ?? true }), (items ?? []).allSatisfy({ $0.value?.isFinite ?? true }), (points ?? []).allSatisfy(\.value.isFinite) else {
            throw WidgetError("A \(kind) part has a number that is not finite. Use plain numbers.")
        }
        switch type {
        case .stat:
            guard !(text?.isEmpty ?? true), value != nil else { throw WidgetError("A stat needs \"text\" (what it measures) and \"value\" (a number); \"unit\", \"delta\" (0.12 is +12%) and \"points\" are optional.") }
            guard (points?.count ?? 0) <= WidgetLimits.chartPoints else { throw WidgetError("A stat's \"points\" can have at most \(WidgetLimits.chartPoints).") }
        case .ring:
            guard let points, (1...WidgetLimits.ringPoints).contains(points.count), points.allSatisfy({ $0.value >= 0 }) else {
                throw WidgetError("A ring needs 1 to \(WidgetLimits.ringPoints) \"points\" (label and a number of 0 or more).")
            }
        case .timeline:
            guard (1...WidgetLimits.timelineItems).contains(count) else { throw WidgetError("A timeline needs 1 to \(WidgetLimits.timelineItems) \"items\", each with a \"title\" and optional \"detail\" and \"status\" (pending, current, complete, failed).") }
        case .callout:
            guard !(text?.isEmpty ?? true) else { throw WidgetError("A callout needs \"text\"; \"tone\" is neutral, success, warning, error or accent.") }
            guard symbol.map(WidgetTree.valid) ?? true else { throw WidgetError("A callout's \"symbol\" must be an SF Symbol name such as \"exclamationmark.triangle\".") }
        case .steps:
            guard (1...WidgetLimits.stepItems).contains(count) else { throw WidgetError("A steps part needs 1 to \(WidgetLimits.stepItems) \"items\" with a \"title\", and \"value\" as the current step's 0-based index.") }
            let current = value ?? 0
            guard current >= 0, current < Double(count), current.rounded() == current else { throw WidgetError("A steps part's \"value\" is the current step's index, a whole number from 0 to \(count - 1).") }
        case .rating:
            let top = max ?? 5
            guard (1...Double(WidgetLimits.ratingMax)).contains(top), top.rounded() == top else { throw WidgetError("A rating's \"max\" is a whole number from 1 to \(WidgetLimits.ratingMax); it defaults to 5.") }
            guard (value == nil && name != nil) || (0...top).contains(value ?? -1) else { throw WidgetError("A rating needs \"value\" from 0 to \"max\" (5 by default). Only a rating with a \"name\" may leave it out.") }
        case .sources:
            guard (1...WidgetLimits.sourceItems).contains(count) else { throw WidgetError("A sources part needs 1 to \(WidgetLimits.sourceItems) \"items\", each with a \"title\", an optional \"detail\" and an https \"url\".") }
            guard (items ?? []).allSatisfy({ $0.url.map(Self.secure) ?? true }) else { throw WidgetError("A source's \"url\" must be an https link with a host and no user name, at most \(WidgetLimits.sourceTarget) characters, or left out.") }
        case .choice: try validateChoice()
        case .image: try validateImage()
        case .heatmap: try validateHeatmap()
        case .flashcards: try validateFlashcards()
        case .date: try validateDate()
        case .prompts: try validatePrompts()
        case .timer: try validateTimer()
        case .text, .row, .col, .card, .list, .table, .chart, .button, .input, .slider, .progress, .html: break
        }
    }

    private static func secure(_ link: String) -> Bool {
        guard link.utf8.count <= WidgetLimits.sourceTarget, let url = URL(string: link), url.scheme?.lowercased() == "https", url.user == nil, url.password == nil else { return false }
        return !(url.host?.isEmpty ?? true)
    }
}
