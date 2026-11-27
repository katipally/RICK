import Foundation
import FoundationModels
import RCore
import RHome
import os

/// Thrown by `YieldShim` to end a round at the model's tool call, so Rick runs the call instead of the session.
struct StepYield: Error {}

/// Shows the model a tool's name and schema but never runs it.
struct YieldShim: Tool, SchemaVariant {
    typealias Arguments = GeneratedContent
    let base: any Tool
    var name: String { base.name }
    var description: String { base.description }
    var parameters: GenerationSchema { base.parameters }
    var schemaVariant: Int { (base as? SchemaVariant)?.schemaVariant ?? 0 }
    var includesSchemaInInstructions: Bool { base.includesSchemaInInstructions }
    func call(arguments: GeneratedContent) async throws -> String { throw StepYield() }
}

/// A session cannot continue without a prompt, so a round after a tool run carries `TurnLoop.continueMarker`.
/// This strips it before the base model sees the transcript, which then ends on the tool output.
struct ContinuingModel<Base: LanguageModel>: LanguageModel {
    struct Config: Hashable, Sendable { var base: Base.Executor.Configuration; var tools: ToolDefinitions }
    typealias Executor = ContinuingExecutor<Base>
    var base: Base
    var tools: ToolDefinitions
    var capabilities: LanguageModelCapabilities { base.capabilities }
    var executorConfiguration: Config { Config(base: base.executorConfiguration, tools: tools) }
}

/// The definitions of the tools a session was built with. `Transcript.ToolDefinition` is not Hashable, so the executor's configuration holds them by identity.
final class ToolDefinitions: Hashable, Sendable {
    let all: [Transcript.ToolDefinition]
    init(_ tools: [any Tool]) { all = tools.map { Transcript.ToolDefinition(tool: $0) } }
    static func == (a: ToolDefinitions, b: ToolDefinitions) -> Bool { a === b }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

struct ContinuingExecutor<Base: LanguageModel>: LanguageModelExecutor {
    typealias Configuration = ContinuingModel<Base>.Config
    typealias Model = ContinuingModel<Base>
    let inner: Base.Executor
    init(configuration: Configuration) throws { inner = try Base.Executor(configuration: configuration.base) }

    func prewarm(model: Model, transcript: Transcript) { inner.prewarm(model: model.base, transcript: transcript) }

    func respond(to request: LanguageModelExecutorGenerationRequest, model: Model, streamingInto channel: LanguageModelExecutorGenerationChannel) async throws {
        var request = request
        // A transcript that holds tool calls needs the definitions on the wire even for a round that may not call, and a provider rejects it without them.
        if request.generationOptions.toolCallingMode == .disallowed, request.enabledToolDefinitions.isEmpty { request.enabledToolDefinitions = model.tools.all }
        if case .prompt(let prompt)? = request.transcript.last,
           prompt.segments.contains(where: { if case .text(let text) = $0 { text.content == TurnLoop.continueMarker } else { false } }) {
            request.transcript = Transcript(entries: request.transcript.dropLast())
        }
        try await inner.respond(to: request, model: model.base, streamingInto: channel)
    }
}

/// What one turn may spend. Rounds, tool calls and tokens are checked between rounds and between calls, so a call that started finishes. Working time also cancels a call still running when it runs out, except a nested loop, which keeps its own.
public struct TurnBudget: Equatable, Codable, Sendable {
    /// Rounds bound a turn whose rounds make few calls, and tool calls bound a round that makes many. A tool gate counts against `toolCalls` too.
    public var rounds = 48
    public var toolCalls = 120
    public var outputTokens = 64_000
    /// Working time, which does not include waiting for the person to answer an approval.
    public var wallClock = Duration.seconds(30 * 60)
    /// Working time after which a turn that has not touched the computer or opened a plan is told once to finish or say what blocks it. Unlike `wallClock`, it stops nothing.
    public var checkpoint: Duration? = .seconds(3 * 60)
    /// Silence from the model after which its round is cancelled and retried. Nothing outward runs inside a round.
    var modelStall = Duration.seconds(90)
    /// Silence from one tool after which Rick stops waiting for it and tells the model it may have partly run.
    var toolStall = Duration.seconds(15 * 60)
    /// How long a tool may run on after a new message arrives before Rick stops waiting for it. Time spent on an approval does not count.
    var steerGrace = Duration.seconds(10)
}

extension TurnBudget {
    /// The limits of a turn nobody tightened. Clients start from this and lower what they need.
    public static let standard = TurnBudget()

    /// Replaces the limits with those of work that takes many steps. `ComputerBudget` caps only the acts (`callLimit`); a look costs it nothing, so `toolCalls` bounds those and a look that repeats ends in the loop guard.
    /// Reasoning counts toward the tokens. The time holds `ComputerBudget.timeLimit` and the model's own around it. A time already under the standard one was set on purpose, as a long job's slice is, and stays.
    public mutating func lengthen() {
        rounds = 400
        toolCalls = 400
        outputTokens = 200_000
        if wallClock >= Self.standard.wallClock { wallClock = .seconds(40 * 60) }
    }
}

/// The last few operations of a turn, an operation being a tool with its arguments and the result it gave. It sees what the consecutive-identical check cannot:
/// one operation coming back between others, or a short sequence of operations repeating. Many calls of one tool with different arguments, or one call whose result keeps changing, are work, not a pattern. O(window) per call.
struct CallWindow {
    static let size = 12
    /// More than `sameOperation` of the last `recent` calls being one operation is overuse.
    static let recent = 8, sameOperation = 4
    /// A sequence of 2 to `longestCycle` operations that repeats `cycleRepeats` times is a cycle.
    static let longestCycle = 4, cycleRepeats = 3
    private var calls: [(key: String, label: String)] = []

    /// Records a call. When the window now shows overuse or a cycle, returns what it holds and starts a fresh window.
    mutating func add(key: String, label: String) -> String? {
        calls.append((key, label))
        if calls.count > Self.size { calls.removeFirst() }
        let overused = calls.suffix(Self.recent).filter { $0.key == key }.count > Self.sameOperation
        let cycling = (2...Self.longestCycle).contains { period in
            let span = period * Self.cycleRepeats, tail = calls.suffix(span)
            return calls.count >= span && zip(tail, tail.dropFirst(period)).allSatisfy { $0.key == $1.key }
        }
        guard overused || cycling else { return nil }
        defer { calls.removeAll() }
        return TurnLoop.tally(calls.map(\.label))
    }
}

/// How many times a turn has warned the model of a repeat and of a cycle. The first of each is a warning, the second tells the model to switch approach, and the `TurnLoop.haltAfter`th ends the turn.
/// A count expires once a full `CallWindow` of calls has passed without new trouble, so a later problem starts again from a warning.
struct Warnings {
    var repeats = 0, cycles = 0
    private var calm = 0

