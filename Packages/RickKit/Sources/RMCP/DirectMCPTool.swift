import Foundation
import FoundationModels
import RChat

/// Text from an external server that reaches the model or an approval prompt.
package enum MCPText {
    static func isPlain(_ text: String, max: Int = .max) -> Bool {
        !text.isEmpty && text.count <= max && !text.unicodeScalars.contains(where: isBreaking)
    }

    /// One capped line: control characters and line breaks become spaces so server text cannot start a new section.
    package static func line(_ text: String, limit: Int) -> String {
        let flat = String(String.UnicodeScalarView(text.unicodeScalars.prefix(limit * 4).map { isBreaking($0) ? " " : $0 }))
        return String(flat.split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ").prefix(limit))
    }

    private static func isBreaking(_ scalar: Unicode.Scalar) -> Bool {
        [.control, .format, .lineSeparator, .paragraphSeparator].contains(scalar.properties.generalCategory)
    }
}

/// Maps the JSON Schema subset MCP tools use onto a FoundationModels runtime schema, and model output back to JSON.
/// Supported: object (properties, required), string, number, integer, boolean, string enum, array, nesting, description.
/// Anything else becomes a string the model fills with JSON text, which `coerce` parses back.
/// Work is O(schema size, at most the 1 MB the connection accepts). Depth is capped at `maxDepth`, `$ref` is never followed
/// (a bare reference has no type and becomes text), and a decoded JSON tree has no cycles. Objects with more than
/// `maxProperties` fields, enums with more than `maxChoices` values, and names or values with control characters become text.
package enum MCPSchema {
    enum Kind: Equatable { case object, array, string, number, integer, boolean, choice([String]), fallback }
    static let maxDepth = 6, maxProperties = 24, maxChoices = 32, maxNote = 200

    static func kind(_ schema: JSONValue, depth: Int = 0) -> Kind {
        guard depth < maxDepth else { return .fallback }
        if let choices = schema["enum"]?.array {
            let strings = choices.compactMap(\.string)
            return !strings.isEmpty && strings.count == choices.count && strings.count <= maxChoices
                && strings.allSatisfy({ MCPText.isPlain($0, max: 64) }) ? .choice(strings) : .fallback
        }
        let types = (schema["type"]?.array?.compactMap(\.string) ?? schema["type"]?.string.map { [$0] } ?? []).filter { $0 != "null" }
        switch types.count == 1 ? types[0] : (types.isEmpty && schema["properties"] != nil ? "object" : "") {
        case "object":
            guard let properties = schema["properties"]?.object, !properties.isEmpty, properties.count <= maxProperties,
                  properties.keys.allSatisfy({ MCPText.isPlain($0, max: 64) }) else { return .fallback }
            return .object
        case "array": return schema["items"]?.object != nil ? .array : .fallback
        case "string": return .string
        case "number": return .number
        case "integer": return .integer
        case "boolean": return .boolean
        default: return .fallback
        }
    }

    /// The root is always an object; a tool without declared properties takes none.
    /// Declared properties that cannot be shown as fields throw, which leaves the tool to the meta-tools.
    package static func generationSchema(name: String, schema: JSONValue) throws -> GenerationSchema {
        let expressible = kind(schema) == .object
        if !expressible, schema["properties"]?.object?.isEmpty == false { throw ChatError.invalidRequest("Tool arguments are too large to list as fields.") }
        let root = expressible ? dynamic(schema, name: name, depth: 0) : DynamicGenerationSchema(name: name, properties: [])
        return try GenerationSchema(root: root, dependencies: [])
    }

    private static func dynamic(_ schema: JSONValue, name: String, depth: Int) -> DynamicGenerationSchema {
        switch kind(schema, depth: depth) {
        case .object:
            let required = Set(schema["required"]?.array?.compactMap(\.string) ?? [])
            let properties = schema["properties"]?.object ?? [:]
            let keys = properties.keys.sorted { (required.contains($0) ? 0 : 1, $0) < (required.contains($1) ? 0 : 1, $1) }
            return DynamicGenerationSchema(name: name, description: schema["description"]?.string.map { MCPText.line($0, limit: maxNote) }?.nilIfEmpty, properties: keys.map { key in
                let child = properties[key] ?? .null
                let note = kind(child, depth: depth + 1) == .fallback ? "JSON value written as text" : nil
                return .init(name: key, description: [child["description"]?.string.map { MCPText.line($0, limit: maxNote) }, note].compactMap { $0 }.joined(separator: ". ").nilIfEmpty,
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

    package static func arguments(from content: GeneratedContent, schema: JSONValue) throws -> JSONValue {
        let raw = try JSONDecoder().decode(JSONValue.self, from: Data(content.jsonString.utf8))
        return coerce(raw, schema: schema, depth: 0)
    }

    /// A string the schema accepts stays a string, so "007" or a 20-digit id is never turned into a number.
    private static func keepsText(_ text: String, _ schema: JSONValue, depth: Int = 0) -> Bool {
        guard depth < maxDepth else { return false }
        if schema["enum"]?.array?.contains(.string(text)) == true || schema["type"] == .string("string") || schema["type"]?.array?.contains(.string("string")) == true { return true }
        return ["anyOf", "oneOf"].contains { key in schema[key]?.array?.contains { keepsText(text, $0, depth: depth + 1) } == true }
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
            guard case .string(let text) = value, !keepsText(text, schema),
                  let parsed = try? JSONDecoder().decode(JSONValue.self, from: Data(text.utf8)) else { return value }
            return parsed
        default: return value
        }
    }
}

private extension String { var nilIfEmpty: String? { isEmpty ? nil : self } }

/// One MCP tool exposed to the model with its real argument schema, so small models fill fields instead of writing JSON text.
public struct DirectMCPTool: Tool, SchemaVariant {
    public typealias Arguments = GeneratedContent
    public let name: String
    public let description: String
    public let parameters: GenerationSchema
    public let schemaVariant: Int
    private let server: String
    private let info: MCPToolInfo
    private let registry: MCPRegistry
    private let budget: MCPCallBudget
    private let approve: ApprovalPrompt
    private let trace: ToolTrace
    private let results: ResultBudget

    /// Nil when the tool's schema cannot be expressed; it is not offered.
    init?(name: String, server: String, info: MCPToolInfo, registry: MCPRegistry, budget: MCPCallBudget,
          approve: @escaping ApprovalPrompt, trace: ToolTrace, results: ResultBudget = .fallback) {
        guard let parameters = try? MCPSchema.generationSchema(name: name, schema: info.schema) else { return nil }
        self.name = name; self.server = server; self.info = info; self.parameters = parameters; schemaVariant = info.schema.hashValue
        self.description = "[\(server)] " + MCPText.line(info.description, limit: MCPSchema.maxNote)
        self.registry = registry; self.budget = budget; self.approve = approve; self.trace = trace; self.results = results
    }

    public func call(arguments: GeneratedContent) async throws -> String {
        try await trace.run(name, "\(server)/\(info.name)", summary: { $0 }) {
            try Task.checkCancellation(); try await budget.authorize(server); try await budget.consume()
            let value = try MCPSchema.arguments(from: arguments, schema: info.schema)
            return try await callMCP(registry: registry, approve: approve, server: server, tool: info.name, arguments: value, display: value.json, results: results)
        }
    }
}

extension SkillMCPPlan {
    /// Collisions after sanitizing get a numeric suffix. The `mcp_` prefix keeps names clear of built-in tools.
    public func directTools(registry: MCPRegistry, budget: MCPCallBudget, approve: @escaping ApprovalPrompt,
                            trace: ToolTrace, results: ResultBudget = .fallback) -> [DirectMCPTool] {
        var used: Set<String> = []
        return tools.compactMap { selection in
            let base = String("mcp_\(selection.server)_\(selection.info.name)".map { $0.isASCII && ($0.isLetter || $0.isNumber) || $0 == "_" ? $0 : "_" }.prefix(60))
            var name = base; var n = 2
            while !used.insert(name).inserted { name = "\(base)_\(n)"; n += 1 }
            return DirectMCPTool(name: name, server: selection.server, info: selection.info, registry: registry, budget: budget, approve: approve, trace: trace, results: results)
        }
    }
}

extension MCPRegistry {
    /// The tools of `servers` whose name or description holds a word of `query`, as real tools, at most `limit`. A server that cannot list its tools is skipped. O(tools of the servers).
    public func directTools(matching query: String, servers: [String], limit: Int = 3, budget: MCPCallBudget, approve: @escaping ApprovalPrompt, trace: ToolTrace, results: ResultBudget = .fallback) async -> [DirectMCPTool] {
        let words = query.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        var found: [DirectMCPTool] = []
        for server in servers {
            guard let infos = try? await tools(server: server) else { continue }
            for info in infos where words.isEmpty || words.contains(where: { server.lowercased().contains($0) || info.name.lowercased().contains($0) || info.description.lowercased().contains($0) }) {
                let name = String("mcp_\(server)_\(info.name)".map { $0.isASCII && ($0.isLetter || $0.isNumber) || $0 == "_" ? $0 : "_" }.prefix(60))
                if let tool = DirectMCPTool(name: name, server: server, info: info, registry: self, budget: budget, approve: approve, trace: trace, results: results) { found.append(tool) }
                if found.count == limit { return found }
            }
        }
        return found
    }
}
