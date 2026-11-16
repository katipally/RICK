import Foundation
import RHome

/// A tool call a card part runs when the person taps it, with no model turn in between. It goes through the same gate as the model's own call:
/// classified, asked about when it changes something, held to the hardline and audited. A card can name any tool except `refused`, and gains nothing a model call lacks.
public struct WidgetAction: Codable, Sendable, Equatable {
    public enum Value: Codable, Sendable, Equatable, ExpressibleByStringLiteral, ExpressibleByFloatLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral {
        case text(String), number(Double), flag(Bool)

        public init(stringLiteral value: String) { self = .text(value) }
        public init(floatLiteral value: Double) { self = .number(value) }
        public init(integerLiteral value: Int) { self = .number(Double(value)) }
        public init(booleanLiteral value: Bool) { self = .flag(value) }

        public init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let flag = try? c.decode(Bool.self) { self = .flag(flag) }
            else if let number = try? c.decode(Double.self) { self = .number(number) }
            else { self = .text(try c.decode(String.self)) }
        }

        public func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            switch self {
            case .text(let text): try c.encode(text)
            case .number(let number): try c.encode(number)
            case .flag(let flag): try c.encode(flag)
            }
        }

        fileprivate var size: Int { if case .text(let text) = self { text.utf8.count } else { 8 } }
        fileprivate var words: String {
            switch self {
            case .text(let text): text
            case .number(let number): number.formatted(.number.precision(.fractionLength(0...2)).locale(Locale(identifier: "en_US")))
            case .flag(let flag): flag ? "on" : "off"
            }
        }
    }

    /// Where an argument holds this text, the part's own value goes: a toggle's on or off, a stepper's number, a choice's picked title.
    public static let valueToken = "$value"
    public static let argumentLimit = 12
    /// A press that built more cards by itself would be a model-free loop of them.
    public static let refused: Set<String> = ["card"]

    public var tool: String
    public var args: [String: Value]

    public init(tool: String, args: [String: Value] = [:]) { self.tool = tool; self.args = args }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        tool = try c.decode(String.self, forKey: .tool)
        args = try c.decodeIfPresent([String: Value].self, forKey: .args) ?? [:]
    }

    /// The arguments as the JSON object a tool decodes.
    public var json: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? String(decoding: encoder.encode(args), as: UTF8.self)) ?? "{}"
    }

    /// `json` with every value as text, for a tool whose argument takes text where a toggle or a stepper supplies a flag or a number. A number keeps every digit, so the retry is the same call.
    public var textJSON: String {
        WidgetAction(tool: tool, args: args.mapValues { value in
            switch value {
            case .text: value
            case .number(let number): .text(number.rounded() == number && abs(number) < 1e15 ? String(Int64(number)) : String(number))
            case .flag(let flag): .text(flag ? "true" : "false")
            }
        }).json
    }

    /// The call in words, such as `system action=volume value=30`, for a step row and the model's history.
    public var summary: String {
        ([tool] + args.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value.words)" }).joined(separator: " ")
    }

    var takesValue: Bool { args.values.contains(.text(Self.valueToken)) }

    /// This call with the part's value in the arguments that ask for it.
    func resolved(_ value: Value?) -> WidgetAction {
        guard let value else { return self }
        return WidgetAction(tool: tool, args: args.mapValues { $0 == .text(Self.valueToken) ? value : $0 })
    }

    func redacted() -> WidgetAction {
        WidgetAction(tool: tool, args: args.mapValues { if case .text(let text) = $0 { .text(WidgetNode.redact(text)) } else { $0 } })
    }

    /// Worded for the model that wrote it. `field` is whether the part supplies a value: a toggle, a stepper or a choice does, a button or an undo does not.
    func validate(_ role: String, field: Bool) throws {
        guard WidgetTree.valid(tool), !Self.refused.contains(tool) else { throw WidgetError("A \(role) names a tool of 1 to 40 letters, digits, dot, dash or underscore, and not \(Self.refused.sorted().joined(separator: ", ")).") }
        guard args.count <= Self.argumentLimit, args.keys.allSatisfy(WidgetTree.valid) else { throw WidgetError("A \(role)'s \"args\" has at most \(Self.argumentLimit) fields named with letters, digits, dot, dash or underscore.") }
        let size = args.reduce(0) { $0 + $1.key.utf8.count + $1.value.size }
        guard size <= WidgetLimits.actionPayload else { throw WidgetError("A \(role)'s \"args\" is \(size) bytes and the limit is \(WidgetLimits.actionPayload).") }
        guard takesValue == field else {
            throw WidgetError(field ? "A part with a value needs \"\(Self.valueToken)\" as the argument that takes it." : "Only a toggle, a stepper or a single choice takes \"\(Self.valueToken)\"; a \(role) here runs as written.")
        }
    }
}

extension WidgetNode {
    /// What a press or a change names this part by: a button's action id, or a field's name.
    public var runKey: String? { type == .button ? action : name }

    /// When a button goes away, or nil when it stays.
    public var expiry: Date? { type == .button ? to.flatMap { WidgetDates.Moment($0)?.instant } : nil }