    mutating func counted(trouble: Bool) {
        calm = trouble ? 0 : calm + 1
        if calm >= CallWindow.size { repeats = 0; cycles = 0 }
    }
}

/// A tool that can tell before it runs whether one call of it only reads and will run without asking anyone. Such calls in a row start together
/// and the round takes as long as the slowest. A call that might ask, or might change something, runs alone and in order, so two cards never reach the person at once.
/// Answer with `ToolGate.runsUnasked`, which reads the current approval state, and never by asking, changing or reaching out.
public protocol ConcurrentRead: Tool {
    func runsUnasked(_ arguments: Arguments) async -> Bool
}

/// A tool whose identical call is expected to come back: a poll that waits for something to change, or a command whose failure is ordinary output.
/// The loop guard leaves such calls alone. A tool whose one name covers actions of both kinds answers per call.
public protocol RepeatTolerant: Tool {
    func toleratesRepeat(_ arguments: Arguments) -> Bool
}

extension RepeatTolerant {
    public func toleratesRepeat(_ arguments: Arguments) -> Bool { true }
}

/// A tool that can tell from a call's arguments that the call only reads: it changes nothing outside Rick, so its repeat is progress when its result changed.
/// Any other call that is not a `ConcurrentRead` or `RepeatTolerant` is taken to have an effect, whose result (a message id) differs every time, so the loop guard judges its repeat by its arguments alone.
public protocol ReadOnlyCall: Tool {
    func isReadOnly(_ arguments: Arguments) -> Bool
}

extension ReadOnlyCall {
    public func isReadOnly(_ arguments: Arguments) -> Bool { true }
}

/// A tool that hands the turn to the person. Once it holds a question, the turn ends there without another model round, and the answer starts the next turn.
public protocol ParksTurn: Tool {
    var parkedQuestion: String? { get }
}

package enum RepeatTolerance {
    /// Whether `tool` says a call with `arguments` may repeat. A tool that does not say, or arguments that do not decode, mean no.
    package static func allows(_ tool: any Tool, _ arguments: GeneratedContent) -> Bool {
        (tool as? any RepeatTolerant).map { toleratesCall($0, arguments) } ?? false
    }
    private static func toleratesCall<T: RepeatTolerant>(_ tool: T, _ arguments: GeneratedContent) -> Bool {
        guard let decoded = try? T.Arguments(arguments) else { return false }
        return tool.toleratesRepeat(decoded)
    }

    /// Whether `tool` says a call with `arguments` only reads. A tool that does not say, or arguments that do not decode, mean no.
    package static func reads(_ tool: any Tool, _ arguments: GeneratedContent) -> Bool {
        (tool as? any ReadOnlyCall).map { readsCall($0, arguments) } ?? false
    }
    private static func readsCall<T: ReadOnlyCall>(_ tool: T, _ arguments: GeneratedContent) -> Bool {
        guard let decoded = try? T.Arguments(arguments) else { return false }
        return tool.isReadOnly(decoded)
    }
}

/// How a turn ended, as the model said it and the tools bore out. A task reply closes with one line, `STATUS: DONE`, `STATUS: COULD_NOT <reason>` or
/// `STATUS: NEEDS_USER <question>`, which the loop strips before the reply is shown or spoken. A claim of success that the last tool call contradicts, or two lines that disagree, is a failure.
public enum TurnOutcome: Sendable, Equatable {
    case done
    case couldNot(String)
    case needsUser(String)
    /// Tools ran and the reply did not say how it ended, so success is not assumed.
    case unknown
    /// The model returned nothing.
    case empty
    /// The model spent its whole output limit before it wrote an answer.
    case truncated
}

/// Rick's own tool loop. Every round ends at the model's first tool call; Rick then runs the calls in the order the model
/// made them and starts the next round from the extended transcript, in the same session so its key-value cache survives.
struct TurnLoop: Sendable {
    static let continueMarker = "\u{1}rick-continue"
    /// The same tool with the same arguments this many times in a row is a loop, not progress.
    static let repeatLimit = 3
    /// The warning of one kind that ends a turn that may halt on a loop. Before it the model is warned, then told to switch approach.
    static let haltAfter = 3
    /// A call of a `ScreenCall` tool is a gesture on a screen: a repeat of one that changes nothing on screen is a loop, and one that changes something is progress. Its looks are counted apart (`lookLimit`), and a scroll is judged like a read.
    /// The same look at an unchanged screen this many times with no act or scroll between is polling, which the warnings answer as they do a repeat. A look after each act is normal, so it needs more than `repeatLimit`.
    static let lookLimit = 6
    /// Tools that run a loop of their own. They stop at once for a new message and keep the work they finished.
    static let nestedLoops: Set<String> = ["desktop_worker"]
    /// The model reads this after the words of a reply a new message cut short, and it also replays with later turns. The person never sees it.
    static let interruptedMark = "\n[Interrupted by the user's new message. Answer that message only. Do not finish, summarize or mention the cut reply unless the message asks.]"
    /// Returned for the calls that follow a hand-back, so the model looks again before it acts on a screen the person may have changed.
    static let handedBackNote = "Not run: the user took control and has handed it back, so the screen may have changed. Observe the current state first, then continue the task from there."
    /// Every message the app writes into the conversation opens the same way, so the model can trust it.
    static func note(_ words: String) -> String { SystemPrompt.notePrefix + " " + words }
    static let finalAnswerNudge = note("Give your final answer to the user now. Lead with the result and say only what is new.")
    static let statusNudge = note("Your last reply made no tool call and had no STATUS line. If the task is not finished, make the tool calls it needs now. Otherwise end your reply with one final line: STATUS: DONE, STATUS: COULD_NOT <reason>, or STATUS: NEEDS_USER <question>.")
    static let degenerateFinalNudge = note("Your previous message ended the turn with a fragment that is not a usable answer. If the task is unfinished, continue it and then give the complete answer. If that fragment WAS your complete answer, send it again exactly as before.")
    static let calledAsTextNudge = note("That was written as text. Call the tool instead.")
    /// Ends the completion review's nudge, because a nudge that follows an answer invites the model to write the answer again.
    static let reviewTail = " Your last reply is already shown: do not repeat it. If only the plan is out of date, update it and end with STATUS: DONE."
    /// Nudges per turn, shared by every kind, so a model that ignores them cannot stretch the turn. A round carries at most one.
    static let nudgeCap = 3
    /// Rounds between two sends of an unchanged ledger: about the span of one step's work, so the plan stays in view without being read back every round.
    static let ledgerEvery = 6
    /// Nudges per turn from the completion review, which has a cap of its own.
    static let reviewCap = 2
    /// Nudges per turn from the review of a question the person already answered by asking for the work, which has a cap of its own.
    static let askReviewCap = 1
    static let askNudge = note("Before asking: if the question is whether to do or fix something the user already asked for, do it now and verify; the app asks for any approval a step needs itself. Ask only for information you cannot get, a choice the user must make, or a step they did not ask for that cannot be undone or reaches other people (send, delete, purchase).")
    /// How a refused or failed act is retried when the same refusal keeps coming back, in the order of the failure ladder.
    static let mechanismOrder = "element_token in the content area, then menu or shortcut, then pixels"

    static let emptyNotice = "The model returned an empty reply. Ask again, or switch to another model."
    static let truncatedNotice = "The model used its whole output limit before it wrote an answer, so nothing was shown. Ask again, or switch to another model."
    static let lowMemory = "Your Mac is critically low on memory, so the on-device model can't run right now. Close some apps, then ask again."

    let model: any LanguageModel
    let tools: [any Tool]
    let options: GenerationOptions
    let reasons: Bool
    var budget = TurnBudget()
    /// Whether the turn takes the long limits (`TurnBudget.lengthen`) once it uses the computer, an app or automation, or has a plan with steps. Off for a budget someone set on purpose.
    var lengthens = false
    /// Fits the transcript to the model's context before every round. Without it the transcript is sent as it is.
    var context: ContextCompactor?
    /// Messages sent during the turn. They join the transcript between rounds, and the turn does not end while one waits.
    var steer: SteerQueue?
    /// Where the turn's session comes from and goes to. The default keeps nothing past the turn.
    var sessions = SessionKeeper()
    /// The task the turn runs for, named in the log lines of its model rounds.
    var turn: String?
    /// Who answers, which a thinking block in the replay is tagged with because only its own provider reads it.
    var provider: String?
    /// Whether a loop that goes on after its warning ends the turn. Off, the model is only warned, for a surface where the person can see and stop it.
    var haltsOnLoop = true
    /// Set for a task a turn started: the prompt is the model's brief, so the ledger starts from this instead of learning it.
    var seed: TrustSeed?
    /// What the turn may spend in tokens on a model billed per token, checked between rounds like the other limits. Nil for one that is not, such as the model on this Mac.
    var allowance: TokenAllowance?
    /// What this turn's outbound actions may be sent to, checked in `invoke` and filled from the person's words and from lookups.
    let trust = TrustLedger()
    var pause: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    var now: @Sendable () -> ContinuousClock.Instant = { .now }
    /// Text and thinking snapshots, cumulative across rounds.
    let emit: @Sendable (ModelStreamEvent) -> Void

    /// The latest visible text and thinking of the round being streamed, kept so an interrupted round keeps what the person already read.
    private final class VisibleText: Sendable {
        private let value = OSAllocatedUnfairLock(initialState: (text: "", thinking: ""))
        var text: String { get { value.withLock { $0.text } } set { value.withLock { $0.text = newValue } } }
        var thinking: String { get { value.withLock { $0.thinking } } set { value.withLock { $0.thinking = newValue } } }
    }

    struct Outcome {
        /// Everything this turn added after `history`: the prompt, the model's output, tool calls and their outputs.
        var added: [Transcript.Entry]
        var outputTokens: Int
        var rounds = 0
        /// The budget limit that ended the turn, or nil when the model finished.
        var limit: TurnLimit?
        var status = TurnOutcome.unknown
        /// What the turn's model requests used, which the provider counted: the cached part apart from the rest.
        var usage = TurnUsage()
    }

    func run(history: [Transcript.Entry], prompt: Prompt, promptEntry: Transcript.Entry) async throws -> Outcome {
        let clock = TurnClock(toolCalls: budget.toolCalls, now: now)
        clock.meter(allowance)
        defer {
            let used = clock.usage
            RickLog.info("turn usage: \(used.input) input, \(used.cacheWrite) cache write, \(used.cacheRead) cache read, \(used.output) output\(TurnTag.logSuffix, privacy: .public)")
        }
        var outcome = try await run(history: history, prompt: prompt, promptEntry: promptEntry, clock: clock)
        outcome.usage = clock.usage
        return outcome
    }

