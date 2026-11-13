import Foundation
import FoundationModels
import os

/// Counts consecutive failures per tool for one run, so a model cannot loop on a broken tool.
final class ToolFailureLedger: Sendable {
    static let limit = 3
    private let failures = OSAllocatedUnfairLock(initialState: [String: Int]())
    func isBlocked(_ tool: String) -> Bool { failures.withLock { $0[tool, default: 0] >= Self.limit } }
    func record(_ tool: String, failed: Bool) { failures.withLock { $0[tool] = failed ? $0[tool, default: 0] + 1 : nil } }

    static func failureMessage(_ tool: String, _ error: Error) -> String {
        "\(tool) failed: \(error.localizedDescription.brief(300)) Tell the user what went wrong or try a different approach. Do not repeat the same call unchanged."
    }
    static func blockedMessage(_ tool: String) -> String {
        "\(tool) failed \(limit) times in a row and is paused for this reply. Do not call it again. Explain the problem to the user."
    }
}

/// A thrown tool error ends Apple's whole response, so the model never sees it. This hands the failure back as
/// the tool's result instead. Cancellation and a user's decline still end the run.
struct RecoveringTool<Base: Tool>: Tool, SchemaVariant {
    let base: Base
    let ledger: ToolFailureLedger
    var name: String { base.name }
    var description: String { base.description }
    var parameters: GenerationSchema { base.parameters }
    var schemaVariant: Int { (base as? SchemaVariant)?.schemaVariant ?? 0 }
    var includesSchemaInInstructions: Bool { base.includesSchemaInInstructions }

    func call(arguments: Base.Arguments) async throws -> Base.Output {
        try Task.checkCancellation()
        if ledger.isBlocked(name) { return try result(ToolFailureLedger.blockedMessage(name)) }
        do {
            let output = try await base.call(arguments: arguments)
            ledger.record(name, failed: false)
            return output
        } catch is CancellationError { throw CancellationError()
        } catch ChatError.declined(let reason) { throw ChatError.declined(reason)
        } catch {
            ledger.record(name, failed: true)
            return try result(ToolFailureLedger.failureMessage(name, error), or: error)
        }
    }

    private func result(_ message: String, or error: Error? = nil) throws -> Base.Output {
        if let output = (message as? Base.Output) ?? (PictureResult(message) as? Base.Output) { return output }
        throw error ?? SoftFailure(message)
    }
}

extension RecoveringTool: ConcurrentRead where Base: ConcurrentRead {
    func runsUnasked(_ arguments: Base.Arguments) async -> Bool { await base.runsUnasked(arguments) }
}

public enum RecoveringTools {
    /// Wraps every tool with one shared ledger. Call once per run.
    public static func wrap(_ tools: [any Tool]) -> [any Tool] {
        let ledger = ToolFailureLedger()
        return tools.map { wrap($0, ledger) }
    }
    private static func wrap<T: Tool>(_ tool: T, _ ledger: ToolFailureLedger) -> any Tool { RecoveringTool(base: tool, ledger: ledger) }
}

extension String {
    package func brief(_ limit: Int) -> String { count > limit ? String(prefix(limit)) + "…" : self }
}
