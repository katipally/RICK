import Foundation
import FoundationModels
import os

/// A tool that holds the turn's kept values, so the turn loop can fill `{{name}}` references and record results without seeing inside the tool.
public protocol ValueCarrying: Tool {
    var values: TurnValues { get }
}

/// Text kept under a name for one turn, so a page read in one app can reach another without the model retyping it.
/// The turn loop fills `{{name}}` into the arguments of every later call. A value is data: it fills an argument and is never shown to the model as instructions.
public final class TurnValues: Sendable {
    /// Per value, the same as an app command's largest argument, so a kept value always fits one. Over ten kept names a turn is a plan that wants a file.
    public static let maxValue = 10_000, maxCount = 8
    static var reference: Regex<(Substring, Substring)> { /\{\{([A-Za-z0-9_\-]{1,32})\}\}/ }

    private struct State { var named: [String: String] = [:], last = "" }
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    /// What the most recent tool call returned, for `keep` without text. Concurrent reads finish in any order; `keep` itself runs after them.
    func record(result: String) { state.withLock { $0.last = result } }

    /// Saves `text`, or the last result when nil, under `name`. Throws a short reason the model can act on; nothing is truncated.
    public func keep(_ name: String, text: String?) throws -> Int {
        guard name.wholeMatch(of: /[A-Za-z0-9_\-]{1,32}/) != nil else { throw ChatError.invalidRequest("A name is 1 to 32 letters, digits, - or _.") }
        return try state.withLock { state in
            let value = text ?? state.last
            guard !value.isEmpty else { throw ChatError.invalidRequest("There is no earlier result to keep. Pass text, or call keep right after the tool that read it.") }
            guard value.count <= Self.maxValue else { throw ChatError.invalidRequest("That is \(value.count) characters; a kept value holds at most \(Self.maxValue). Keep it in parts.") }
            guard state.named[name] != nil || state.named.count < Self.maxCount else { throw ChatError.invalidRequest("\(Self.maxCount) values are kept already. Reuse one of: \(state.named.keys.sorted().joined(separator: ", ")).") }
            state.named[name] = value
            return value.count
        }
    }

    /// `arguments` with each `{{name}}` of a kept value replaced, in one pass over every string; a value is never searched again. Names nothing keeps stay as typed and come back in `unknown`.
    /// A string called `argumentsJSON` holds JSON text, so a value goes in escaped. O(length of the arguments plus the values filled in).
    func resolve(_ arguments: GeneratedContent) -> (arguments: GeneratedContent, unknown: [String]) {
        let json = arguments.jsonString
        guard json.contains("{{") else { return (arguments, []) }
        let named = state.withLock { $0.named }
        var unknown = Set<String>(), filled = false
        func fill(_ text: String, escaped: Bool) -> String {
            text.replacing(Self.reference) { match in
                guard let value = named[String(match.output.1)] else { unknown.insert(String(match.output.1)); return String(match.output.0) }
                filled = true
                return escaped ? Self.escape(value) : value
            }
        }
        func walk(_ node: Any, key: String? = nil) -> Any {
            switch node {
            case let text as String: fill(text, escaped: key == "argumentsJSON")
            case let list as [Any]: list.map { walk($0) }
            case let object as [String: Any]: object.reduce(into: [String: Any]()) { $0[$1.key] = walk($1.value, key: $1.key) }
            default: node
            }
        }
        guard let parsed = try? JSONSerialization.jsonObject(with: Data(json.utf8)) else { return (arguments, []) }
        let rebuilt = walk(parsed)
        guard filled, let data = try? JSONSerialization.data(withJSONObject: rebuilt), let content = try? GeneratedContent(json: String(decoding: data, as: UTF8.self)) else { return (arguments, unknown.sorted()) }
        return (content, unknown.sorted())
    }

    private static func escape(_ text: String) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: [text]) else { return text }
        return String(decoding: data.dropFirst(2).dropLast(2), as: UTF8.self)
    }
}
