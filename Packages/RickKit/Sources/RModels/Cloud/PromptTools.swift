import Foundation
import FoundationModels
import RChat

/// Tool calling for a model whose server takes no `tools` parameter: the schemas ride in the system prompt, the model writes
/// `<tool_call>{"name": ..., "arguments": ...}</tool_call>`, and results come back as `<tool_result>` in a user message.
/// It is another transport for the one selected model, never another model.
enum PromptTools {
    static let open = "<tool_call>", close = "</tool_call>"

    /// The system prompt addition that teaches the format and lists every tool. O(tools x schema size).
    static func instructions(_ definitions: [Transcript.ToolDefinition]) throws -> String {
        let listed = try definitions.map { definition -> String in
            let schema = try JSONSerialization.data(withJSONObject: Wire.schema(definition), options: [.sortedKeys, .fragmentsAllowed])
            return "<tool name=\"\(definition.name)\">\n\(definition.description)\nArguments (JSON schema): \(String(decoding: schema, as: UTF8.self))\n</tool>"
        }
        return """
        You can call tools. To call one, write exactly this, with the arguments as one JSON object:
        \(open){"name": "<tool name>", "arguments": {}}\(close)
        You may write more than one call in a reply. Stop right after the last call. Each result comes back in the next user message as <tool_result name="...">...</tool_result>.
        Call only the tools listed here. When you need no tool, answer in plain words with no tag.

        \(listed.joined(separator: "\n"))
        """
    }

    static func callText(name: String, arguments: String) -> String { "\(open){\"name\": \(quoted(name)), \"arguments\": \(arguments)}\(close)" }

    /// Names are model-chosen, so the quotes and angle brackets that would break the tag are removed.
    static func resultText(name: String, _ text: String) -> String {
        let safe = name.filter { !"\"<>".contains($0) }
        return "<tool_result name=\"\(safe)\">\n\(text)\n</tool_result>"
    }

    private static func quoted(_ text: String) -> String {
        (try? JSONSerialization.data(withJSONObject: [text], options: .fragmentsAllowed)).map { String(decoding: $0.dropFirst().dropLast(), as: UTF8.self) } ?? "\"\""
    }

    struct Call: Equatable { var name: String; var arguments: String }

    /// What reading a stream of text yields: words to show, or a call to run.
    enum Piece: Equatable { case text(String), call(Call) }

    /// A call body in the shapes models write: `{"name", "arguments"}`, `parameters`, `args`, `input`, or OpenAI's `{"function": {...}}`; a code fence around it;
    /// arguments given as a JSON string; a missing closing brace or a trailing comma. Nil when no name can be read, or the name is not one of `known`.
    static func parse(_ body: String, known: Set<String>) -> Call? {
        var text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("```") {
            text = String(text.drop { $0 != "\n" }).trimmingCharacters(in: .whitespacesAndNewlines)
            if text.hasSuffix("```") { text = String(text.dropLast(3)).trimmingCharacters(in: .whitespacesAndNewlines) }
        }
        guard let object = object(text) else { return nil }
        let function = object["function"] as? [String: Any] ?? object
        guard let name = (function["name"] ?? function["tool"] ?? function["tool_name"]) as? String, known.contains(name) else { return nil }
        var arguments = function["arguments"] ?? function["parameters"] ?? function["args"] ?? function["input"] ?? [String: Any]()
        if let string = arguments as? String { arguments = Self.object(string) ?? string }
        guard JSONSerialization.isValidJSONObject(["a": arguments]), let data = try? JSONSerialization.data(withJSONObject: arguments, options: [.sortedKeys, .fragmentsAllowed]) else { return nil }
        return Call(name: name, arguments: String(decoding: data, as: UTF8.self))
    }

    private static func object(_ text: String) -> [String: Any]? {
        func read(_ text: String) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] }
        if let found = read(text) { return found }
        var trimmed = text
        while trimmed.last == "," || trimmed.last?.isWhitespace == true { trimmed.removeLast() }
        // A cut-off body is closed with at most as many braces as it left open.
        for extra in 0...3 { if let found = read(trimmed + String(repeating: "}", count: extra)) { return found } }
        return nil
    }

    /// Reads streamed text, holding back only what could still turn into a tag, so words reach the screen as they arrive and a call never shows.
    /// O(total text) per reply: each push scans the unemitted tail once.
    struct Parser {
        let known: Set<String>
        private var buffer = ""
        private var inCall = false

        init(known: Set<String>) { self.known = known }

        mutating func push(_ text: String) -> [Piece] {
            buffer += text
            var pieces: [Piece] = []
            while true {
                if inCall {
                    guard let end = buffer.range(of: PromptTools.close, options: .caseInsensitive) else { break }
                    let body = String(buffer[..<end.lowerBound])
                    buffer = String(buffer[end.upperBound...])
                    inCall = false
                    pieces.append(PromptTools.parse(body, known: known).map(Piece.call) ?? .text(PromptTools.open + body + PromptTools.close))
                } else if let start = buffer.range(of: PromptTools.open, options: .caseInsensitive) {
                    if start.lowerBound > buffer.startIndex { pieces.append(.text(String(buffer[..<start.lowerBound]))) }
                    buffer = String(buffer[start.upperBound...])
                    inCall = true
                } else {
                    let held = Self.partialTag(buffer)
                    let safe = buffer.dropLast(held)
                    if !safe.isEmpty { pieces.append(.text(String(safe))) }
                    buffer = String(buffer.suffix(held))
                    break
                }
            }
            return pieces
        }

        /// The end of the stream: an unclosed call is read as far as it goes, and anything held back is plain text after all.
        mutating func finish() -> [Piece] {
            defer { buffer = ""; inCall = false }
            guard !buffer.isEmpty else { return [] }
            if inCall, let call = PromptTools.parse(buffer, known: known) { return [.call(call)] }
            return [.text(inCall ? PromptTools.open + buffer : buffer)]
        }

        /// True while a call is open and not closed, so a reply cut off inside one can be told from a finished one.
        var isOpen: Bool { inCall }

        /// How many trailing characters of `text` begin the opening tag.
        private static func partialTag(_ text: String) -> Int {
            let tag = PromptTools.open
            for length in stride(from: min(tag.count - 1, text.count), to: 0, by: -1) where text.suffix(length).lowercased() == tag.prefix(length) { return length }
            return 0
        }
    }
}

extension HTTPFailure {
    /// A server that takes no `tools` parameter says so in words, as a 400, 404 or 422. A complaint about one tool's schema is not this.
    var isRefusedTools: Bool {
        guard [400, 404, 422].contains(status) else { return false }
        let text = message.lowercased()
        let named = ["tools", "tool use", "tool calling", "tool call", "function calling", "functions"].contains { text.contains($0) }
        let refused = ["not support", "does not support", "doesn't support", "unsupported", "not supported", "unrecognized", "unknown field", "unknown parameter", "extra inputs are not permitted", "not allowed"].contains { text.contains($0) }
        return named && refused && !text.contains("tool_choice") && !text.contains("tools[")
    }
}
