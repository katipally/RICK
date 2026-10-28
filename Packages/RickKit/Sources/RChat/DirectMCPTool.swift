import Foundation
import FoundationModels

/// Maps the JSON Schema subset MCP tools use onto a FoundationModels runtime schema, and model output back to JSON.
/// Supported: object (properties, required), string, number, integer, boolean, string enum, array, nesting, description.
/// Anything else becomes a string the model fills with JSON text, which `coerce` parses back.
enum MCPSchema {
    enum Kind: Equatable { case object, array, string, number, integer, boolean, choice([String]), fallback }
    static let maxDepth = 6

    static func kind(_ schema: JSONValue, depth: Int = 0) -> Kind {
        guard depth < maxDepth else { return .fallback }
        if let choices = schema["enum"]?.array {
            let strings = choices.compactMap(\.string)
            return !strings.isEmpty && strings.count == choices.count ? .choice(strings) : .fallback
        }
        let types = (schema["type"]?.array?.compactMap(\.string) ?? schema["type"]?.string.map { [$0] } ?? []).filter { $0 != "null" }
        switch types.count == 1 ? types[0] : (types.isEmpty && schema["properties"] != nil ? "object" : "") {
        case "object": return schema["properties"]?.object?.isEmpty == false ? .object : .fallback
        case "array": return schema["items"]?.object != nil ? .array : .fallback
        case "string": return .string
        case "number": return .number
        case "integer": return .integer
        case "boolean": return .boolean
        default: return .fallback
        }
    }

    /// The root is always an object; a tool without declared properties takes none.
    static func generationSchema(name: String, schema: JSONValue) throws -> GenerationSchema {
        let root = kind(schema) == .object ? dynamic(schema, name: name, depth: 0)
            : DynamicGenerationSchema(name: name, properties: [])
        return try GenerationSchema(root: root, dependencies: [])
    }

    private static func dynamic(_ schema: JSONValue, name: String, depth: Int) -> DynamicGenerationSchema {
        switch kind(schema, depth: depth) {
        case .object:
            let required = Set(schema["required"]?.array?.compactMap(\.string) ?? [])
            let properties = schema["properties"]?.object ?? [:]
            let keys = properties.keys.sorted { (required.contains($0) ? 0 : 1, $0) < (required.contains($1) ? 0 : 1, $1) }
            return DynamicGenerationSchema(name: name, description: schema["description"]?.string, properties: keys.map { key in
                let child = properties[key] ?? .null
                let note = kind(child, depth: depth + 1) == .fallback ? "JSON value written as text" : nil
                return .init(name: key, description: [child["description"]?.string, note].compactMap { $0 }.joined(separator: ". ").nilIfEmpty,
                             schema: dynamic(child, name: "\(name).\(key)", depth: depth + 1), isOptional: !required.contains(key))
            })
        case .array: return DynamicGenerationSchema(arrayOf: dynamic(schema["items"] ?? .null, name: name + "[]", depth: depth + 1))
        case .choice(let values): return DynamicGenerationSchema(name: name, anyOf: values)
        case .number: return DynamicGenerationSchema(type: Double.self)
        case .integer: return DynamicGenerationSchema(type: Int.self)
        case .boolean: return DynamicGenerationSchema(type: Bool.self)
        case .string, .fallback: return DynamicGenerationSchema(type: String.self)
        }
    }

    static func arguments(from content: GeneratedContent, schema: JSONValue) throws -> JSONValue {
        let raw = try JSONDecoder().decode(JSONValue.self, from: Data(content.jsonString.utf8))
        return coerce(raw, schema: schema, depth: 0)
    }

    private static func coerce(_ value: JSONValue, schema: JSONValue, depth: Int) -> JSONValue {
        switch kind(schema, depth: depth) {
        case .object:
            let properties = schema["properties"]?.object ?? [:]
            return .object((value.object ?? [:]).reduce(into: [:]) { result, entry in
                result[entry.key] = properties[entry.key].map { coerce(entry.value, schema: $0, depth: depth + 1) } ?? entry.value
            })
        case .array:
            return .array((value.array ?? []).map { coerce($0, schema: schema["items"] ?? .null, depth: depth + 1) })
        case .fallback:
            let allowsString = schema["type"] == .string("string") || schema["type"]?.array?.contains(.string("string")) == true
            guard case .string(let text) = value, !allowsString,
                  let parsed = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) else { return value }
            return parsed
        default: return value
        }
    }
}

private extension String { var nilIfEmpty: String? { isEmpty ? nil : self } }

/// One MCP tool exposed to the model with its real argument schema, so small models fill fields instead of writing JSON text.
public struct DirectMCPTool: Tool {
    public typealias Arguments = GeneratedContent
    public let name: String
    public let description: String
    public let parameters: GenerationSchema
    private let server: String
    private let info: MCPToolInfo
    private let registry: MCPRegistry
    private let budget: MCPCallBudget
    private let approve: ComputerUseSession.Approval
    private let trace: ToolTrace

    /// Nil when the tool's schema cannot be expressed; it stays reachable through the meta-tools.
    init?(name: String, server: String, info: MCPToolInfo, registry: MCPRegistry, budget: MCPCallBudget,
          approve: @escaping ComputerUseSession.Approval, trace: ToolTrace) {
        guard let parameters = try? MCPSchema.generationSchema(name: name, schema: info.schema) else { return nil }
        self.name = name; self.server = server; self.info = info; self.parameters = parameters
        self.description = "[\(server)] " + String(info.description.split(whereSeparator: \.isNewline).joined(separator: " ").prefix(200))
        self.registry = registry; self.budget = budget; self.approve = approve; self.trace = trace
    }

    public func call(arguments: GeneratedContent) async throws -> String {
        try await trace.run(name, "\(server)/\(info.name)", summary: { $0 }) {
            try Task.checkCancellation(); try await budget.consume()
            let value = try MCPSchema.arguments(from: arguments, schema: info.schema)
            return try await callMCP(registry: registry, approve: approve, server: server, tool: info.name, arguments: value, display: value.json)
        }
    }
}

extension SkillMCPPlan {
    /// Collisions after sanitizing get a numeric suffix. The `mcp_` prefix keeps names clear of built-in tools.
    public func directTools(registry: MCPRegistry, budget: MCPCallBudget, approve: @escaping ComputerUseSession.Approval,
                            trace: ToolTrace) -> [DirectMCPTool] {
        var used: Set<String> = []
        return tools.compactMap { selection in
            let base = String("mcp_\(selection.server)_\(selection.info.name)".map { $0.isASCII && ($0.isLetter || $0.isNumber) || $0 == "_" ? $0 : "_" }.prefix(60))
            var name = base; var n = 2
            while !used.insert(name).inserted { name = "\(base)_\(n)"; n += 1 }
            return DirectMCPTool(name: name, server: selection.server, info: selection.info, registry: registry, budget: budget, approve: approve, trace: trace)
        }
    }
}
