import Foundation
import FoundationModels
import RChat
import RMCP

/// Runs before a call reaches the driver. Throw to refuse it; the error is what the model reads.
public typealias CuaGate = @Sendable (_ tool: String, _ arguments: JSONValue) async throws -> Void

/// One cua-driver tool, passed through as the driver describes it. The model never sees `session`: the owner's label goes on every call that takes one.
public struct CuaTool: Tool, SchemaVariant, ReadOnlyCall, ScreenCall {
    public typealias Arguments = GeneratedContent
    public typealias Output = PictureResult
    public let name: String
    public let description: String
    public let parameters: GenerationSchema
    public let schemaVariant: Int
    private let schema: JSONValue
    private let takesSession: Bool
    private let session: String
    private let host: CuaDriverHost
    private let gate: CuaGate

    init(entry: CuaToolCatalog.Entry, session: String, host: CuaDriverHost, gate: @escaping CuaGate) throws {
        var visible = entry.schema.object ?? [:]
        var properties = visible["properties"]?.object ?? [:]
        takesSession = properties.removeValue(forKey: "session") != nil
        visible["properties"] = .object(properties)
        visible["required"] = .array((visible["required"]?.array ?? []).filter { $0 != .string("session") })
        schema = .object(visible)
        parameters = try MCPSchema.generationSchema(name: entry.name, schema: schema)
        schemaVariant = schema.hashValue
        name = entry.name; description = entry.description
        self.session = session; self.host = host; self.gate = gate
    }

    public func call(arguments: GeneratedContent) async throws -> PictureResult {
        var sent = try MCPSchema.arguments(from: arguments, schema: schema).object ?? [:]
        sent["session"] = nil
        try await gate(name, .object(sent))
        if takesSession, !session.isEmpty { sent["session"] = .string(session) }
        return CuaRender.picture(try await host.call(name: name, arguments: .object(sent)))
    }

    /// An observation tool always reads. `run_steps` reads only when every step is an observation or a wait or check with no action.
    public func isReadOnly(_ arguments: GeneratedContent) -> Bool {
        if CuaToolNames.observation.contains(name) { return true }
        guard name == "run_steps", let steps = (try? MCPSchema.arguments(from: arguments, schema: schema))?["steps"]?.array, !steps.isEmpty else { return false }
        return steps.allSatisfy { step in
            guard let step = step.object else { return false }
            let tool = step["tool"]?.string ?? step.keys.first { CuaToolNames.all.contains($0) }
            return tool.map(CuaToolNames.observation.contains) ?? true
        }
    }
}
