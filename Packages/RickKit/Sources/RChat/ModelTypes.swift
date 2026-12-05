import Foundation
import RHome
import os

public struct ModelRequest: Sendable {
    public var system: String
    public var messages: [NeutralMessage]
    public var maxTokens: Int
    /// Facts that change between turns, such as the time. They ride with the latest user message because
    /// anything in `system` precedes the tool schemas and would force the whole prompt to be read again.
    public var turnContext: String
    /// Limits for this turn, or nil for the defaults.
    public var budget: TurnBudget?
    /// Whether the turn takes the long limits (`TurnBudget.lengthen`) once it uses the computer, an app or automation, or opens a plan. Unset, a turn with no budget of its own does and one with a set budget does not.
    public var lengthens: Bool {
        get { lengthening ?? (budget == nil) }
        set { lengthening = newValue }
    }
    private var lengthening: Bool?
    /// Whether a loop the model ignores a warning about ends the turn. See `TurnSource.haltsOnLoop`; the safe default is to end it.
    public var haltsOnLoop = true
    /// Where a local turn keeps the summary it wrote for the start of this conversation, so the next turn reuses it.
    public var folds: FoldMemory?
    /// The conversation has sat idle past the life of the provider's prompt cache, so folding its older turns now costs no cached prefix.
    public var foldsEarly = false
    /// The task this turn runs for, named in the log lines of its model rounds and its spoken reply.
    public var turnID: String?
    /// Set for a task a turn started, so its trust ledger begins from the starting turn instead of the brief.
    public var trust: TrustSeed?
    /// What the turn may spend in tokens. It applies only on a model billed per token (`LocalBackend.metered`).
    public var allowance: TokenAllowance?
    public init(system: String = "", messages: [NeutralMessage], maxTokens: Int = 512, turnContext: String = "", folds: FoldMemory? = nil, turnID: String? = nil) {
        self.system = system; self.messages = messages; self.maxTokens = maxTokens; self.turnContext = turnContext; self.folds = folds; self.turnID = turnID
    }
}

/// The oldest `turns` user turns of a conversation as one summary, written when they stopped fitting the model's context.
struct ContextFold: Sendable {
    var turns: Int
    var summary: String
    /// The context limit it was written for.
    var limit: Int
    /// How many of those turns the conversation no longer holds, because it was read back from the store past them. The summary stands in for them whatever the limit.
    var carried = 0
    /// Whether the folded turns held outside content, so the summary counts as outside content too.
    var outside = true
}

/// A conversation's fold as the store keeps it, so a relaunch starts from the summary and not from the whole conversation.
public struct FoldSnapshot: Codable, Sendable, Equatable {
    public var summary: String
    public var turns: Int
    public var limit: Int
    /// The ids of the tool outputs shortened to a stub.
    public var pruned: [String]
    /// Whether the folded turns held outside content. Nil, as a fold saved before this was recorded reads, counts as true.
    public var outside: Bool?
    public init(summary: String, turns: Int, limit: Int, pruned: [String], outside: Bool? = nil) { self.summary = summary; self.turns = turns; self.limit = limit; self.pruned = pruned; self.outside = outside }
}

/// The newest fold of one conversation, and the tool outputs it pruned. Folding is an extra model call and a new summary breaks the cached prompt prefix,
/// so a turn that has to fold writes it here and every later turn starts from the same summary text. The messages stay whole;
/// only what a local model reads is shortened. The owner of the conversation resets it when the conversation changes.
public final class FoldMemory: Sendable {
    private let fold: OSAllocatedUnfairLock<ContextFold?>
    private let stubbed: OSAllocatedUnfairLock<Set<String>>
    private let save: (@Sendable (FoldSnapshot) -> Void)?
    /// `restored` is a fold read from the store, whose turns the conversation no longer holds. `save` is told of every change once there is a fold.
    public init(restoring restored: FoldSnapshot? = nil, save: (@Sendable (FoldSnapshot) -> Void)? = nil) {
        fold = .init(initialState: restored.map { ContextFold(turns: $0.turns, summary: $0.summary, limit: $0.limit, carried: $0.turns, outside: $0.outside ?? true) })
        stubbed = .init(initialState: Set(restored?.pruned ?? []))
        self.save = save
    }
    var current: ContextFold? { fold.withLock { $0 } }
    /// The ids of the tool outputs a request shortened to a stub. They are never expanded again, so the bytes after a prune repeat in every later request.
    var pruned: Set<String> { stubbed.withLock { $0 } }
    func remember(pruned ids: some Sequence<String>) {
        let added = Set(ids)
        let grew = stubbed.withLock { held -> Bool in
            let before = held.count
            held.formUnion(added)
            return held.count != before
        }
        if grew { saveCurrent() }
    }
    /// What the folded turns said, or nil before the first fold.
    public var summary: String? { current?.summary }
    /// `keepingPruned` limits the remembered prune ids to outputs a later request can still hold, so they do not outlive the folded turns they belonged to.
    func remember(_ value: ContextFold, keepingPruned: Set<String>? = nil) {
        fold.withLock { $0 = value }
        if let keepingPruned { stubbed.withLock { $0.formIntersection(keepingPruned) } }
        saveCurrent()
    }
    public func reset() { fold.withLock { $0 = nil }; stubbed.withLock { $0 = [] } }