    /// A field that runs its action the moment it changes, taking its value: a toggle, a stepper, or a choice that picks one.
    var runsOnChange: Bool {
        switch type {
        case .button: mode == .toggle
        case .slider: mode == .stepper
        case .choice: !(mode == .checks || (multi ?? (mode == .chips)))
        default: false
        }
    }

    func validateRun() throws {
        guard run != nil || undo != nil else { return }
        guard let run else { throw WidgetError("An \"undo\" needs a \"run\" to undo.") }
        guard type == .button || runsOnChange else { throw WidgetError("Only a button, a toggle, a stepper or a choice that picks one can have \"run\".") }
        try run.validate("run", field: runsOnChange)
        try undo?.validate("undo", field: false)
    }

    /// A field's value as the action takes it: a toggle's flag, a stepper's number, a choice's title.
    func argument(from text: String?) -> WidgetAction.Value? {
        guard let text else { return nil }
        switch type {
        case .button: return .flag(text == "true" || text == "1")
        case .slider: return Double(text).flatMap { $0.isFinite ? .number($0) : nil }
        default: return .text(text)
        }
    }
}

extension WidgetCard {
    /// A part's tap, ready to run: the action with the part's value in it, the call that reverses it, and the words for the tap.
    public struct Run: Sendable, Equatable {
        public var key: String
        public var action: WidgetAction
        public var undo: WidgetAction?
        public var label: String
        /// When the part goes away, so a tap that arrives after it is refused instead of run.
        public var expiry: Date?
        public init(key: String, action: WidgetAction, undo: WidgetAction? = nil, label: String, expiry: Date? = nil) { self.key = key; self.action = action; self.undo = undo; self.label = label; self.expiry = expiry }
    }

    /// The run of the part named `key`, a button's action id or a field's name, or nil when no part has one. `value` is the field's value as its part holds it.
    public func run(_ key: String, value: String? = nil) -> Run? {
        guard let node = tree.nodes.first(where: { $0.run != nil && $0.runKey == key }), let run = node.run else { return nil }
        let taken = node.runsOnChange ? node.argument(from: value) : nil
        guard !node.runsOnChange || taken != nil else { return nil }
        return Run(key: key, action: run.resolved(taken), undo: node.undo, label: WidgetValue.clean(node.text ?? key, limit: WidgetLimits.promptChars), expiry: node.expiry)
    }
}

extension WidgetTree {
    /// Seconds an undo button stays after the change it reverses.
    public static let undoWindow: TimeInterval = 60

    /// A result in a line, such as "Dark mode on", with an Undo button that runs `undo` for `undoWindow` seconds when one is given.
    /// Pass it to `ToolGate.attach` so a tool's change shows as a card with no model call.
    public static func notice(_ text: String, tone: WidgetNode.Tone = .success, undo: WidgetAction? = nil, now: Date = .now) throws -> WidgetTree {
        var callout = WidgetNode(.callout, text: String(text.prefix(WidgetLimits.valueChars)))
        callout.tone = tone
        if let undo {
            var button = WidgetNode(.button, text: String(localized: "Undo", bundle: .module, comment: "Button on a card that reverses the change the card reports"))
            button.action = "undo"
            button.run = undo
            button.to = WidgetDates.string(from: now.addingTimeInterval(undoWindow))
            callout.children = [button]
        }
        return try WidgetTree(root: callout)
    }

    /// How much room the card needs, in lines of text: a row is as tall as its tallest part, everything else stacks. A part that cannot be small, such as a chart, a table or a picture, counts as more than any pill can hold.
    public var weight: Int { Self.weight(of: root) }

    /// Whether the card is small enough to act on in the pill: at most `compactWeight` lines and `compactNodes` parts, however many tools or kinds made it.
    public var isCompact: Bool { weight <= Self.compactWeight && nodes.count <= Self.compactNodes }

    public static let compactWeight = 4, compactNodes = 12
    private static let tall = 100

    private static func weight(of node: WidgetNode) -> Int {
        let kids = node.children ?? []
        let own: Int
        switch node.type {
        case .text: own = 1 + (node.text?.count ?? 0) / 60
        case .card: own = node.text == nil ? 0 : 1
        case .row, .col: own = 0
        case .button, .input, .slider, .progress, .stat, .rating, .steps, .prompts, .timer, .callout: own = 1
        case .choice: own = node.mode == .segments ? 1 : 1 + (node.items?.count ?? 0)
        case .list: own = node.source == nil ? (node.items?.count ?? 0) : WidgetLimits.sourceItems
        case .sources: own = node.items?.count ?? 0
        case .table: own = 1 + (node.rows?.count ?? 0)
        case .image where node.mode == nil: own = 1
        case .image, .chart, .html, .ring, .timeline, .heatmap, .flashcards, .date: own = tall
        }
        return node.type == .row ? kids.map(weight(of:)).max() ?? 0 : own + kids.reduce(0) { $0 + weight(of: $1) }
    }
}