    private func run(history: [Transcript.Entry], prompt: Prompt, promptEntry: Transcript.Entry, clock: TurnClock) async throws -> Outcome {
        var budget = self.budget, lengthened = false
        var entries = history + [promptEntry], added = [promptEntry]
        if let context { entries = context.repeatingPrunes(entries) }
        var turnStart = history.count
        var text = "", thinking = "", tokens = 0, spent = 0, rounds = 0
        var ledgerSent: (round: Int, text: String)?
        var ran: [String] = []
        var streak: (key: String, result: Int, count: Int) = ("", 0, 0), looping = false
        var looks: (result: Int, count: Int) = (0, 0), promptNoticed = false
        var unsure: String?, lastFailed = false
        var seen: [String: (result: Int, call: Int)] = [:]
        var fragment: String?
        var window = CallWindow(), warnings = Warnings(), cycling: String?, checkpointed = false, budgetWarned = false
        var nudges = 0, pendingNudge: String?, reviews = 0, askReviews = 0, unconfirmed = false, usedComputer = false
        var refusals: [String: (count: Int, at: Int)] = [:]
        var ending: (reason: TurnLimit, skipped: [String], cycling: String?)?
        var restarts = 0
        let plan = tools.lazy.compactMap { ($0 as? any PlanCarrying)?.plan }.first
        let toolNames = Set(tools.map(\.name))
        let goal = Self.goal(of: promptEntry)
        if let seed { trust.adopt(seed); history.forEach(learnGoal) } else { entries.forEach(learnGoal) }
        trust.recall(entries)
        let lease = sessions.lease(model: model, tools: tools)
        defer { lease.end() }
        // The round at `budget.rounds` exists only to wrap up an ending that no round of its own reached, and it always returns.
        var index = 0
        while true {
            defer { index += 1 }
            try Task.checkCancellation()
            if lengthens, !lengthened, usedComputer || plan?.items.isEmpty == false {
                lengthened = true
                budgetWarned = false
                budget.lengthen()
                clock.allow(toolCalls: budget.toolCalls)
            }
            if ending == nil, index == budget.rounds || clock.elapsed >= budget.wallClock { ending = (index == budget.rounds ? TurnLimit.rounds : .wallClock, [], nil) }
            if ending == nil, let spent = clock.tokenLimit { ending = (spent, [], nil) }
            rounds += 1
            var next = index == 0 ? prompt : Prompt(Self.continueMarker)
            var carriesPrompt = index == 0
            let nudged = pendingNudge != nil, resending = fragment
            fragment = nil
            // A round after words the person already read, a nudge or a tool run's narration, opens on a paragraph break.
            var gap = text.isEmpty ? "" : "\n\n"
            var toolsAllowed = ending == nil
            func addPrompt(_ words: String, steered: Bool = false) {
                let entry = Transcript.Entry.prompt(.init(segments: [.text(.init(content: words))]))
                entries.append(entry); added.append(entry)
                if !steered { learnGoal(entry) }
                if !steered { keep([entry]) }
                next = Prompt(words); carriesPrompt = true
            }
            func foldSteer() {
                let steered = steer?.drain() ?? []
                guard !steered.isEmpty else { return }
                let words = AppMarker.defanged(SteerQueue.joined(steered))
                addPrompt(words, steered: true)
                // What the person sent is their own words; what a task steered by the model sent is not, and may restate what a page said.
                steered.filter { !$0.fromModel }.forEach { trust.learn(goal: $0.text) }
                if steered.contains(where: \.fromModel) { trust.taint() }
                emit(.steered(words))
            }
            // A recoverable failure repeats this model round only. Tools run after a round ends, so nothing outward runs twice.
            // A new message cuts the round short instead: it keeps the words already shown, takes the message in, and starts the round again without spending the budget.
            func modelRound() async throws -> (produced: [Transcript.Entry], outputTokens: Int) {
                var failures: [ErrorClass: Int] = [:], squeeze = 1.0, stalled = false
                while true {
                    try Task.checkCancellation()
                    foldSteer()
                    if let context, squeeze < 1 || !lease.fits(entries, limit: context.limit) {
                        let fitted = try await context.fit(entries, turnStart: turnStart, squeeze: squeeze)
                        if fitted.changed {
                            entries = fitted.entries; turnStart = fitted.turnStart
                            lease.discard()
                            seen = [:]; ledgerSent = nil
                            if fitted.requestClipped, index == 0, turnStart == entries.count - 1, case .prompt(let request) = entries[turnStart] { next = try LocalTranscript.prompt(forSegments: request.segments) }
                            emit(.contextTrimmed)
                        }
                    }
                    let visible = VisibleText()
                    let sent = Self.keepingRecentPictures(carriesPrompt ? Array(entries.dropLast()) : entries)
                    // The ledger rides the request only: the transcript, the replay and every compaction never hold it, so it is always the host's current state.
                    // It is sent when it changed or `ledgerEvery` rounds passed, and the same round again after a retry; an unchanged one is never sent two rounds running.
                    let steps = plan?.items ?? []
                    let current = usedComputer || !steps.isEmpty ? PlanState.ledger(goal: goal, items: steps, holds: plan?.glance?(steps) ?? []).map(Self.note) : nil
                    let ledger = current.flatMap { words in ledgerSent.map { $0.text != words || rounds - $0.round >= Self.ledgerEvery || $0.round == rounds } ?? true ? words : nil }
                    if let ledger, ledgerSent?.round != rounds { ledgerSent = (rounds, ledger) }
                    let (request, live) = carriesPrompt ? (sent, ledger.map { words in Prompt { next; words } } ?? next) : (ledger.map { Self.carrying($0, on: sent) } ?? sent, next)
                    do { return try await TurnTag.$current.withValue(TurnTag(turn: turn, round: rounds)) { try await step(request, prompt: live, text: text + gap, thinking: thinking, clock: clock, lease: lease, visible: visible, steer: restarts < SteerQueue.maxItems ? steer : nil, allowsTools: toolsAllowed) } }
                    catch is StepInterrupt {
                        restarts += 1
                        if !visible.thinking.isEmpty { thinking = visible.thinking }
                        if !visible.text.allSatisfy(\.isWhitespace) {
                            let entry = Transcript.Entry.response(.init(segments: [.text(.init(content: visible.text + Self.interruptedMark))]))
                            entries.append(entry); added.append(entry); keep([entry]); text += gap + visible.text; gap = ""
                        }
                        next = Prompt(Self.continueMarker); carriesPrompt = false
                    }
                    catch {
                        let kind = ErrorClassifier.classify(error)
                        // Under critical memory pressure the system refuses or stalls every request, so a retry or a compaction would only be refused again.
                        if kind != .cancelled, sessions.isCritical { throw ChatError.modelDeclined(Self.lowMemory) }
                        switch ErrorClassifier.recovery(for: error, attempt: failures[kind, default: 0]) {
                        // One repeat of a silent model costs another stall limit, so a second stall ends the turn instead of waiting out every retry.
                        case .retry(let delay) where !(stalled && error is ModelStall):
                            failures[kind, default: 0] += 1
                            stalled = stalled || error is ModelStall
                            emit(.retrying(attempt: failures[kind, default: 0], delay: delay, reason: kind.retryReason))
                            try await pause(delay)
                        case .compact where context != nil: failures[kind, default: 0] += 1; squeeze = 0.75
                        case .retry, .compact, .stop: throw error
                        }
                    }
                }
            }
            if let ending {
                // A wrap-up round would spend more of the tokens that ran out, so a token limit ends with the plain account at once.
                if ending.reason.isTokens { return stopped(ending.reason, budget, rounds: rounds - 1, ran: ran, skipped: [], text: text, added: added, tokens: tokens) }
                addPrompt(wrapUp(ending.reason, budget))
                // The wrap-up is a courtesy: if it fails or says nothing, the turn still ends with the plain account.
                let plain = { stopped(ending.reason, budget, rounds: rounds, ran: ran, skipped: ending.skipped, cycling: ending.cycling, text: text, added: added, tokens: tokens) }
                let wrapped: (produced: [Transcript.Entry], outputTokens: Int)
                do { wrapped = try await modelRound() } catch {
                    try Task.checkCancellation()
                    RickLog.error("The wrap-up round failed after \(rounds) rounds, so the turn ends with the plain account: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]")
                    return plain()
                }
                let produced = wrapped.produced.filter { !Self.isCalls($0) }
                if Self.isSilent(produced) { return plain() }
                keep(produced)
                return Outcome(added: added + produced, outputTokens: wrapped.outputTokens, rounds: rounds, limit: ending.reason)
            }
            if let nudge = pendingNudge { addPrompt(nudge); pendingNudge = nil }
            var round = try await modelRound()
            func retry(saying words: String) async throws {
                lease.discard()
                addPrompt(words)
                round = try await modelRound()
            }
            if Self.isSilent(round.produced), !sessions.isCritical, !ran.isEmpty, nudges < Self.nudgeCap {
                nudges += 1
                try await retry(saying: Self.degenerateFinalNudge)
            }
            if Self.isSilent(round.produced), !sessions.isCritical, nudges < Self.nudgeCap {
                nudges += 1
                toolsAllowed = false
                try await retry(saying: Self.finalAnswerNudge)
            }
            if Self.isSilent(round.produced) {
                let truncated = options.maximumResponseTokens.map { round.outputTokens >= $0 } ?? false
                let notice = sessions.isCritical ? Self.lowMemory : truncated ? Self.truncatedNotice : Self.emptyNotice
                emit(.textSnapshot(Self.join(text, notice)))
                added.append(noted(notice))
                return Outcome(added: added, outputTokens: round.outputTokens, rounds: rounds, status: truncated ? .truncated : .empty)
            }
            let closing = ReplyText.closing(of: Self.text(of: round.produced)), said = closing.text
            if said.count >= RickLimits.Reply.discardFrom, ReplyText.isRunaway(said) {
                let notice = "The model's reply degenerated into a repetition loop and was cut off. Ask again, or switch to another model."
                emit(.textSnapshot(Self.join(text, notice)))
                added.append(noted(notice))
                return Outcome(added: added, outputTokens: round.outputTokens, rounds: rounds)
            }
            entries += round.produced; added += round.produced; keep(round.produced)
            let shownBefore = text
            if resending == said.trimmingCharacters(in: .whitespacesAndNewlines) {
                emit(.textSnapshot(text))
            } else if !said.isEmpty {
                text += gap + said
            }
            thinking = Self.join(thinking, LocalTranscript.reasoning(in: round.produced))
            tokens = round.outputTokens; spent += round.outputTokens
            guard case .toolCalls(let calls)? = round.produced.last else {
                if steer?.pending.isEmpty == false, index + 1 < budget.rounds { continue }
                if toolsAllowed, index + 1 < budget.rounds, nudges < Self.nudgeCap,
                   let nudge = ReplyText.writesToolCall(said, tools: toolNames) ? Self.calledAsTextNudge : closing.status == nil && ReplyText.leavesOpen(said) ? Self.statusNudge : !nudged && !ran.isEmpty && ReplyText.isFragment(said) ? Self.degenerateFinalNudge : nil {
                    nudges += 1
                    pendingNudge = nudge
                    if nudge == Self.degenerateFinalNudge { fragment = said.trimmingCharacters(in: .whitespacesAndNewlines) }
                    if nudge == Self.calledAsTextNudge { text = shownBefore; emit(.textSnapshot(text)) }
                    continue
                }
                if toolsAllowed, index + 1 < budget.rounds, closing.status == nil || closing.status == .done, !ReplyText.statesBlock(said), let plan,
                   let findings = await plan.unfinished(goal: goal, report: said, claimsDone: closing.status == .done) {
                    if reviews < Self.reviewCap {
                        reviews += 1
                        pendingNudge = Self.note(findings + Self.reviewTail)
                        continue
                    }
                    unconfirmed = true
                }
                if toolsAllowed, index + 1 < budget.rounds, askReviews < Self.askReviewCap, case .needsUser? = closing.status, !ReplyText.statesBlock(said),
                   usedComputer || ran.contains("files") || plan?.items.isEmpty == false {
                    askReviews += 1
                    pendingNudge = Self.askNudge
                    continue
                }
                let verdict = Self.verdict(closing.status, toolsRan: !ran.isEmpty, contradicted: lastFailed || unsure != nil)
                return Outcome(added: added, outputTokens: tokens, rounds: rounds, status: unconfirmed && verdict == .done ? .unknown : verdict)
            }
            var skipped: [String] = []
            var halted = TurnLimit.toolCalls
            var handedBack = false
            // A call is decided in the model's order, but a read waits here until something else needs the turn, so adjacent reads run together. `settle` runs what waits and records it in the model's order.
            var queued: [(call: Transcript.ToolCall, key: String, operation: String, effect: Effect, notRun: String?)] = []
            var queuedRuns = 0
            func settle() async throws {
                let batch = queued
                queued = []; queuedRuns = 0
                let scopes = batch.map { _ in ToolTrace.CallScope() }, wallClock = budget.wallClock
                let outputs = try await withThrowingTaskGroup(of: (Int, (text: String, images: [ImageSource])).self) { group in
                    for (position, item) in batch.enumerated() where item.notRun == nil { group.addTask { (position, try await ToolTrace.CallScope.$current.withValue(scopes[position]) { try await self.output(of: item.call, clock: clock, until: wallClock) }) } }
                    return try await group.reduce(into: [Int: (text: String, images: [ImageSource])]()) { $0[$1.0] = $1.1 }
                }
                for (position, item) in batch.enumerated() {
                    let call = item.call
                    var result = item.notRun ?? ""
                    var pictures: [ImageSource] = []
                    var unseen = 0
                    if let produced = outputs[position] {
                        unsure = item.effect.changes && scopes[position].stalled ? item.key : nil
                        var notes = [AppMarker.defanged(produced.text)]
                        if isScreen(call), !promptNoticed, Self.waitsOnSystemPrompt(produced.text) {
                            promptNoticed = true
                            emit(.notice(Self.systemPromptNotice))
                        }
                        if model.capabilities.contains(.vision) { pictures = produced.images } else { unseen = produced.images.count }
                        switch item.effect {
                        case .tolerant: break
                        case .acts:
                            // The result of an effect differs every time (a message id), so only the call itself repeats. The decision loop refuses the repeat before it runs.
                            streak = (item.key, 0, streak.key == item.key && streak.result == 0 ? streak.count + 1 : 1)
                            looks = (0, 0)
                        case .reads, .gesture, .observes:
                            // The stub needs the very same bytes, so the tokens in it are still the live ones.
                            let exact = Self.signature(of: produced), first = seen[item.key]?.result == exact ? seen[item.key]?.call : nil
                            seen[item.key] = (exact, first ?? ran.count + 1)
                            if let first, produced.images.isEmpty, produced.text.count >= RickLimits.Loop.stubFrom { notes = [Self.stub(of: call, first: first)] }
                            // A repeat is the same result again: a read or a gesture whose result changed is progress.
                            let signature = isScreen(call) ? Self.signature(of: produced, ignoringReadIDs: true) : exact
                            let observing = item.effect == .observes
                            var pattern: String?, refused: (code: String, count: Int)?
                            if observing {
                                looks = (signature, looks.result == signature ? looks.count + 1 : 1)
                            } else {
                                if isScreen(call) { looks = (0, 0) }
                                streak = (item.key, signature, streak.key == item.key && streak.result == signature ? streak.count + 1 : 1)
                                pattern = window.add(key: item.key + "\u{0}" + String(signature), label: item.operation)
                                if item.effect == .gesture, isScreen(call), let found = Self.refusal(of: produced.text, in: call.arguments) {
                                    let last = refusals[found.key]
                                    let count = last.map { ran.count - $0.at <= CallWindow.size ? $0.count + 1 : 1 } ?? 1
                                    refusals[found.key] = (count, ran.count)
                                    refused = (found.code, count)
                                }
                            }
                            let times = observing ? looks.count : max(streak.count, refused?.count ?? 0)
                            let refusal = refused.flatMap { $0.count == times ? $0 : nil }
                            let repeated = times >= (observing ? Self.lookLimit : Self.repeatLimit)
                            warnings.counted(trouble: pattern != nil || repeated)
                            if repeated {
                                warnings.repeats += 1
                                if warnings.repeats >= Self.haltAfter, haltsOnLoop { looping = true }
                                let said = refusal.map { "\(call.toolName) was refused with \($0.code) \(times) times" } ?? "\(call.toolName) gave the same result \(times) times in a row"
                                let again = refusal.map { "\(call.toolName) was refused with \($0.code) again" } ?? "\(call.toolName) gave the same result again"
                                notes.append((warnings.repeats == 1 ? Self.repeatNote(said) : Self.switchNote(again, instead: refusal == nil ? nil : Self.mechanismOrder + ".")) + (plan?.replanHint ?? ""))
                            }
                            if let pattern {
                                warnings.cycles += 1
                                if warnings.cycles >= Self.haltAfter, haltsOnLoop { cycling = pattern }
                                notes.append((warnings.cycles == 1 ? Self.cycleNote(pattern) : Self.switchNote("your recent calls were \(pattern) again")) + (plan?.replanHint ?? ""))
                            }
                        }
                        if let plan, call.toolName != UpdatePlanArguments.toolName {
                            if scopes[position].failed {
                                if let words = plan.failure(route: item.operation, reads: item.effect.onlyReads, evidence: produced.text) { notes.append(Self.note(words)) }
                            } else if item.effect.changes {
                                plan.record(.init(tool: call.toolName, arguments: Self.recorded(call.arguments.jsonString), app: Self.app(in: call.arguments)))
                            }
                        }
                        if !checkpointed, let at = budget.checkpoint, clock.elapsed >= at, !usedComputer, plan?.hasOpenSteps != true { checkpointed = true; notes.append(Self.checkpointNote) }
                        if !budgetWarned, Self.nearsLimit(rounds: index + 1, calls: ran.count + 1, elapsed: clock.elapsed, budget) { budgetWarned = true; notes.append(Self.budgetNote) }
                        result = notes.joined(separator: "\n\n")
                        ran.append(call.toolName)
                        usedComputer = usedComputer || PlanState.appTools.contains(call.toolName) || Self.nestedLoops.contains(call.toolName)
                    }
                    lastFailed = item.notRun != nil || scopes[position].failed
                    let omitted = outputs[position]?.images.isEmpty == false ? "\n[image omitted]" : ""
                    emit(.toolDetail(id: scopes[position].step ?? call.id, name: call.toolName, arguments: Self.recorded(call.arguments.jsonString), result: Self.recordedResult(result + omitted), status: item.notRun == nil ? scopes[position].status : nil))
                    let shown = pictures.compactMap { source in (try? LocalTranscript.image(source)).map { (source, $0) } }
                    let entry = Transcript.Entry.toolOutput(.init(id: call.id, toolName: call.toolName, segments: [Transcript.ToolOutput.result(result + String(repeating: Self.unseenPictureNote, count: unseen), failed: lastFailed)] + shown.map { .attachment(.init(content: .image(.init($0.1)))) }))
                    entries.append(entry); added.append(entry); keep([entry], pictures: shown.map(\.0))
                }
            }
            for call in calls {
                try Task.checkCancellation()
                let together = await runsUnasked(call)
                if !together { try await settle() }
                let holder = TaskControl.shared.holdKey(turn ?? TaskControl.task)
                if TaskControl.shared.hold(for: holder) != nil { emit(.notice("Paused: control was taken. Rick goes on when you hand it back.")) }
                if try await TaskControl.shared.checkpoint(holder, clock: clock) { handedBack = true }
                let key = Self.key(of: call)
                let onScreen = isScreen(call)
                let scrolls = onScreen && call.toolName == "scroll"
                let effect: Effect = tolerates(call) ? .tolerant : together || reads(call) ? (onScreen && !scrolls ? .observes : .reads) : onScreen ? .gesture : .acts
                let held = steer?.pending.isEmpty == false
                var notRun: String?
                if ran.count + queuedRuns >= budget.toolCalls {
                    notRun = "Not run: this turn used its limit of \(budget.toolCalls) tool calls."
                    skipped.append(call.toolName)
                } else if looping {
                    halted = .repeated
                    notRun = "Not run: the same call kept giving the same result after a warning."
                    skipped.append(call.toolName)
                } else if cycling != nil {
                    halted = .repeated
                    notRun = "Not run: this turn kept cycling through the same operations after a warning."
                    skipped.append(call.toolName)
                } else if clock.elapsed >= budget.wallClock {
                    halted = .wallClock
                    notRun = "Not run: this turn used its working time."
                    skipped.append(call.toolName)
                } else if effect == .acts, streak.key == key, streak.count >= Self.repeatLimit - 1 {
                    notRun = "Not run: the same call already ran \(streak.count) times in a row. Do not repeat it. If it did not do what you meant, check the current state and try something different." + (plan?.replanHint ?? "")
                } else if effect.changes, unsure == key {
                    notRun = "Not run: the identical call timed out or was interrupted, so it may already have happened. Check the current state to see whether it did before trying it again."
                } else if held {
                    notRun = "Not run: the user sent a new message first. Reconsider in light of it."
                } else if handedBack {
                    notRun = Self.handedBackNote
                } else {
                    queuedRuns += 1
                }
                queued.append((call, key, Self.operation(call.toolName, call.arguments), effect, notRun))
                if !together { try await settle() }
            }
            try await settle()
            if let question = tools.lazy.compactMap({ ($0 as? any ParksTurn)?.parkedQuestion }).first {
                added.append(noted(question))
                return Outcome(added: added, outputTokens: tokens, rounds: rounds, status: .needsUser(question))
            }
            if !skipped.isEmpty { ending = (halted, skipped, cycling) } else if spent >= budget.outputTokens { ending = (TurnLimit.outputTokens, [], nil) }
        }
    }

