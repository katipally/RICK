import Foundation
import FoundationModels
import RChat
import RMCP

/// Runs before a call reaches the driver. Throw to refuse it; the error is what the model reads. Returns the arguments to send, which may add what the call left implicit.
public typealias DriverGate = @Sendable (_ tool: String, _ arguments: JSONValue) async throws -> JSONValue

/// A refusal the gate makes that the model reads as the driver's own: a verdict with `effect` refused and this `code`, not an error.
public struct DriverRefusal: Error, Sendable {
    public let code: String
    public let message: String
    public init(code: String, message: String) { self.code = code; self.message = message }
}

/// Runs after a call that passed its gate, with the driver's result, or nil when the call failed or was cancelled.
public typealias DriverAfter = @Sendable (_ tool: String, _ arguments: JSONValue, _ result: JSONValue?) async -> Void

/// Runs on the result of a call that passed its gate and worked, with the arguments the gate let through, and returns the result the model reads. It may add what Rick learned of the call; it never changes the verdict.
public typealias DriverRefine = @Sendable (_ tool: String, _ arguments: JSONValue, _ result: JSONValue) async -> JSONValue

/// The pid and window_id the host knows an element token's snapshot to be of, for a call that left them implicit. Empty when the call has no token it has read.
public typealias DriverLocate = @Sendable (_ arguments: JSONValue) async -> [String: JSONValue]

/// The line a call is shown as while it runs, such as "Clicking New page in Notion". It reads the host's knowledge of the call's app and control, and changes nothing.
public typealias DriverDescribe = @Sendable (_ tool: String, _ arguments: JSONValue) async -> String

/// One driver tool, passed through as the driver describes it. The model never sees `session`: the owner's label goes on every call that takes one.
public struct DriverTool: Tool, SchemaVariant, ReadOnlyCall, ScreenCall {
    public typealias Arguments = GeneratedContent
    public typealias Output = PictureResult
    public let name: String
    public let description: String
    public let parameters: GenerationSchema
    public let schemaVariant: Int
    private let schema: JSONValue
    private let takesSession: Bool
    private let session: String
    private let host: DriverHost
    private let gate: DriverGate
    private let after: DriverAfter
    private let refine: DriverRefine
    private let trace: ToolTrace
    private let describe: DriverDescribe
    private let locate: DriverLocate

    init(entry: DriverToolCatalog.Entry, session: String, host: DriverHost, gate: @escaping DriverGate, after: @escaping DriverAfter, refine: @escaping DriverRefine = { _, _, result in result }, trace: ToolTrace, describe: @escaping DriverDescribe, locate: @escaping DriverLocate = { _ in [:] }) throws {
        var visible = entry.schema.object ?? [:]
        var properties = visible["properties"]?.object ?? [:]
        takesSession = properties.removeValue(forKey: "session") != nil
        visible["properties"] = .object(properties)
        visible["required"] = .array((visible["required"]?.array ?? []).filter { $0 != .string("session") })
        schema = .object(visible)
        parameters = try MCPSchema.generationSchema(name: entry.name, schema: schema)
        schemaVariant = schema.hashValue
        name = entry.name; description = entry.description
        self.session = session; self.host = host; self.gate = gate; self.after = after; self.refine = refine; self.trace = trace; self.describe = describe; self.locate = locate
    }

    /// The call is a step from the moment it starts, before the gate can refuse it, so the pill names a refused or failed call too.
    public func call(arguments: GeneratedContent) async throws -> PictureResult {
        let sent = try MCPSchema.arguments(from: arguments, schema: schema)
        let step = trace.begin(name, await describe(name, sent))
        let result: JSONValue
        do { result = try await run(sent) }
        catch let refusal as DriverRefusal {
            trace.end(step, .failed, refusal.message)
            return DriverRender.refusal(refusal)
        } catch {
            let status: ToolStep.Status = if case ChatError.declined = error { .denied } else if error is CancellationError { .cancelled } else { .failed }
            trace.end(step, status, error.localizedDescription)
            if status == .failed { NotificationCenter.default.post(name: ComputerPermissions.stepFailed, object: nil) }
            throw error
        }
        let verdict = DriverRender.fields(of: result)
        if verdict["error_code"]?.string == "screen_locked", let line = await host.onLocked?() {
            trace.end(step, .failed, line)
            return DriverRender.verdict(effect: verdict["effect"]?.string ?? "failed", summary: line, code: "screen_locked")
        }
        let failed = ["failed", "refused"].contains(verdict["effect"]?.string)
        if failed { NotificationCenter.default.post(name: ComputerPermissions.stepFailed, object: nil) }
        trace.end(step, failed ? .failed : .done, verdict["summary"]?.string ?? "")
        return DriverRender.picture(result)
    }

    /// One call through the gate to the driver, for the model's calls and for Rick's own replay alike. Throws `DriverRefusal` when the gate refuses.
    func run(_ arguments: JSONValue) async throws -> JSONValue {
        var fields = arguments.object ?? [:]
        fields["session"] = nil
        let asked = JSONValue.object(fields)
        var (gated, result) = try await dispatch(name, asked, takesSession: takesSession)
        if let retried = try await raisedAndRetried(asked, gated, result) { (gated, result) = retried }
        result = DriverRender.succeeded(result) ? await refine(name, gated, result) : result
        return name == "launch_app" ? await waitingForWindow(launch: result) : result
    }

