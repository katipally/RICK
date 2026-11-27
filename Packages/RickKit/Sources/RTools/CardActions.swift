import Foundation
import FoundationModels
import RChat
import os

/// Runs the tool call a card's tap names, with no model turn. The tools come from `tools`, built around the trace it is given, so the call passes the same `ToolGate` as the model's:
/// classified, approved when it changes something, held to the hardline and the person's "ask every time", audited, and counted. A tool that is not in the list, or is `card`, is not run.
public struct CardActions: Sendable {
    /// What a tap did: the step to record in the chat, and the card the tool attached, if any.
    public struct Result: Sendable, Equatable {
        public var step: ToolStep
        public var card: WidgetCard?
        public init(step: ToolStep, card: WidgetCard? = nil) { self.step = step; self.card = card }
    }

    let tools: @Sendable (ToolTrace) async -> [any Tool]

    public init(tools: @escaping @Sendable (ToolTrace) async -> [any Tool]) { self.tools = tools }

    private final class Capture: Sendable {
        private struct State { var step: ToolStep?; var card: WidgetCard? }
        private let state = OSAllocatedUnfairLock(initialState: State())
        var step: ToolStep? { state.withLock { $0.step } }
        var card: WidgetCard? { state.withLock { $0.card } }

        /// The first step the call starts is the call itself; later ones belong to something it ran.
        func record(_ event: ToolStepEvent) {
            state.withLock { state in
                switch event {
                case .started(let id, let name, let argument): if state.step == nil { state.step = ToolStep(id: id, name: name, argument: argument) }
                case .finished(let id, let status, let result, let duration):
                    guard state.step?.id == id else { return }
                    state.step?.status = status; state.step?.result = result; state.step?.duration = duration
                case .child(.widget(let id, let tree, let fallback)): state.card = WidgetCard(id: id, tree: tree, fallback: fallback)
                case .child: break
                }
            }
        }
    }

    /// Runs `action`, which came in as `origin`, and says how it went. Never throws: a refusal, a decline and a failure come back as a step that is not `.done`, with the words the person reads.
    public func run(_ action: WidgetAction, origin: CallOrigin) async -> Result {
        let json = action.json
        let call = ToolStep.Call(name: action.tool, arguments: Redaction.redact(json), result: "")
        var step = ToolStep(id: ToolStep.cardActionPrefix + UUID().uuidString, name: action.tool, argument: Redaction.redact(action.summary), call: call)
        let trace = ToolTrace(), capture = Capture()
        let subscription = trace.subscribe { capture.record($0) }
        defer { trace.unsubscribe(subscription) }
        let clock = ContinuousClock.now
        var text: String
        do {
            guard action.args.isEmpty || action.json != "{}" else { throw ChatError.invalidRequest("This button's values cannot be sent.") }
            guard !WidgetAction.refused.contains(action.tool), let tool = await tools(trace).first(where: { $0.name == action.tool }) else {
                throw ChatError.invalidRequest("Rick has no tool named \(action.tool) for this button.")
            }
            text = try await SubAgentContext.$tapped.withValue(true) { try await Self.call(tool, action, origin: origin) }
            step.status = capture.step?.status ?? .done
        } catch is CancellationError {
            (text, step.status) = (String(localized: "Stopped", comment: "Result of a card button whose action was stopped"), .failed)
        } catch {
            (text, step.status) = (error.localizedDescription, .failed)
        }
        let seconds = ContinuousClock.now - clock
        step.duration = Double(seconds.components.seconds) + Double(seconds.components.attoseconds) / 1e18
        step.result = Redaction.redact(capture.step?.result.nonEmpty ?? text)
        step.call?.result = String(AppMarker.defanged(Redaction.redact(text)).prefix(4_096))
        return Result(step: step, card: capture.card)
    }

    private static func call<T: Tool>(_ tool: T, _ action: WidgetAction, origin: CallOrigin) async throws -> String {
        var json = action.json
        let arguments: T.Arguments
        do { arguments = try T.Arguments(GeneratedContent(json: json)) } catch { json = action.textJSON; arguments = try T.Arguments(GeneratedContent(json: json)) }
        let output = try await OutsideCall.run(tool.name, try GeneratedContent(json: json), origin: origin) { try await tool.call(arguments: arguments) }
        return (output as? String) ?? (output as? any ToolResultText)?.resultText ?? ""
    }
}
