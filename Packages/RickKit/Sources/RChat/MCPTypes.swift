import Foundation

public enum JSONValue: Codable, Sendable, Equatable {
    case object([String: JSONValue]), array([JSONValue]), string(String), number(Double), bool(Bool), null
    public init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode([String: JSONValue].self) { self = .object(v) }
        else { self = .array(try c.decode([JSONValue].self)) }
    }
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }
    public subscript(_ key: String) -> JSONValue? { if case .object(let obj) = self { obj[key] } else { nil } }
    public var string: String? { if case .string(let text) = self { text } else { nil } }
    public var array: [JSONValue]? { if case .array(let values) = self { values } else { nil } }
    public var object: [String: JSONValue]? { if case .object(let values) = self { values } else { nil } }
    public var json: String { (try? String(data: JSONEncoder().encode(self), encoding: .utf8)) ?? "null" }
}

public struct MCPServerConfig: Codable, Sendable, Equatable, Identifiable {
    public enum Transport: String, Codable, Sendable { case stdio, http }
    public var id: String { name }
    public var name: String
    public var transport: Transport
    public var command: String
    public var args: [String]
    public var env: [String: String]
    public var url: String
    public var headers: [String: String]
    public var protocolVersion: String
    public var enabled: Bool

    public init(name: String, transport: Transport, command: String = "", args: [String] = [],
                env: [String: String] = [:], url: String = "", headers: [String: String] = [:],
                protocolVersion: String = "2025-11-25", enabled: Bool = true) {
        self.name = name; self.transport = transport; self.command = command; self.args = args
        self.env = env; self.url = url; self.headers = headers; self.protocolVersion = protocolVersion; self.enabled = enabled
    }

    public func validate() throws {
        guard name.range(of: "^[A-Za-z0-9_-]{1,64}$", options: .regularExpression) != nil else { throw ChatError.invalidRequest("MCP names use 1–64 letters, numbers, underscores, or hyphens.") }
        guard ["2025-03-26", "2025-06-18", "2025-11-25", "2026-07-28"].contains(protocolVersion) else { throw ChatError.invalidRequest("Unsupported MCP protocol version.") }
        guard env.keys.allSatisfy({ $0.range(of: "^[A-Za-z_][A-Za-z0-9_]*$", options: .regularExpression) != nil }) else { throw ChatError.invalidRequest("MCP environment variable names are invalid.") }
        if transport == .stdio {
            guard !command.isEmpty, !command.contains("\n"), args.count <= 100 else { throw ChatError.invalidRequest("A stdio MCP needs a command and at most 100 arguments.") }
        } else {
            guard let endpoint = URL(string: url), let host = endpoint.host, endpoint.user == nil, endpoint.password == nil,
                  endpoint.fragment == nil, endpoint.scheme == "https" || (endpoint.scheme == "http" && ["localhost", "127.0.0.1", "[::1]", "::1"].contains(host)) else {
                throw ChatError.invalidRequest("Use an HTTPS MCP URL, or HTTP on localhost. Put authentication in headers rather than the URL.")
            }
            let reserved = ["content-type", "accept", "mcp-protocol-version", "mcp-session-id", "mcp-method", "mcp-name", "host", "content-length"]
            guard headers.allSatisfy({ !reserved.contains($0.key.lowercased()) && $0.key.range(of: "^[A-Za-z0-9-]+$", options: .regularExpression) != nil && !$0.value.contains("\n") && !$0.value.contains("\r") }) else { throw ChatError.invalidRequest("MCP headers contain an invalid or reserved field or newline.") }
        }
    }

    /// Accept common mcpServers JSON without shell-parsing command strings.
    public static func importJSON(_ text: String, allowEmpty: Bool = false) throws -> [MCPServerConfig] {
        guard text.utf8.count <= 131072, let data = text.data(using: .utf8),
              let servers = try JSONDecoder().decode(JSONValue.self, from: data)["mcpServers"]?.object,
              !servers.isEmpty || allowEmpty, servers.count <= 30 else { throw ChatError.invalidRequest("Paste a JSON object containing 1–30 mcpServers entries.") }
        return try servers.sorted { $0.key < $1.key }.map { name, entry in
            func strings(_ key: String) throws -> [String: String] {
                guard let raw = entry[key] else { return [:] }
                guard let object = raw.object, object.values.allSatisfy({ $0.string != nil }) else { throw ChatError.invalidRequest("\(key) must contain string values.") }
                return object.mapValues { $0.string! }
            }
            let command = entry["command"]?.string ?? ""
            let url = entry["url"]?.string ?? ""
            guard command.isEmpty != url.isEmpty else { throw ChatError.invalidRequest("Each MCP needs exactly one command or URL.") }
            guard entry["args"] == nil || entry["args"]?.array != nil else { throw ChatError.invalidRequest("MCP args must be an array of strings.") }
            let rawArgs = entry["args"]?.array ?? []
            guard rawArgs.allSatisfy({ $0.string != nil }) else { throw ChatError.invalidRequest("MCP arguments must be strings.") }
            let server = MCPServerConfig(name: name, transport: command.isEmpty ? .http : .stdio,
                command: command, args: rawArgs.map { $0.string! }, env: try strings("env"), url: url,
                headers: try strings("headers"), protocolVersion: entry["protocolVersion"]?.string ?? "2025-11-25",
                enabled: entry["enabled"] != .bool(false) && entry["disabled"] != .bool(true))
            try server.validate()
            return server
        }
    }
}

