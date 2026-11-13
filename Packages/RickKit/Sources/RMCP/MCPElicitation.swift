import Foundation
import RChat

public enum MCPElicitReply: Sendable, Equatable { case accept([String: JSONValue]), decline, cancel }

/// Shows an elicitation to the person and returns their answer. The app supplies one; without it Rick does not declare the capability.
public typealias MCPElicit = @MainActor @Sendable (MCPElicitation) async -> MCPElicitReply

/// A form-mode `elicitation/create` request: a flat object of primitive fields (string, number, integer, boolean, single-select enum).
/// Everything the server wrote is flattened to capped lines, and `prompt.source` names the server, so it cannot pass as Rick or as an instruction.
/// Answers are checked against the field constraints here, then against the whole schema before they are sent.
public struct MCPElicitation: Sendable, Equatable {
    public let prompt: FormPrompt
    let schema: JSONValue
    private let rules: [String: Rule]

    private struct Rule: Equatable, Sendable {
        var type: String, format: String?, choices: [String] = [], minLength: Int? = nil, maxLength: Int? = nil, minimum: Double? = nil, maximum: Double? = nil
    }
    static let maxFields = 20, maxText = 4096

    public init(server: String, account: String = "", params: JSONValue) throws {
        guard params["mode"] == nil || params["mode"]?.string == "form" else { throw ChatError.invalidRequest("Only form elicitation is supported.") }
        guard let schema = params["requestedSchema"], schema["type"]?.string == "object", let properties = schema["properties"]?.object,
              !properties.isEmpty, properties.count <= Self.maxFields else { throw ChatError.invalidRequest("The elicitation schema is not a short flat object.") }
        let required = Set(schema["required"]?.array?.compactMap(\.string) ?? [])
        var rules: [String: Rule] = [:], fields: [FormPrompt.Field] = []
        for (name, spec) in properties.sorted(by: { $0.key < $1.key }) {
            guard MCPText.isPlain(name, max: 64), let type = spec["type"]?.string else { throw ChatError.invalidRequest("The elicitation has a field Rick cannot show.") }
            let title = MCPText.line(spec["title"]?.string ?? name, limit: 80), detail = MCPText.line(spec["description"]?.string ?? "", limit: 300)
            var rule = Rule(type: type, format: spec["format"]?.string)
            let kind: FormPrompt.Field.Kind
            let choices = Self.choices(spec)
            switch type {
            case "string" where !choices.isEmpty:
                kind = .choice(choices.map { FormPrompt.Choice(value: $0.value, title: MCPText.line($0.title, limit: 80)) }); rule.choices = choices.map(\.value)
            case "string":
                kind = .text; rule.minLength = spec["minLength"].flatMap(Self.integer); rule.maxLength = spec["maxLength"].flatMap(Self.integer)
            case "number", "integer":
                kind = .number; rule.minimum = spec["minimum"].flatMap(Self.double); rule.maximum = spec["maximum"].flatMap(Self.double)
            case "boolean": kind = .toggle
            default: throw ChatError.invalidRequest("The elicitation asks for a kind of value Rick does not support.")
            }
            rules[name] = rule
            fields.append(FormPrompt.Field(id: name, title: title, detail: detail, required: required.contains(name), kind: kind, initial: Self.initial(spec["default"], kind: kind)))
        }
        let who = account.isEmpty ? server : "\(server) (\(account))"
        prompt = FormPrompt(source: who, message: MCPText.line(params["message"]?.string ?? "", limit: 1000), fields: fields)
        self.schema = schema; self.rules = rules
    }

    private static func choices(_ spec: JSONValue) -> [(value: String, title: String)] {
        if let options = spec["oneOf"]?.array { return options.prefix(64).compactMap { option in option["const"]?.string.map { ($0, option["title"]?.string ?? $0) } } }
        return spec["enum"]?.array?.prefix(64).compactMap { $0.string.map { ($0, $0) } } ?? []
    }

    private static func double(_ value: JSONValue) -> Double? { if case .number(let number) = value { number } else { nil } }
    private static func integer(_ value: JSONValue) -> Int? { double(value).flatMap { $0.isFinite && abs($0) < 1e9 ? Int($0) : nil } }