    /// What a turn that ended on its own is taken to be. Tools that ran without a status line settle nothing, and a success the last call contradicts is a failure.
    static func verdict(_ stated: TurnOutcome?, toolsRan: Bool, contradicted: Bool) -> TurnOutcome {
        guard let stated else { return toolsRan ? .unknown : .done }
        return stated == .done && contradicted ? .couldNot("The last tool call failed or may not have taken effect.") : stated
    }

    /// What ran out, as a clause that follows "this turn". Nil for a loop, which is not a budget.
    private func exhausted(_ reason: TurnLimit, _ budget: TurnBudget) -> String? {
        switch reason {
        case .rounds: "used its limit of \(budget.rounds) model rounds"
        case .toolCalls: "used its limit of \(budget.toolCalls) tool calls"
        case .outputTokens: "used its limit of \(budget.outputTokens) output tokens"
        case .wallClock: "used its \(Self.spoken(budget.wallClock)) of working time"
        // A loop inside another turn stops at that turn's limit and has no number of its own.
        case .tokens: allowance.map { "used its limit of \($0.turn) tokens" } ?? "used its token limit"
        case .dailyTokens: allowance.map { "reached today's limit of \($0.day) tokens" } ?? "reached today's token limit"
        case .repeated: nil
        }
    }