    private func saveCurrent() {
        guard let save, let held = current else { return }
        save(FoldSnapshot(summary: held.summary, turns: held.turns, limit: held.limit, pruned: pruned.sorted(), outside: held.outside))
    }
}

/// What `--model` asks for, for one run: `apple`, `pcc`, or a provider with an optional model id, such as `anthropic:claude-opus-5-5`.
/// It replaces the selected model for that run alone and never changes the selection, so the app reads `route` and `model` with `SelectedModel(setting:)`. It grants nothing: consent and keys still decide.
public struct ModelArgument: Sendable, Equatable {
    /// Provider names `--model` accepts besides `apple` and `pcc`. A test keeps this equal to `CloudProvider`.
    public static let providers = ["anthropic", "google", "openai", "minimax", "openrouter", "custom"]
    /// What `--model` takes, in words, for the error a bad value gets.
    public static var usage: String {
        let named = providers.map { "\($0)[:ID]" }
        return "--model takes apple, pcc, \(named.dropLast().joined(separator: ", ")) or \(named.last ?? "")."
    }
    public let route: String
    public let model: String?

    public init?(_ text: String) {
        let parts = text.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard let route = parts.first, parts.count == 1 ? ["apple", "pcc"].contains(route) || Self.providers.contains(route) : Self.providers.contains(route),
              parts.count == 1 || (!parts[1].isEmpty && parts[1].allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || ".-_".contains($0)) }) else { return nil }
        self.route = route
        model = parts.count == 2 ? parts[1] : nil
    }
}

public enum StopReason: Sendable, Equatable { case endTurn, maxTokens }
public enum ModelStreamEvent: Sendable, Equatable {
    case textSnapshot(String)
    case thinkingSnapshot(String)
    case toolStep(ToolStepEvent)
    /// One model-called tool's full arguments and result for the turn's record. It changes nothing the person sees.
    case toolDetail(id: String, name: String, arguments: String, result: String, status: ToolCallStatus? = nil)
    case contextTrimmed
    /// An entry the turn added to the model's transcript, in order, for the replay a later turn repeats. A steered message and the first prompt are left out: they are messages of their own.
    case recorded(Replay.Entry)
    /// What the model was sent can no longer be replayed byte for byte, such as a text over the replay limit or a picture too large to keep, so the reply replays from its text.
    case unrecorded
    /// Messages the person sent during the turn, now part of the conversation. The reply continues after them.
    case steered(String)
    /// A quiet line for the person, such as a watchdog giving up on a tool.
    case notice(String)
    /// The model that is answering, as a message row records it. Sent at the start of every model round, always the one model the person selected.
    case answered(model: String, provider: String)
    /// A model round failed in a way worth another try. The next round starts after `delay`.
    case retrying(attempt: Int, delay: Duration, reason: String)
    /// Sent once before `turnStats`: how the turn ended, as the reply stated it and the tools bore out.
    case outcome(TurnOutcome)
    /// Sent once before `stop`: the model rounds the turn took and the limit that ended it, if any.
    case turnStats(rounds: Int, limit: TurnLimit?, usage: TurnUsage? = nil)
    case stop(StopReason)
}
public protocol ChatModel: Sendable {
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error>
    /// Returns once the work behind `stream` has unwound, which can lag a consumer that cancelled.
    func finished() async
}
public extension ChatModel {
    func finished() async {}
}
/// An error that means the person said no, so the agent stops instead of retrying.
public protocol PersonRefusal: Error { var refusedByPerson: Bool { get } }
public extension Error {
    var isRefusal: Bool { if case .declined? = self as? ChatError { true } else { (self as? any PersonRefusal)?.refusedByPerson == true } }
}
public enum ChatError: Error, LocalizedError, Equatable {
    case unavailable(String)
    /// The `String` is English for the model; `user` is the localized twin for Settings, where one exists.
    case invalidRequest(String, user: String? = nil)
    case contextTooLarge
    case contextExhaustedMidTask
    case toolFailed(tool: String, detail: String)
    case imagesUnavailable
    case invalidImage
    case declined(String)
    case modelDeclined(String)
    public var errorDescription: String? {
        switch self {
        case .unavailable(let reason), .invalidRequest(let reason, _), .declined(let reason), .modelDeclined(let reason): return reason
        case .contextTooLarge: return String(localized: "This message, its attachments, or your custom instructions exceed the local model’s context window. Shorten them and try again.", bundle: .module, comment: "Chat error banner")
        case .contextExhaustedMidTask: return String(localized: "This task used up the model’s context after some steps had already run, so Rick stopped instead of repeating them. Try a shorter task, start a new chat, or switch to a model with a larger context.", bundle: .module, comment: "Chat error banner")
        case .toolFailed(let tool, let detail): return String(localized: "The \(tool) tool failed. \(detail)", bundle: .module, comment: "Chat error banner")
        case .imagesUnavailable: return String(localized: "The selected model does not support image input. You can still chat and attach text files.", bundle: .module, comment: "Chat error banner")
        case .invalidImage: return String(localized: "Rick couldn’t decode an attached image. Remove it and attach it again.", bundle: .module, comment: "Chat error banner")
        }
    }
    /// What a person reads. It equals `errorDescription` except where the model's English text has a localized twin.
    public var userMessage: String {
        if case .invalidRequest(_, let user?) = self { return user }
        return errorDescription ?? ""
    }
}
