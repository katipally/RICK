import Foundation

/// Page input for a browser Rick started itself. The ladder's `cdp` rung reaches the page through it, so the input moves neither
/// focus nor the pointer. A conformer drives only the browser it launched, on its own profile: the user's own browser is never reachable through it.
public protocol OwnBrowserInput: Sendable {
    /// The process id of the browser Rick launched, or nil when none is running.
    var processID: pid_t? { get async }
    /// Sends `input` to the page, or says why nothing was sent.
    func deliver(_ input: PageInput) async throws -> PageInputOutcome
}

public enum PageInputOutcome: Sendable, Equatable {
    case delivered
    /// Nothing was sent, so the next rung may try.
    case skipped(String)
}

/// One input to a page. Points are in window points from the window's top left, the space of a window capture.
public enum PageInput: Sendable, Equatable {
    case click(x: Double, y: Double, right: Bool, count: Int)
    case scroll(x: Double, y: Double, deltaY: Double)
    /// Types into the focused field, or into the field at the point after clicking it.
    case type(String, x: Double?, y: Double?)
    /// A key name as the desktop tool spells it, such as `RETURN` or `a`, and its modifiers in lower case.
    case key(String, modifiers: [String])

    static let tool = "cdp_input"

    var wire: [String: JSONValue] {
        func number(_ value: Double?) -> JSONValue { value.map(JSONValue.number) ?? .null }
        switch self {
        case .click(let x, let y, let right, let count): return ["kind": .string("click"), "x": number(x), "y": number(y), "right": .bool(right), "count": number(Double(count))]
        case .scroll(let x, let y, let deltaY): return ["kind": .string("scroll"), "x": number(x), "y": number(y), "delta_y": number(deltaY)]
        case .type(let text, let x, let y): return ["kind": .string("type"), "text": .string(text), "x": number(x), "y": number(y)]
        case .key(let name, let modifiers): return ["kind": .string("key"), "key": .string(name), "modifiers": .array(modifiers.map(JSONValue.string))]
        }
    }

    init?(wire: [String: JSONValue]) {
        switch wire["kind"]?.string {
        case "click":
            guard let x = wire["x"]?.double, let y = wire["y"]?.double, let count = wire["count"]?.integer else { return nil }
            self = .click(x: x, y: y, right: wire["right"] == .bool(true), count: count)
        case "scroll":
            guard let x = wire["x"]?.double, let y = wire["y"]?.double, let delta = wire["delta_y"]?.double else { return nil }
            self = .scroll(x: x, y: y, deltaY: delta)
        case "type":
            guard let text = wire["text"]?.string else { return nil }
            self = .type(text, x: wire["x"]?.double, y: wire["y"]?.double)
        case "key":
            guard let name = wire["key"]?.string else { return nil }
            self = .key(name, modifiers: wire["modifiers"]?.array?.compactMap(\.string) ?? [])
        default: return nil
        }
    }
}