    /// What the model reads for the one round that follows a stop. It may not call tools.
    private func wrapUp(_ reason: TurnLimit, _ budget: TurnBudget) -> String {
        Self.note("this turn \(exhausted(reason, budget) ?? "kept repeating the same steps"), so no more tools can run. In a short reply, say what you finished, what you verified, what is left, and how the user can continue.")
    }

    /// Ends the turn at an exhausted budget with a plain account of what ran and what did not. A loop gets a short line, with the repeated calls counted once.
    private func stopped(_ reason: TurnLimit, _ budget: TurnBudget, rounds: Int, ran: [String], skipped: [String], cycling: String? = nil, text: String, added: [Transcript.Entry], tokens: Int) -> Outcome {
        let limit = exhausted(reason, budget)
        let done = ran.isEmpty ? "no tool calls ran" : "\(ran.count) tool call\(ran.count == 1 ? "" : "s") ran (" + Self.tally(ran) + ")"
        let notDone = (skipped.isEmpty ? "" : "these requested calls did not run: " + skipped.joined(separator: ", ") + "; ") + "the final answer and any later steps"
        let repeating = cycling.map { "the same steps (\($0))" } ?? "the same \(skipped.first ?? "tool") call"
        let notice = limit.map { "\n\nI stopped before finishing: this turn \($0). Done: \(done). Not done: \(notDone). Every call that started has finished, so nothing is half-run. Tell me to continue and I will pick up from there." }
            ?? "\n\nI got stuck repeating \(repeating), so I stopped. Say \"continue\" to keep going or tell me more."
        emit(.textSnapshot(Self.join(text, notice)))
        return Outcome(added: added + [noted(notice)], outputTokens: tokens, rounds: rounds, limit: reason)
    }

    /// Names in first-seen order with their counts, such as "computer x5, board x3". O(n).
    static func tally(_ names: [String]) -> String {
        let counts = names.reduce(into: (order: [String](), count: [String: Int]())) { if $0.count[$1, default: 0] == 0 { $0.order.append($1) }; $0.count[$1, default: 0] += 1 }
        return counts.order.map { "\($0) x\(counts.count[$0]!)" }.joined(separator: ", ")
    }

    /// The most bytes one stored call or result may hold for the replay. A larger one replays from the cut text the step keeps, so a saved reply stays small.
    static let replayLimit = 65_536

    /// Tells `emit` what the turn added to the transcript, as the replay keeps it. A tool's text is redacted as the step's record is, never stored whole.
    private func keep(_ added: [Transcript.Entry], pictures: [ImageSource] = []) {
        for entry in added { emit(Self.replayed(entry, by: provider, pictures: pictures).map(ModelStreamEvent.recorded) ?? .unrecorded) }
    }

    /// The reply that ends a turn the model did not finish, and the replay's copy of it.
    private func noted(_ notice: String) -> Transcript.Entry {
        let entry = Transcript.Entry.response(.init(segments: [.text(.init(content: notice))]))
        keep([entry])
        return entry
    }

    /// The most base64 bytes one stored picture may hold. A larger one makes the reply replay from its text, so a saved reply stays small. Unmeasured.
    static let replayPictureLimit = 4_000_000

    /// `entry` as the replay keeps it, or nil when it cannot be repeated exactly: a text over the limit, a picture that `pictures` does not hold or that is too large, or an entry of another kind.
    /// `pictures` are the sources of the pictures a tool output carries, in order. O(size of the entry).
    static func replayed(_ entry: Transcript.Entry, by producer: String?, pictures: [ImageSource] = []) -> Replay.Entry? {
        func words(_ segments: [Transcript.Segment], strict: Bool = true) -> String? {
            var text = ""
            for segment in segments {
                if case .text(let part) = segment { text += part.content } else if strict { return nil }
            }
            return text
        }
        switch entry {
        case .prompt(let item): return words(item.segments).map { .prompt($0) }
        case .reasoning(let item): return words(item.segments, strict: false).map { .reasoning($0, signature: item.signature.flatMap { String(data: $0, encoding: .utf8) }, producer: producer) }
        case .response(let item): return words(item.segments).map { .response($0, signature: try? item.metadata[Replay.thoughtSignatureKey]?.value(String.self)) }
        case .toolCalls(let calls):
            let json = calls.map(\.arguments.jsonString)
            guard json.allSatisfy({ $0.utf8.count <= replayLimit }) else { return nil }
            return .calls(zip(calls, json).map { Replay.Call(id: $0.id, name: $0.toolName, arguments: Redaction.redact($1, mask: Redaction.hidden), thoughtSignature: try? $0.metadata[Replay.thoughtSignatureKey]?.value(String.self)) })
        case .toolOutput(let item):
            guard let text = words(item.segments, strict: false), text.utf8.count <= replayLimit,
                  item.segments.filter({ if case .attachment = $0 { true } else { false } }).count == pictures.count,
                  pictures.allSatisfy({ $0.base64Data.utf8.count <= replayPictureLimit }) else { return nil }
            return .output(id: item.id, tool: item.toolName, text: Redaction.redact(text, mask: Redaction.hidden), failed: item.failed ? true : nil, pictures: pictures.isEmpty ? nil : pictures)
        default: return nil
        }
    }

    /// What the turn's record keeps of a call's arguments or result. O(size of the text).
    private static func recorded(_ text: String) -> String { String(Redaction.redact(text).prefix(4_096)) }

    /// A result over the cap keeps its head and its last lines, where a tool puts its effect, verdict or error. O(size of the text).
    private static func recordedResult(_ text: String) -> String {
        let text = Redaction.redact(text)
        guard text.count > 4_096 else { return text }
        return String(text.prefix(3_300)) + "\n[...cut...]\n" + String(text.suffix(700))
    }

    private static func repeatNote(_ what: String) -> String {
        note("\(what). Use the result you have, or try a different approach. Do not repeat the call unchanged.")
    }

    /// Stands in for a large result that came back byte for byte as it did for call `first`, so the transcript does not carry it twice.
    private static func stub(of call: Transcript.ToolCall, first: Int) -> String {
        "[Same result as call \(first): \(call.toolName) \(call.arguments.jsonString.brief(120)). Use that result.]"
    }