    private static func initial(_ value: JSONValue?, kind: FormPrompt.Field.Kind) -> String {
        switch (value, kind) {
        case (.string(let text)?, .text), (.string(let text)?, .choice): String(text.prefix(maxText))
        case (.number(let number)?, .number): number.rounded() == number && abs(number) < 1e15 ? String(Int(number)) : String(number)
        case (.bool(let flag)?, .toggle): String(flag)
        default: ""
        }
    }

    /// The answer itself when every value fits its field, else nil. For a reply that did not come through the form.
    func checked(_ answer: [String: JSONValue]) -> [String: JSONValue]? {
        var inputs: [String: String] = [:]
        for (name, value) in answer {
            switch value {
            case .string(let text): inputs[name] = text
            case .bool(let flag): inputs[name] = String(flag)
            case .number(let number): inputs[name] = number.rounded() == number && abs(number) < 1e15 ? String(Int(number)) : String(number)
            default: return nil
            }
        }
        guard Set(inputs.keys).isSubset(of: rules.keys), let content = try? content(from: inputs), content == answer else { return nil }
        return content
    }

    /// What is wrong with the typed values, in a sentence for the person, or nil when they fit.
    public func problem(with inputs: [String: String]) -> String? {
        do { _ = try content(from: inputs); return nil } catch { return error.localizedDescription }
    }

    /// The values to send. An optional field left empty is left out, so the server applies its own default.
    public func content(from inputs: [String: String]) throws -> [String: JSONValue] {
        var content: [String: JSONValue] = [:]
        for field in prompt.fields {
            guard let rule = rules[field.id] else { continue }
            let text = inputs[field.id] ?? ""
            if rule.type == "boolean" {
                guard text == "true" || text == "false" else { if field.required { throw Self.invalid("\(field.title) needs a choice.") }; continue }
                content[field.id] = .bool(text == "true"); continue
            }
            if text.isEmpty { if field.required { throw Self.invalid("\(field.title) is required.") }; continue }
            switch rule.type {
            case "number", "integer":
                guard let number = Double(text.trimmingCharacters(in: .whitespaces)), number.isFinite else { throw Self.invalid("\(field.title) must be a number.") }
                if rule.type == "integer", number.rounded() != number { throw Self.invalid("\(field.title) must be a whole number.") }
                if let low = rule.minimum, number < low { throw Self.invalid("\(field.title) must be at least \(low.formatted()).") }
                if let high = rule.maximum, number > high { throw Self.invalid("\(field.title) must be at most \(high.formatted()).") }
                content[field.id] = .number(number)
            default:
                if !rule.choices.isEmpty { guard rule.choices.contains(text) else { throw Self.invalid("\(field.title) must be one of the choices.") } }
                else {
                    guard text.count <= min(rule.maxLength ?? Self.maxText, Self.maxText) else { throw Self.invalid("\(field.title) is too long.") }
                    if let low = rule.minLength, text.count < low { throw Self.invalid("\(field.title) must be at least \(low) characters.") }
                    if let format = rule.format, !Self.matches(text, format: format) { throw Self.invalid("\(field.title) must be a valid \(format).") }
                }
                content[field.id] = .string(text)
            }
        }
        try MCPInput.validate(.object(content), schema: schema, path: "answer")
        return content
    }

    private static func invalid(_ message: String) -> ChatError { .invalidRequest(message) }

    private static func matches(_ text: String, format: String) -> Bool {
        let formatter = ISO8601DateFormatter()
        switch format {
        case "email": return text.range(of: #"^[^@\s]+@[^@\s]+\.[^@\s]+$"#, options: .regularExpression) != nil
        case "uri": return URL(string: text)?.scheme?.isEmpty == false
        case "date": formatter.formatOptions = [.withFullDate]; return formatter.date(from: text) != nil
        case "date-time":
            if formatter.date(from: text) != nil { return true }
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return formatter.date(from: text) != nil
        default: return true
        }
    }
}
