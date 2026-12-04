import Foundation
import FoundationModels
import RHome

/// Every way a tool call reaches Rick other than a model's call inside a turn.
public enum CallOrigin: String, Sendable, CaseIterable {
    /// `rick mcp serve`: another app's agent calling Rick's tools.
    case mcpClient
    /// `rick tools call` and `rick app`, which any process on the Mac can run.
    case commandLine
    /// A button on a card. The model wrote the button's call, so a tap vouches for no destination in it.
    case cardTap
    /// A form in the composer, such as `/routine`.
    case composer
    /// A tool step of a routine file. Its arguments were written in the file, and what it passes along came from earlier steps, so a run vouches for no destination in them.
    case routineStep
}

/// Security invariant: "Let Rick act freely" stands in for a card only for a call a user turn's trust ledger checked, which `TurnLoop.invoke` marks
/// (`ApprovalScope.turnChecked`). Every other way in runs its call through `run` with its origin, and an approval that arrives with neither (a coding agent's
/// permission prompt, a meeting's Add button, a browser download) is treated the same way: nothing in it counts as named by the person, so an unnamed recipient
/// or file is refused, every web address asks, the pass covers nothing, an unattended run declines, and a task the call starts begins tainted.
/// A new entry point that forgets to declare itself therefore asks; it never rides the pass.
public enum OutsideCall {
    /// Runs `call`, which carries out the tool `name` with `arguments`, as a call from `origin`: checked against a ledger that holds outside content and nothing the person named.
    nonisolated(nonsending) public static func run<T>(_ name: String, _ arguments: GeneratedContent, origin: CallOrigin, _ call: nonisolated(nonsending) () async throws -> T) async throws -> T {
        let ledger = TrustLedger()
        ledger.taint()
        if let reason = ledger.violation(name, arguments) { throw ChatError.declined(reason) }
        RickLog.info("Running \(name, privacy: .public) for \(origin.rawValue, privacy: .public) with no turn's ledger")
        return try await ApprovalScope.$turnChecked.withValue(false) {
            try await ApprovalScope.$unvouched.withValue(ledger.unvouched(name, arguments)) {
                try await TrustSeed.$current.withValue(ledger.keys, operation: call)
            }
        }
    }
}
