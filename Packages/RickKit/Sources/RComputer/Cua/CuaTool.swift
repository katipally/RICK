import Foundation
import FoundationModels
import RChat
import RMCP

/// Runs before a call reaches the driver. Throw to refuse it; the error is what the model reads.
public typealias CuaGate = @Sendable (_ tool: String, _ arguments: JSONValue) async throws -> Void

/// A refusal the gate makes that the model reads as the driver's own: a verdict with `effect` refused and this `code`, not an error.
public struct CuaRefusal: Error, Sendable {
    public let code: String
    public let message: String
    public init(code: String, message: String) { self.code = code; self.message = message }
}

/// Runs after a call that passed its gate, with the driver's result, or nil when the call failed or was cancelled.
public typealias CuaAfter = @Sendable (_ tool: String, _ arguments: JSONValue, _ result: JSONValue?) async -> Void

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
    private let after: CuaAfter

    init(entry: CuaToolCatalog.Entry, session: String, host: CuaDriverHost, gate: @escaping CuaGate, after: @escaping CuaAfter) throws {
        var visible = entry.schema.object ?? [:]
        var properties = visible["properties"]?.object ?? [:]
        takesSession = properties.removeValue(forKey: "session") != nil
        visible["properties"] = .object(properties)
        visible["required"] = .array((visible["required"]?.array ?? []).filter { $0 != .string("session") })
        schema = .object(visible)
        parameters = try MCPSchema.generationSchema(name: entry.name, schema: schema)
        schemaVariant = schema.hashValue
        name = entry.name; description = entry.description
        self.session = session; self.host = host; self.gate = gate; self.after = after
    }

    public func call(arguments: GeneratedContent) async throws -> PictureResult {
        let sent = try MCPSchema.arguments(from: arguments, schema: schema)
        do { return CuaRender.picture(try await run(sent)) } catch let refusal as CuaRefusal { return CuaRender.refusal(refusal) }
    }

    /// One call through the gate to the driver, for the model's calls and for Rick's own replay alike. Throws `CuaRefusal` when the gate refuses.
    func run(_ arguments: JSONValue) async throws -> JSONValue {
        var sent = arguments.object ?? [:]
        sent["session"] = nil
        let asked = JSONValue.object(sent)
        try await gate(name, asked)
        if takesSession, !session.isEmpty { sent["session"] = .string(session) }
        let result: JSONValue
        do { result = try await host.call(name: name, arguments: .object(sent)) }
        catch { await after(name, asked, nil); throw error }
        await after(name, asked, result)
        return result
    }

    /// An observation tool always observes. `run_steps` observes only when every step is an observation or a wait or check with no action.
    public func isObservation(_ arguments: GeneratedContent) -> Bool {
        if CuaToolNames.observation.contains(name) { return true }
        guard name == "run_steps", let steps = (try? MCPSchema.arguments(from: arguments, schema: schema))?["steps"]?.array, !steps.isEmpty else { return false }
        return steps.allSatisfy { step in
            guard let step = step.object else { return false }
            let tool = step["tool"]?.string ?? step.keys.first { CuaToolNames.all.contains($0) }
            return tool.map(CuaToolNames.observation.contains) ?? true
        }
    }

    /// Whether the call changes only what is on screen; see `CuaToolNames.navigates`.
    public func navigates(_ arguments: GeneratedContent) -> Bool {
        CuaToolNames.navigates(name, (try? MCPSchema.arguments(from: arguments, schema: schema))?.object ?? [:])
    }

    /// What the loop treats as a read: an observation, and a scroll, which changes nothing the person stored.
    public func isReadOnly(_ arguments: GeneratedContent) -> Bool { name == "scroll" || isObservation(arguments) }
}