    /// What follows a warning that did not change the model's course. Rick picks how input reaches an app, so this asks for a different step, never a different input device.
    private static func switchNote(_ what: String, instead: String? = nil) -> String {
        note("\(what) after a warning. Switch approach now: " + (instead ?? "aim at a different element, reach the same result through a menu, a shortcut or an app command, or read the window again and rethink the step."))
    }

    private static func cycleNote(_ pattern: String) -> String {
        note("your recent calls were \(pattern), a cycle rather than progress. Do not repeat it. Try a different approach, or tell the user now what you did and what is blocking you.")
    }

    static let systemPromptNotice = "Rick is waiting for you to answer a macOS prompt."

    /// Whether a screen result is the refusal that says a macOS prompt needs the user, which Rick never answers. The result opens with the verdict as one line of JSON.
    private static func waitsOnSystemPrompt(_ text: String) -> Bool {
        guard let verdict = verdictLine(of: text) else { return false }
        return verdict["effect"]?.string == "refused" && verdict["error_code"]?.string == "system_prompt"
    }

    private static func verdictLine(of text: String) -> JSONValue? {
        guard text.hasPrefix("{"), let line = text.split(separator: "\n", maxSplits: 1).first else { return nil }
        return try? JSONDecoder().decode(JSONValue.self, from: Data(line.utf8))
    }

    /// What makes one refusal or failure of a screen act the same as another: its error code and the app, never the action, keys, window or element, because one cause (a dialog that is open) refuses every act.
    /// The window it came with and the ids in it differ every time, so nothing else of the result is compared. Nil when the result's verdict names no error.
    private static func refusal(of text: String, in arguments: GeneratedContent) -> (key: String, code: String)? {
        guard let code = verdictLine(of: text)?["error_code"]?.string, !DriverToolNames.clamped.contains(code) else { return nil }
        return (code + "\u{0}" + (app(in: arguments) ?? ""), code)
    }

    private static let checkpointNote = note("this is taking long. Finish, or tell the user what is blocking you.")

    /// The share of a limit after which the model is told once that the turn is nearly out of budget.
    private static let warnShare = 0.8
    private static let budgetNote = note("About \(Int((warnShare * 100).rounded()))% of this turn's budget is used. Finish the most important part now and report what is left.")

    /// Whether any of the rounds, tool calls or working time has reached `warnShare` of its limit.
    static func nearsLimit(rounds: Int, calls: Int, elapsed: Duration, _ budget: TurnBudget) -> Bool {
        Double(rounds) >= warnShare * Double(budget.rounds) || Double(calls) >= warnShare * Double(budget.toolCalls) || elapsed >= budget.wallClock * warnShare
    }

    /// The app a call names, as the model wrote it: a bundle ID or an app name.
    private static func app(in arguments: GeneratedContent) -> String? {
        ["bundleID", "bundle_id", "app"].lazy.compactMap { try? arguments.value(String.self, forProperty: $0) }.first { !$0.isEmpty }
    }

    /// `name.action` for a tool whose one name covers several actions, else `name`.
    private static func operation(_ name: String, _ arguments: GeneratedContent) -> String {
        ["action", "op"].lazy.compactMap { try? arguments.value(String.self, forProperty: $0) }.first.map { name + "." + $0 } ?? name
    }

    /// What makes two calls the same operation: the tool and its arguments. The key sorts the arguments' keys, because the order a model streams them in is not part of what the call means.
    private static func key(of call: Transcript.ToolCall) -> String { call.toolName + "\u{0}" + canonical(call.arguments) }

    private static func canonical(_ arguments: GeneratedContent) -> String { sortingKeys(arguments.jsonString) ?? arguments.jsonString }