extension MCPServerConfig {
    /// The `mcp.json` document: the `mcpServers` shape that `importJSON` accepts.
    public static func fileData(_ servers: [MCPServerConfig]) throws -> Data {
        let entries = Dictionary(uniqueKeysWithValues: servers.map { server -> (String, JSONValue) in
            var entry: [String: JSONValue] = ["protocolVersion": .string(server.protocolVersion)]
            if server.transport == .stdio {
                entry["command"] = .string(server.command)
                if !server.args.isEmpty { entry["args"] = .array(server.args.map { .string($0) }) }
                if !server.env.isEmpty { entry["env"] = .object(server.env.mapValues { .string($0) }) }
            } else {
                entry["url"] = .string(server.url)
                if !server.headers.isEmpty { entry["headers"] = .object(server.headers.mapValues { .string($0) }) }
            }
            if !server.enabled { entry["enabled"] = .bool(false) }
            return (server.name, .object(entry))
        })
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(JSONValue.object(["mcpServers": .object(entries)]))
    }

    public static func decodeFile(_ data: Data) throws -> [MCPServerConfig] {
        try importJSON(String(decoding: data, as: UTF8.self), allowEmpty: true)
    }
}

public struct MCPToolInfo: Sendable, Equatable, Identifiable {
    public var id: String { name }
    public let name: String
    public let description: String
    public let schema: JSONValue
    public init(name: String, description: String, schema: JSONValue) { self.name = name; self.description = description; self.schema = schema }
}

enum MCPWire {
    static func response(_ value: JSONValue, id: String) throws -> JSONValue? {
        guard value["jsonrpc"]?.string == "2.0", value["id"]?.string == id else { return nil }
        if let error = value["error"] { throw ChatError.invalidRequest("MCP error: \(error["message"]?.string ?? "Request failed")") }
        guard let result = value["result"] else { throw ChatError.invalidRequest("MCP response is missing its result.") }
        guard result["resultType"] == nil || result["resultType"]?.string == "complete" else {
            throw ChatError.invalidRequest("This MCP needs interactive elicitation or an unsupported result type. Complete that step in the service and retry.")
        }
        return result
    }
}

/// Check common structural constraints before approval. Servers remain the
/// authority for advanced JSON Schema constraints and tool-specific semantics.
enum MCPInput {
    static func validate(_ value: JSONValue, schema: JSONValue, path: String = "arguments", depth: Int = 0) throws {
        guard depth < 16 else { throw ChatError.invalidRequest("MCP arguments are too deeply nested.") }
        if let choices = schema["enum"]?.array, !choices.contains(value) {
            throw ChatError.invalidRequest("\(path) must match one of the tool's allowed values.")
        }
        let types = schema["type"]?.array?.compactMap(\.string) ?? schema["type"]?.string.map { [$0] } ?? []
        let type: String
        switch value {
        case .object: type = "object"
        case .array: type = "array"
        case .string: type = "string"
        case .bool: type = "boolean"
        case .null: type = "null"
        case .number(let number): type = number.rounded() == number ? "integer" : "number"
        }
        if !types.isEmpty, !types.contains(type), !(type == "integer" && types.contains("number")) {
            throw ChatError.invalidRequest("\(path) has the wrong type; expected \(types.joined(separator: " or ")).")
        }
        if let object = value.object {
            for key in schema["required"]?.array?.compactMap(\.string) ?? [] where object[key] == nil {
                throw ChatError.invalidRequest("MCP arguments are missing required field \(path).\(key). Read the tool schema and include its requested value.")
            }
            let properties = schema["properties"]?.object ?? [:]
            for (key, item) in object {
                if let child = properties[key] { try validate(item, schema: child, path: path + "." + key, depth: depth + 1) }
                else if schema["additionalProperties"] == .bool(false) {
                    throw ChatError.invalidRequest("\(path).\(key) is not an allowed tool argument.")
                }
            }
        } else if let array = value.array, let items = schema["items"], items.object != nil {
            guard array.count <= 1000 else { throw ChatError.invalidRequest("MCP argument arrays are limited to 1,000 items.") }
            for item in array { try validate(item, schema: items, path: path + "[]", depth: depth + 1) }
        }
    }
}