    /// One call through the gate and the driver. Returns the arguments the gate let through, without the session, beside the driver's result.
    private func dispatch(_ tool: String, _ asked: JSONValue, takesSession: Bool) async throws -> (gated: JSONValue, result: JSONValue) {
        let gated = try await gate(tool, asked)
        var sent = gated.object ?? asked.object ?? [:]
        if takesSession, !session.isEmpty { sent["session"] = .string(session) }
        let result: JSONValue, arguments = JSONValue.object(sent)
        do { result = try await Takeover.shared.watching(tool) { try await host.call(name: tool, arguments: arguments) } }
        catch { await after(tool, asked, nil); throw error }
        await after(tool, asked, result)
        return (gated, result)
    }

    private static let occluded: Set<String> = ["background_occluded", "target_occluded"]

    /// A call another window covered, which the model left to go in the background: raise its window, from the call's pid and window_id or the ones its element token's snapshot was read of, and send the call again, once, each through the same gate as any call of the model's, so the budget,
    /// the approvals and the audit log see both. Nil when the call was no such refusal, or the raise or the retry did not work, and the first result stands. Cancellation passes through.
    private func raisedAndRetried(_ asked: JSONValue, _ gated: JSONValue, _ result: JSONValue) async throws -> (gated: JSONValue, result: JSONValue)? {
        guard let code = DriverRender.fields(of: result)["error_code"]?.string, Self.occluded.contains(code), gated["delivery_mode"]?.string != "foreground" else { return nil }
        let known = await locate(gated)
        guard let pid = gated["pid"] ?? known["pid"] else { return nil }
        var raise: [String: JSONValue] = ["pid": pid]
        raise["window_id"] = gated["window_id"] ?? known["window_id"]
        do {
            guard DriverRender.succeeded(try await dispatch("bring_to_front", .object(raise), takesSession: true).result) else { return nil }
            let retry = try await dispatch(name, asked, takesSession: takesSession)
            return DriverRender.succeeded(retry.result) ? (retry.gated, DriverRender.noting("Rick raised the window and retried.", in: retry.result)) : nil
        } catch is CancellationError { throw CancellationError() }
        catch { return nil }
    }

    private static let launchWait = Duration.seconds(20)

    /// A launch answers before a cold app has drawn a window, and a model that reads an app with none gives up. Poll the app's windows, which needs no token, until one is on screen, then say so in the result.
    private func waitingForWindow(launch: JSONValue) async -> JSONValue {
        guard launch["isError"] != .bool(true), let pid = launch["structuredContent"]?["pid"]?.int else { return launch }
        func ready(_ windows: [JSONValue]?) -> Int? { windows?.first { $0["layer"]?.int == 0 && $0["is_on_screen"] == .bool(true) }?["window_id"]?.int }
        var arguments: [String: JSONValue] = ["pid": .number(Double(pid))]
        if !session.isEmpty { arguments["session"] = .string(session) }
        let deadline = ContinuousClock.now + Self.launchWait
        var window = ready(launch["structuredContent"]?["windows"]?.array)
        while window == nil, ContinuousClock.now < deadline {
            window = ready((try? await host.call(name: "list_windows", arguments: .object(arguments)))?["structuredContent"]?["windows"]?.array)
            guard window == nil else { break }
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return launch }
        }
        let note = window.map { "ready window_id \($0)" } ?? "no window yet after \(Self.launchWait.components.seconds)s; app may still be loading: wait and re-read, do not give up"
        var result = launch.object ?? [:]
        result["content"] = .array((launch["content"]?.array ?? []) + [.object(["type": .string("text"), "text": .string(note)])])
        return .object(result)
    }

    /// An observation tool always observes. `run_steps` observes only when every step is an observation or a wait or check with no action.
    public func isObservation(_ arguments: GeneratedContent) -> Bool {
        if DriverToolNames.observation.contains(name) { return true }
        guard name == "run_steps", let steps = (try? MCPSchema.arguments(from: arguments, schema: schema))?["steps"]?.array, !steps.isEmpty else { return false }
        return steps.allSatisfy { step in
            guard let step = step.object else { return false }
            let tool = step["tool"]?.string ?? step.keys.first { DriverToolNames.all.contains($0) }
            return tool.map(DriverToolNames.observation.contains) ?? true
        }
    }

    /// Whether the call changes only what is on screen; see `DriverToolNames.navigates`.
    public func navigates(_ arguments: GeneratedContent) -> Bool {
        DriverToolNames.navigates(name, (try? MCPSchema.arguments(from: arguments, schema: schema))?.object ?? [:])
    }

    /// What the loop treats as a read: an observation, and a scroll, which changes nothing the person stored.
    public func isReadOnly(_ arguments: GeneratedContent) -> Bool { name == "scroll" || isObservation(arguments) }
}