    private static func sortingKeys(_ json: String) -> String? {
        guard let value = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: .fragmentsAllowed),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed]) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private static func spoken(_ time: Duration) -> String {
        let seconds = Int(time.components.seconds)
        return seconds % 60 == 0 ? "\(seconds / 60) minutes" : "\(seconds) seconds"
    }

    /// One model round. `produced` ends at the first tool call: anything the model says after it never reaches the transcript.
    private func step(_ entries: [Transcript.Entry], prompt: Prompt, text: String, thinking: String, clock: TurnClock, lease: SessionKeeper.Lease, visible: VisibleText, steer: SteerQueue?, allowsTools: Bool) async throws -> (produced: [Transcript.Entry], outputTokens: Int) {
        try await stallGuarded(clock, limit: budget.modelStall, onStall: ModelStall(limit: budget.modelStall), steer: steer) {
            try await self.stream(entries, prompt: prompt, text: text, thinking: thinking, clock: clock, lease: lease, visible: visible, allowsTools: allowsTools)
        }
    }

    private func stream(_ entries: [Transcript.Entry], prompt: Prompt, text: String, thinking: String, clock: TurnClock, lease: SessionKeeper.Lease, visible: VisibleText, allowsTools: Bool) async throws -> (produced: [Transcript.Entry], outputTokens: Int) {
        var generation = options
        if !allowsTools { generation.toolCallingMode = .disallowed }
        lease.load(loadedTools)
        let session = lease.take(entries) ?? Self.session(model, lease.listed, entries)
        let baseline = session.usage
        var shown = text, shownThinking = thinking, tokens = 0, called = false
        let started = ContinuousClock.now
        var firstToken: Duration?, input = (total: 0, cached: 0), reasoned = 0, measured = false, finished = false
        defer {
            let result = finished ? "finished" : Task.isCancelled ? "cancelled" : "failed"
            let usage = measured ? "\(input.total) input tokens, \(input.cached) cached, \(reasoned) reasoning tokens" : "usage not reported"
            // A request that failed part way is still billed for what the provider counted.
            if !finished { clock.spend(input.total + tokens) }
            // Every part is a word or a number Rick wrote, never the model's text; `evals/latency.py` reads the result, the first token and the tag.
            RickLog.info("model round \(result, privacy: .public): \(usage, privacy: .public), first token \(firstToken.map { $0.formatted(.units(allowed: [.milliseconds], width: .abbreviated)) } ?? "never", privacy: .public)\(TurnTag.logSuffix, privacy: .public)")
        }
        do {
            for try await snapshot in session.streamResponse(to: prompt, options: generation) {
                try Task.checkCancellation()
                clock.touch()
                firstToken = firstToken ?? ContinuousClock.now - started
                measured = true
                input = (snapshot.usage.input.totalTokenCount, snapshot.usage.input.cachedTokenCount)
                tokens = snapshot.usage.output.totalTokenCount; reasoned = snapshot.usage.output.reasoningTokenCount
                called = called || snapshot.transcriptEntries.contains(where: Self.isCalls)
                guard !called else { continue }
                if reasons {
                    let latest = Self.join(thinking, LocalTranscript.reasoning(in: snapshot.transcriptEntries))
                    if latest != shownThinking { shownThinking = latest; visible.thinking = latest; emit(.thinkingSnapshot(latest)) }
                }
                let content = ReplyText.shown(snapshot.content)
                visible.text = content
                let latest = text + content
                if latest != shown { shown = latest; emit(.textSnapshot(latest)) }
            }
        } catch let error as LanguageModelSession.ToolCallError where error.underlyingError is StepYield {}
        // A name no tool has makes the session throw a bare ParsingError, in either order against a shim's yield. Unlike unparseable
        // arguments, it leaves the call as the transcript's last entry, so it ends the round like a yield and `output(of:)` answers it.
        catch is GeneratedContent.ParsingError where session.transcript.last.map(Self.isCalls) == true {
            if case .toolCalls(let calls)? = session.transcript.last { RickLog.info("A call to \(calls.map(\.toolName).joined(separator: ", "), privacy: .public) ended the round: no session tool has that name\(TurnTag.logSuffix, privacy: .public)") }
        }
        try Task.checkCancellation()
        if !measured, let used = Self.usage(of: session, since: baseline) {
            measured = true
            (input, reasoned, tokens) = ((used.input.totalTokenCount, used.input.cachedTokenCount), used.output.reasoningTokenCount, used.output.totalTokenCount)
        }
        finished = true
        lease.keep(session)
        if input.total > 0 { lease.record(tokens: input.total, of: entries) }
        // The session may add entries of its own before the prompt, so the model's output is whatever follows the last prompt.
        let transcript = Array(session.transcript)
        let start = transcript.lastIndex { if case .prompt = $0 { true } else { false } }.map { $0 + 1 } ?? transcript.count
        var produced = Array(transcript[start...])
        if let call = produced.firstIndex(where: Self.isCalls) { produced = Array(produced[...call]) }
        let latest = text + ReplyText.closing(of: Self.text(of: produced)).text
        if latest != shown { emit(.textSnapshot(latest)) }
        var used = input.total + tokens
        if used == 0, clock.metered {
            used = ((try? await context?.count(entries)) ?? 0) + Int(RickLimits.Tokens.tokens(characters: Double(Self.text(of: produced).utf8.count)))
            RickLog.info("model round usage not reported, so \(used) tokens were estimated from its size\(TurnTag.logSuffix, privacy: .public)")
        }
        clock.spend(used)
        return (produced, tokens)
    }

    /// What one round used when its stream ended at a tool call before any snapshot carried the count: the session's running total less what it held when the
    /// round began. A total that went down was reset by the session, so it is the round's own. Nil when nothing was counted.
    static func usage(of session: LanguageModelSession, since base: LanguageModelSession.Usage) -> LanguageModelSession.Usage? {
        let now = session.usage
        func delta(_ now: Int, _ base: Int) -> Int { now >= base ? now - base : now }
        let used = LanguageModelSession.Usage(
            input: .init(totalTokenCount: delta(now.input.totalTokenCount, base.input.totalTokenCount), cachedTokenCount: delta(now.input.cachedTokenCount, base.input.cachedTokenCount)),
            output: .init(totalTokenCount: delta(now.output.totalTokenCount, base.output.totalTokenCount), reasoningTokenCount: delta(now.output.reasoningTokenCount, base.output.reasoningTokenCount)))
        return used.input.totalTokenCount > 0 || used.output.totalTokenCount > 0 ? used : nil
    }

    /// How the loop guard judges the repeats of a call: not at all (`tolerant`, `observes`), by the result they give (`reads`, `gesture`), or by the call alone (`acts`).
    enum Effect {
        case tolerant, reads, acts
        /// A look at the screen, which the loop guard never counts.
        case observes
        /// An act on the screen, judged by what it left there, as a read is.
        case gesture
        var changes: Bool { self == .acts || self == .gesture }
        var onlyReads: Bool { self == .reads || self == .observes }
    }

    /// What a read's result is for repeat detection: its text and every picture, so the same words over a changed screen are progress. With `ignoringReadIDs` the snapshot and capture ids
    /// (`s0000002a`, `s0000002a:11`, `c0000002b`) are left out, because every read of the screen mints new ones, so two looks at one unchanged screen still match. The verdict line's keys come in a different order
    /// every time, so they are sorted first. O(size of the result).
    private static func signature(of output: (text: String, images: [ImageSource]), ignoringReadIDs: Bool = false) -> Int {
        var hasher = Hasher()
        if ignoringReadIDs {
            let line = output.text.prefix { $0 != "\n" }
            let text = line.hasPrefix("{") ? (sortingKeys(String(line)).map { $0 + output.text.dropFirst(line.count) } ?? output.text) : output.text
            hasher.combine(text.replacing(/\b[sc][0-9a-f]{8}(?::\d+)?\b/, with: "#"))
        } else {
            hasher.combine(output.text)
        }
        for image in output.images { hasher.combine(image.base64Data) }
        return hasher.finalize()
    }

    /// The tools a `ToolLoading` tool added during the turn, which the model sees from the round after the one that loaded them.
    private var loadedTools: [any Tool] { tools.lazy.compactMap { ($0 as? any ToolLoading)?.loader.loaded }.first ?? [] }

    /// The tool `call` reaches and the arguments it is called with.
    private func reached(_ call: Transcript.ToolCall) -> (tool: any Tool, arguments: GeneratedContent)? {
        (tools + loadedTools).first { $0.name == call.toolName }.map { ($0, call.arguments) }
    }

    /// Whether the tool `call` reaches says its identical calls are expected.
    private func tolerates(_ call: Transcript.ToolCall) -> Bool { reached(call).map { RepeatTolerance.allows($0.tool, $0.arguments) } ?? false }

    /// Whether `call` reaches a tool that reads or acts on the screen.
    private func isScreen(_ call: Transcript.ToolCall) -> Bool { reached(call)?.tool is any ScreenCall }

    /// Whether the tool `call` reaches says this call only reads.
    private func reads(_ call: Transcript.ToolCall) -> Bool { reached(call).map { RepeatTolerance.reads($0.tool, $0.arguments) } ?? false }

    /// Whether `call` is a read that will run without asking anyone, so it may start beside its neighbors. A tool that does not say, or arguments that do not decode, mean no.
    private func runsUnasked(_ call: Transcript.ToolCall) async -> Bool {
        guard trust.unvouched(call.toolName, call.arguments) == nil, let reader = (tools + loadedTools).first(where: { $0.name == call.toolName }) as? any ConcurrentRead else { return false }
        return await Self.runsUnasked(reader, call.arguments)
    }

    private static func runsUnasked<T: ConcurrentRead>(_ tool: T, _ arguments: GeneratedContent) async -> Bool {
        guard let decoded = try? T.Arguments(arguments) else { return false }
        return await tool.runsUnasked(decoded)
    }

    /// Adds what the person wrote in a prompt to the trust ledger.
    private func learnGoal(_ entry: Transcript.Entry) {
        for words in Self.typedWords(in: entry) { trust.learn(goal: words) }
    }

    /// What the person wrote in a prompt. The app's context block, its own notes, attached file text, fold summaries, quoted text and widget card data are not the person's words.
    static func typedWords(in entry: Transcript.Entry) -> [String] {
        guard case .prompt(let prompt) = entry else { return [] }
        return prompt.segments.compactMap { segment in
            guard case .text(let text) = segment, !text.content.hasPrefix("<rick_context>"), !text.content.hasPrefix(SystemPrompt.notePrefix), !text.content.hasPrefix(AttachedFile.marker),
                  !text.content.hasPrefix(ContextCompactor.summaryHeader), !text.content.hasPrefix(ContextCompactor.cleanSummaryHeader), !text.content.contains(QuotedText.marker) else { return nil }
            return WidgetCard.typedWords(text.content)
        }
    }

    /// The turn's goal for the progress ledger: the person's first message on one line. O(size of the message).
    static func goal(of entry: Transcript.Entry) -> String {
        typedWords(in: entry).joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// `entries` with `ledger` added as a text segment of its own at the end of the last one, which the model reads last. A provider that caches the request marks the segments before it (`PlanState.splittingLedger`),
    /// since the ledger changes every round. Only the request changes, so the entries a caller keeps, records and compacts never hold a ledger. An entry that is neither a tool output nor a prompt is left as it is.
    static func carrying(_ ledger: String, on entries: [Transcript.Entry]) -> [Transcript.Entry] {
        guard let last = entries.last else { return entries }
        let added = Transcript.Segment.text(.init(content: "\n\n" + ledger))
        switch last {
        case .toolOutput(let output): return entries.dropLast() + [.toolOutput(.init(id: output.id, toolName: output.toolName, segments: output.segments + [added]))]
        case .prompt(let prompt): return entries.dropLast() + [.prompt(.init(segments: prompt.segments + [added]))]
        default: return entries
        }
    }

    /// Runs one call through the tool itself, which holds the gate, approval and failure ledger. A denial, a failure
    /// or arguments that do not decode become the output the model reads; only cancellation ends the turn.
    private func output(of call: Transcript.ToolCall, clock: TurnClock, until wallClock: Duration) async throws -> (text: String, images: [ImageSource]) {
        let everything = tools + loadedTools
        guard let tool = everything.first(where: { $0.name == call.toolName }) else {
            ToolTrace.CallScope.current?.fail()
            return (ToolNames.unknown(call.toolName, among: everything.map(\.name)), [])
        }
        let span = Perf.begin(.toolCall)
        defer { Perf.end(span, "tool=\(call.toolName)") }
        let grace = Self.nestedLoops.contains(call.toolName) ? .zero : budget.steerGrace
        do { return try await TaskControl.$task.withValue(turn ?? TaskControl.task) { try await stallGuarded(clock, limit: budget.toolStall, onStall: ToolStall(limit: budget.toolStall), steer: steer, steerGrace: grace, deadline: Self.nestedLoops.contains(call.toolName) ? nil : wallClock) { try await Self.invoke(tool, call.arguments, trust: trust) } } }
        catch is CancellationError { throw CancellationError() }
        catch is StepInterrupt {
            ToolTrace.CallScope.current?.stall()
            return ("Interrupted: the user sent a new message while \(call.toolName) was running, so Rick stopped waiting for it. It may have partly or fully taken effect. Verify the current state before repeating it; do not repeat it blindly.", [])
        }
        catch is WallClockSpent {
            ToolTrace.CallScope.current?.stall()
            emit(.notice("The \(call.toolName) call was stopped: the turn used its working time."))
            return ("Stopped: this turn used its working time, so Rick cancelled \(call.toolName) while it ran. It may have partly run. Check the current state before repeating it, and do not repeat it blindly.", [])
        }
        catch let stall as ToolStall {
            ToolTrace.CallScope.current?.stall()
            emit(.notice("The \(call.toolName) tool stopped responding."))
            return ("The \(call.toolName) tool gave no sign of progress for \(stall.limit.components.seconds) seconds, so Rick stopped waiting. It may have partly run. Check the current state before repeating it, and do not repeat it blindly.", [])
        }
        catch ChatError.declined(let reason) { ToolTrace.CallScope.current?.fail(refused: true); return (reason, []) }
        catch { ToolTrace.CallScope.current?.fail(); return (ToolFailureLedger.failureMessage(call.toolName, error), []) }
    }

    private static func invoke<T: Tool>(_ tool: T, _ arguments: GeneratedContent, trust: TrustLedger? = nil) async throws -> (text: String, images: [ImageSource]) {
        let checked = trust?.check(tool.name, arguments)
        if let reason = checked?.refusal { throw ChatError.declined(reason) }
        let decoded: T.Arguments
        do { decoded = try T.Arguments(arguments) }
        catch {
            let cleaned = withoutPlaceholders(arguments, of: tool) ?? arguments
            if let plain = try? T.Arguments(cleaned) { decoded = plain }
            else {
                guard let json = withEmptyFields(cleaned, of: tool), let filled = try? T.Arguments(GeneratedContent(json: json)) else {
                    throw ChatError.invalidRequest("The arguments did not match. \(expectation(of: tool))")
                }
                decoded = filled
            }
        }
        let output: T.Output
        do {
            output = try await TrustSeed.$current.withValue(trust?.keys ?? []) {
                // A loop nested in a call the pass may not cover (a crew, a desktop worker) starts a clean ledger of its own, so it keeps the outer call's answer.
                try await ApprovalScope.$outsidePass.withValue(ApprovalScope.outsidePass || checked?.passCovers == false) {
                    try await ApprovalScope.$turnChecked.withValue(trust != nil) {
                        try await ApprovalScope.$unvouched.withValue(trust?.unvouched(tool.name, arguments)) {
                            try await ApprovalScope.$hostOnly.withValue(trust?.vouchedByHost(tool.name, arguments) == true) { try await tool.call(arguments: decoded) }
                        }
                    }
                }
            }
        } catch {
            // A tool that throws after reading (an MCP server's own error text) still brought outside content in.
            let declined: Bool = if case ChatError.declined = error { true } else { false }
            if !declined, !(error is CancellationError) { trust?.failed(tool.name, arguments) }
            throw error
        }
        let result = text(ofResult: output)
        trust?.observe(tool.name, arguments, result: result)
        return (result, (output as? PictureResult)?.images ?? [])
    }

    /// The call without the fields that hold a placeholder word or null where a choice, number or flag belongs, so one left as "none" decodes as absent. Nil when there is none.
    private static func withoutPlaceholders(_ arguments: GeneratedContent, of tool: some Tool) -> GeneratedContent? {
        guard let data = try? JSONEncoder().encode(tool.parameters),
              let schema = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let fields = schema["properties"] as? [String: [String: Any]],
              var given = try? JSONSerialization.jsonObject(with: Data(arguments.jsonString.utf8)) as? [String: Any] else { return nil }
        let placeholders = given.filter { name, value in
            value is NSNull || ((value as? String)?.isPlaceholderArgument == true && (fields[name]?["type"] as? String != "string" || fields[name]?["enum"] != nil))
        }.keys
        guard !placeholders.isEmpty else { return nil }
        for name in placeholders { given[name] = nil }
        return (try? JSONSerialization.data(withJSONObject: given)).flatMap { try? GeneratedContent(json: String(decoding: $0, as: UTF8.self)) }
    }

    /// The call's JSON with every required scalar or list field it left out set to empty, so one forgotten field does not cost a round.
    /// Nil when nothing was missing or the schema cannot be read.
    private static func withEmptyFields(_ arguments: GeneratedContent, of tool: some Tool) -> String? {
        guard let data = try? JSONEncoder().encode(tool.parameters),
              let schema = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let fields = schema["properties"] as? [String: [String: Any]],
              var given = try? JSONSerialization.jsonObject(with: Data(arguments.jsonString.utf8)) as? [String: Any] else { return nil }
        let empties: [String: Any] = ["string": "", "integer": 0, "number": 0, "boolean": false, "array": [Any]()]
        let missing = (schema["required"] as? [String] ?? []).filter { given[$0] == nil }
        for name in missing { given[name] = (fields[name]?["type"] as? String).flatMap { empties[$0] } }
        guard !missing.isEmpty, missing.allSatisfy({ given[$0] != nil }), let json = try? JSONSerialization.data(withJSONObject: given) else { return nil }
        return String(decoding: json, as: UTF8.self)
    }

    /// Lets a model that left out a required field see which fields the tool takes.
    private static func expectation(of tool: some Tool) -> String {
        guard let data = try? JSONEncoder().encode(tool.parameters),
              let schema = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let fields = schema["properties"] as? [String: Any] else { return "Call it again with the fields it defines." }
        let required = Set(schema["required"] as? [String] ?? [])
        return "Fields: " + fields.keys.sorted().map { required.contains($0) ? "\($0) (required)" : $0 }.joined(separator: ", ") + "."
    }

    /// Opens the `any LanguageModel` existential so the decorator can wrap it.
    static func session(_ model: some LanguageModel, _ tools: [any Tool], _ entries: [Transcript.Entry]) -> LanguageModelSession {
        let session = LanguageModelSession(model: ContinuingModel(base: model, tools: ToolDefinitions(tools)), tools: tools, transcript: Transcript(entries: entries))
        session.transcriptErrorHandlingPolicy = .preserveTranscript
        return session
    }

    /// A round that ends the turn without a call or any visible text.
    private static func isSilent(_ produced: [Transcript.Entry]) -> Bool {
        !(produced.last.map(isCalls) ?? false) && text(of: produced).allSatisfy(\.isWhitespace)
    }

    private static func isCalls(_ entry: Transcript.Entry) -> Bool { if case .toolCalls = entry { true } else { false } }

    /// The one place that separates two blocks of text: a single blank line, whatever line breaks either side already carries.
    private static func join(_ first: String, _ second: String) -> String {
        var head = Substring(first), tail = Substring(second)
        while head.last?.isWhitespace == true { head.removeLast() }
        while tail.first?.isNewline == true { tail.removeFirst() }
        return head.isEmpty ? String(tail) : tail.isEmpty ? String(head) : head + "\n\n" + tail
    }

    static let pictureNote = "\n[earlier screenshot omitted]"
    static let unseenPictureNote = "\n[image omitted: the selected model has no image input]"

    /// Pictures a request keeps once some are dropped. Anthropic's computer use guidance keeps the last three. Unmeasured.
    static let pictureKeep = 3
    /// Pictures that pile up before the next drop. An act returns a screenshot every round, so a request holds between `pictureKeep` and `pictureKeep + pictureBatch - 1` = 5 pictures.
    /// Dropping one a round would change the prefix, and so cost the provider's cache from the oldest kept result on, every round; dropping three at a time does it every third round. Unmeasured.
    static let pictureBatch = 3

    /// Tool results with a picture are sent whole until `block` more than `keep` have piled up, then every one but the newest `keep` is sent with `pictureNote` in its place,
    /// and the next prune comes `block` pictures later. The pictures dropped are always the oldest ones and their number only grows with the pictures the conversation has, so a result sent as a note stays one in every later request,
    /// from this turn and from the replay of it, and the older prefix is the same for `block` rounds in a row. Only a fold of the oldest turns, which rewrites the head anyway, can bring a picture back.
    /// Two passes, O(entries + segments); the entries themselves are left as recorded.
    static func keepingRecentPictures(_ entries: [Transcript.Entry], keep: Int = TurnLoop.pictureKeep, block: Int = TurnLoop.pictureBatch) -> [Transcript.Entry] {
        func isPicture(_ segment: Transcript.Segment) -> Bool { if case .attachment = segment { true } else { false } }
        func hasPicture(_ entry: Transcript.Entry) -> Transcript.ToolOutput? {
            if case .toolOutput(let output) = entry, output.segments.contains(where: isPicture) { output } else { nil }
        }
        let total = entries.reduce(0) { $0 + (hasPicture($1) == nil ? 0 : 1) }
        var toPrune = max(total - keep, 0) / max(block, 1) * max(block, 1)
        var result = entries
        for index in entries.indices where toPrune > 0 {
            guard let output = hasPicture(entries[index]) else { continue }
            toPrune -= 1
            result[index] = .toolOutput(.init(id: output.id, toolName: output.toolName, segments: output.segments.map { isPicture($0) ? .text(.init(content: pictureNote)) : $0 }))
        }
        return result
    }

    private static func text(of entries: [Transcript.Entry]) -> String {
        var result = ""
        for case .response(let response) in entries {
            for case .text(let text) in response.segments { result += text.content }
        }
        return result
    }

    private static func text(ofResult output: some PromptRepresentable) -> String {
        switch output {
        case let text as String: text
        case let result as any ToolResultText: result.resultText
        default: "The tool returned a result Rick cannot read."
        }
    }
}

/// A tool output the loop can read back as text when it records the step.
package protocol ToolResultText { var resultText: String { get } }

/// A tool output with pictures beside its text, such as a screenshot. The loop records `text` as the step's result and sends each picture in the tool result
/// to a model that reads images; any other model gets the text alone. A tool builds one with `PictureResult(text, images: [ImageSource(mediaType: "image/jpeg", base64Data: data.base64EncodedString())])`.
public struct PictureResult: PromptRepresentable, ToolResultText, Sendable {
    package var text: String
    package var images: [ImageSource]
    public init(_ text: String, images: [ImageSource] = []) { self.text = text; self.images = images }
    package var resultText: String { text }
    public var promptRepresentation: Prompt { Prompt(text) }
}

extension Transcript.ToolOutput {
    /// A tool output has no field for a failure, so the id of its result text carries it, after this prefix and before a fresh UUID. No provider reads a segment id, and the segment keeps its text, so the failure words stay as they were.
    package static let failedSegmentPrefix = "rick.tool-failed."

    /// The text segment of a result, tagged when the call failed.
    package static func result(_ text: String, failed: Bool) -> Transcript.Segment {
        .text(failed ? .init(id: failedSegmentPrefix + UUID().uuidString, content: text) : .init(content: text))
    }

    /// True when the call failed: a provider with a flag for it sets it, so the model reads a failure as one.
    package var failed: Bool { segments.contains { if case .text(let text) = $0 { text.id.hasPrefix(Self.failedSegmentPrefix) } else { false } } }
}

extension String {
    /// A word a model writes for an argument it has nothing to put in.
    package var isPlaceholderArgument: Bool {
        let word = trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return word.isEmpty || ["none", "null", "nil", "undefined", "n/a"].contains(word)
    }
}
