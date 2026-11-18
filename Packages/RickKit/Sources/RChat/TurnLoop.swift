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

/// What one turn may spend. It is checked between rounds and between calls, never inside one, so a call that started always finishes.
public struct TurnBudget: Equatable, Codable, Sendable {
    /// Rounds bound a turn whose rounds make few calls, and tool calls bound a round that makes many. A tool gate counts against `toolCalls` too.
    /// Desktop work is many small looks and acts, so the limits are sized for it, and `ComputerBudget` still caps the actions themselves.
    public var rounds = 48
    public var toolCalls = 120
    public var outputTokens = 64_000
    /// Working time, which does not include waiting for the person to answer an approval.
    public var wallClock = Duration.seconds(30 * 60)
    /// Working time after which the model is told once to finish or say what blocks it. Unlike `wallClock`, it stops nothing.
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

/// What a turn has already warned the model about. A warning expires once a full `CallWindow` of calls has passed without new trouble,
/// so a later problem gets a warning of its own instead of ending the turn.
struct Warnings {
    var repeated = false, cycled = false
    private var calm = 0

    mutating func counted(trouble: Bool) {
        calm = trouble ? 0 : calm + 1
        if calm >= CallWindow.size { repeated = false; cycled = false }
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

/// Rick's own tool loop. Every round ends at the model's first tool call; Rick then runs the calls in the order the model
/// made them and starts the next round from the extended transcript, in the same session so its key-value cache survives.
struct TurnLoop: Sendable {
    static let continueMarker = "\u{1}rick-continue"
    /// The same tool with the same arguments this many times in a row is a loop, not progress.
    static let repeatLimit = 3
    /// Tools that run a loop of their own. They stop at once for a new message and keep the work they finished.
    static let nestedLoops: Set<String> = ["desktop_worker"]
    /// The model reads this after the words of a reply a new message cut short, and it also replays with later turns. The person never sees it.
    static let interruptedMark = "\n[Interrupted by the user's new message. Answer that message only. Do not finish, summarize or mention the cut reply unless the message asks.]"
    /// Returned for the calls that follow a hand-back, so the model looks again before it acts on a screen the person may have changed.
    static let handedBackNote = "Not run: the user took control and has handed it back, so the screen may have changed. Observe the current state first, then continue the task from there."
    /// Every message the app writes into the conversation opens the same way, so the model can trust it.
    static func note(_ words: String) -> String { SystemPrompt.notePrefix + " " + words }
    static let finalAnswerNudge = note("Give your final answer to the user now.")
    static let continueNudge = note("Continue now. Execute the required tool calls and only send your final answer after completing the task.")
    static let degenerateFinalNudge = note("Your previous message ended the turn with a fragment that is not a usable answer. If the task is unfinished, continue it and then give the complete answer. If that fragment WAS your complete answer, send it again exactly as before.")
    /// Nudges per turn, shared by every kind, so a model that ignores them cannot stretch the turn.
    static let nudgeCap = 2
    static let lowMemory = "Your Mac is critically low on memory, so the on-device model can't run right now. Close some apps, then ask again."

    let model: any LanguageModel
    let tools: [any Tool]
    let options: GenerationOptions
    let reasons: Bool
    var budget = TurnBudget()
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
    }

    func run(history: [Transcript.Entry], prompt: Prompt, promptEntry: Transcript.Entry) async throws -> Outcome {
        var entries = history + [promptEntry], added = [promptEntry]
        var turnStart = history.count
        var text = "", thinking = "", tokens = 0, spent = 0, rounds = 0
        var ran: [String] = []
        var streak: (key: String, result: Int, count: Int) = ("", 0, 0), looping = false
        var unsure: String?
        var seen: [String: (result: Int, call: Int)] = [:]
        var fragment: String?
        var window = CallWindow(), warnings = Warnings(), cycling: String?, checkpointed = false
        var nudges = 0, pendingNudge: String?
        var ending: (reason: TurnLimit, skipped: [String], cycling: String?)?
        var restarts = 0
        let plan = tools.lazy.compactMap { ($0 as? any PlanCarrying)?.plan }.first
        if let seed { trust.adopt(seed); history.forEach(learnGoal) } else { entries.forEach(learnGoal) }
        let clock = TurnClock(toolCalls: budget.toolCalls, now: now)
        let lease = sessions.lease(model: model, tools: tools)
        defer { lease.end() }
        // The round at `budget.rounds` exists only to wrap up an ending that no round of its own reached, and it always returns.
        var index = 0
        while true {
            defer { index += 1 }
            try Task.checkCancellation()
            if ending == nil, index == budget.rounds || clock.elapsed >= budget.wallClock { ending = (index == budget.rounds ? TurnLimit.rounds : .wallClock, [], nil) }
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
                let words = SteerQueue.joined(steered)
                addPrompt(words, steered: true)
                // What the person sent is their own words; what a task steered by the model sent is not.
                steered.filter { !$0.fromModel }.forEach { trust.learn(goal: $0.text) }
                emit(.steered(words))
            }
            // A recoverable failure repeats this model round only. Tools run after a round ends, so nothing outward runs twice.
            // A new message cuts the round short instead: it keeps the words already shown, takes the message in, and starts the round again without spending the budget.
            func modelRound() async throws -> (produced: [Transcript.Entry], outputTokens: Int) {
                var failures: [ErrorClass: Int] = [:], squeeze = 1.0
                while true {
                    try Task.checkCancellation()
                    foldSteer()
                    if let context, squeeze < 1 || !lease.fits(entries, limit: context.limit) {
                        let fitted = try await context.fit(entries, turnStart: turnStart, squeeze: squeeze)
                        if fitted.changed {
                            entries = fitted.entries; turnStart = fitted.turnStart
                            seen = [:]
                            if fitted.requestClipped, index == 0, turnStart == entries.count - 1, case .prompt(let request) = entries[turnStart] { next = try LocalTranscript.prompt(forSegments: request.segments) }
                            emit(.contextTrimmed)
                        }
                    }
                    let visible = VisibleText()
                    do { return try await TurnTag.$current.withValue(TurnTag(turn: turn, round: rounds)) { try await step(Self.keepingRecentPictures(carriesPrompt ? Array(entries.dropLast()) : entries), prompt: next, text: text + gap, thinking: thinking, clock: clock, lease: lease, visible: visible, steer: restarts < SteerQueue.maxItems ? steer : nil, allowsTools: toolsAllowed) } }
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
                        case .retry(let delay):
                            failures[kind, default: 0] += 1
                            emit(.retrying(attempt: failures[kind, default: 0], delay: delay, reason: kind.retryReason))
                            try await pause(delay)
                        case .compact where context != nil: failures[kind, default: 0] += 1; squeeze = 0.75
                        case .compact, .reportToModel, .stop: throw error
                        }
                    }
                }
            }
            if let ending {
                addPrompt(wrapUp(ending.reason))
                // The wrap-up is a courtesy: if it fails or says nothing, the turn still ends with the plain account.
                let plain = { stopped(ending.reason, rounds: rounds, ran: ran, skipped: ending.skipped, cycling: ending.cycling, text: text, added: added, tokens: tokens) }
                let wrapped: (produced: [Transcript.Entry], outputTokens: Int)
                do { wrapped = try await modelRound() } catch { try Task.checkCancellation(); return plain() }
                let produced = wrapped.produced.filter { !Self.isCalls($0) }
                if Self.isSilent(produced) { return plain() }
                keep(produced)
                return Outcome(added: added + produced, outputTokens: wrapped.outputTokens, rounds: rounds, limit: ending.reason)
            }
            if let nudge = pendingNudge { addPrompt(nudge); pendingNudge = nil }
            var round = try await modelRound()
            // A retry that fails leaves the round empty, so the turn ends with the notice below instead of an error.
            func retry(saying words: String) async throws {
                addPrompt(words)
                do { round = try await modelRound() } catch { try Task.checkCancellation(); round = (produced: [], outputTokens: round.outputTokens) }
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
                let notice = sessions.isCritical ? Self.lowMemory : "The model returned an empty reply. Ask again, or switch to another model."
                emit(.textSnapshot(Self.join(text, notice)))
                added.append(noted(notice))
                return Outcome(added: added, outputTokens: round.outputTokens, rounds: rounds)
            }
            let said = Self.text(of: round.produced)
            if said.count >= RickLimits.Reply.discardFrom, ReplyText.isRunaway(said) {
                let notice = "The model's reply degenerated into a repetition loop and was cut off. Ask again, or switch to another model."
                emit(.textSnapshot(Self.join(text, notice)))
                added.append(noted(notice))
                return Outcome(added: added, outputTokens: round.outputTokens, rounds: rounds)
            }
            entries += round.produced; added += round.produced; keep(round.produced)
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
                   let nudge = ReplyText.announcesNextStep(said) ? Self.continueNudge : !nudged && !ran.isEmpty && ReplyText.isFragment(said) ? Self.degenerateFinalNudge : nil {
                    nudges += 1
                    pendingNudge = nudge
                    if nudge == Self.degenerateFinalNudge { fragment = said.trimmingCharacters(in: .whitespacesAndNewlines) }
                    continue
                }
                if toolsAllowed, index + 1 < budget.rounds, !ReplyText.statesBlock(said), let words = plan?.reminder() {
                    pendingNudge = Self.note(words)
                    continue
                }
                return Outcome(added: added, outputTokens: tokens, rounds: rounds)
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
                let scopes = batch.map { _ in ToolTrace.CallScope() }
                let outputs = try await withThrowingTaskGroup(of: (Int, (text: String, images: [ImageSource])).self) { group in
                    for (position, item) in batch.enumerated() where item.notRun == nil { group.addTask { (position, try await ToolTrace.CallScope.$current.withValue(scopes[position]) { try await self.output(of: item.call, clock: clock) }) } }
                    return try await group.reduce(into: [Int: (text: String, images: [ImageSource])]()) { $0[$1.0] = $1.1 }
                }
                for (position, item) in batch.enumerated() {
                    let call = item.call
                    var result = item.notRun ?? ""
                    var pictures: [ImageSource] = []
                    if let produced = outputs[position] {
                        unsure = item.effect == .acts && scopes[position].stalled ? item.key : nil
                        var notes = [produced.text]
                        if model.capabilities.contains(.vision) { pictures = produced.images }
                        switch item.effect {
                        case .tolerant: break
                        case .acts:
                            // The result of an effect differs every time (a message id), so only the call itself repeats. The decision loop refuses the repeat before it runs.
                            streak = (item.key, 0, streak.key == item.key && streak.result == 0 ? streak.count + 1 : 1)
                        case .reads:
                            // A read repeats when it gives the same result again: a read whose result changed is progress.
                            let signature = Self.signature(of: produced), first = seen[item.key]?.result == signature ? seen[item.key]?.call : nil
                            seen[item.key] = (signature, first ?? ran.count + 1)
                            if let first, produced.images.isEmpty, produced.text.count >= RickLimits.Loop.stubFrom { notes = [Self.stub(of: call, first: first)] }
                            streak = (item.key, signature, streak.key == item.key && streak.result == signature ? streak.count + 1 : 1)
                            let pattern = window.add(key: item.key + "\u{0}" + String(signature), label: item.operation)
                            warnings.counted(trouble: pattern != nil || streak.count >= Self.repeatLimit)
                            if streak.count >= Self.repeatLimit {
                                if warnings.repeated, haltsOnLoop { looping = true }
                                warnings.repeated = true; notes.append(Self.repeatNote(call.toolName, streak.count) + (plan?.replanHint ?? ""))
                            }
                            if let pattern {
                                if warnings.cycled, haltsOnLoop { cycling = pattern }
                                warnings.cycled = true; notes.append(Self.cycleNote(pattern) + (plan?.replanHint ?? ""))
                            }
                        }
                        if let plan, call.toolName != UpdatePlanArguments.toolName {
                            let inner = Self.effective(call)
                            if scopes[position].failed {
                                if let words = plan.failure(route: item.operation, reads: item.effect == .reads, evidence: produced.text) { notes.append(Self.note(words)) }
                            } else if item.effect == .acts {
                                plan.record(.init(tool: inner.name, arguments: Self.recorded(inner.arguments.jsonString), app: Self.app(in: inner.arguments)))
                            }
                        }
                        if !checkpointed, let at = budget.checkpoint, clock.elapsed >= at { checkpointed = true; notes.append(Self.checkpointNote) }
                        result = notes.joined(separator: "\n\n")
                        ran.append(call.toolName)
                    }
                    let omitted = outputs[position]?.images.isEmpty == false ? "\n[image omitted]" : ""
                    emit(.toolDetail(id: scopes[position].step ?? call.id, name: call.toolName, arguments: Self.recorded(call.arguments.jsonString), result: Self.recordedResult(result + omitted)))
                    let entry = Transcript.Entry.toolOutput(.init(id: call.id, toolName: call.toolName, segments: [.text(.init(content: result))] + pictures.compactMap { try? LocalTranscript.image($0) }.map { .attachment(.init(content: .image(.init($0)))) }))
                    entries.append(entry); added.append(entry); keep([entry])
                }
            }
            for call in calls {
                try Task.checkCancellation()
                let together = await runsUnasked(call)
                if !together { try await settle() }
                if try await TaskControl.shared.checkpoint(TaskControl.shared.holdKey(turn ?? TaskControl.task), clock: clock) { handedBack = true }
                let inner = Self.effective(call)
                let key = Self.key(of: inner)
                let effect: Effect = tolerates(call) ? .tolerant : together || reads(call) ? .reads : .acts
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
                } else if effect == .acts, unsure == key {
                    notRun = "Not run: the identical call timed out or was interrupted, so it may already have happened. Check the current state to see whether it did before trying it again."
                } else if held {
                    notRun = "Not run: the user sent a new message first. Reconsider in light of it."
                } else if handedBack {
                    notRun = Self.handedBackNote
                } else {
                    queuedRuns += 1
                }
                queued.append((call, key, Self.operation(inner.name, inner.arguments), effect, notRun))
                if !together { try await settle() }
            }
            try await settle()
            if !skipped.isEmpty { ending = (halted, skipped, cycling) } else if spent >= budget.outputTokens { ending = (TurnLimit.outputTokens, [], nil) }
        }
    }

    /// What ran out, as a clause that follows "this turn". Nil for a loop, which is not a budget.
    private func exhausted(_ reason: TurnLimit) -> String? {
        switch reason {
        case .rounds: "used its limit of \(budget.rounds) model rounds"
        case .toolCalls: "used its limit of \(budget.toolCalls) tool calls"
        case .outputTokens: "used its limit of \(budget.outputTokens) output tokens"
        case .wallClock: "used its \(Self.spoken(budget.wallClock)) of working time"
        case .repeated: nil
        }
    }

    /// What the model reads for the one round that follows a stop. It may not call tools.
    private func wrapUp(_ reason: TurnLimit) -> String {
        Self.note("this turn \(exhausted(reason) ?? "kept repeating the same steps"), so no more tools can run. In a short reply, say what you finished, what is left, and how the user can continue.")
    }

    /// Ends the turn at an exhausted budget with a plain account of what ran and what did not. A loop gets a short line, with the repeated calls counted once.
    private func stopped(_ reason: TurnLimit, rounds: Int, ran: [String], skipped: [String], cycling: String? = nil, text: String, added: [Transcript.Entry], tokens: Int) -> Outcome {
        let limit = exhausted(reason)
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
    private func keep(_ added: [Transcript.Entry]) {
        for entry in added { emit(Self.replayed(entry, by: provider).map(ModelStreamEvent.recorded) ?? .unrecorded) }
    }

    /// The reply that ends a turn the model did not finish, and the replay's copy of it.
    private func noted(_ notice: String) -> Transcript.Entry {
        let entry = Transcript.Entry.response(.init(segments: [.text(.init(content: notice))]))
        keep([entry])
        return entry
    }

    /// `entry` as the replay keeps it, or nil when it cannot be repeated exactly: a picture, a text over the limit, or an entry of another kind. O(size of the entry).
    static func replayed(_ entry: Transcript.Entry, by producer: String?) -> Replay.Entry? {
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
        case .response(let item): return words(item.segments).map { .response($0) }
        case .toolCalls(let calls):
            let json = calls.map(\.arguments.jsonString)
            guard json.allSatisfy({ $0.utf8.count <= replayLimit }) else { return nil }
            return .calls(zip(calls, json).map { Replay.Call(id: $0.id, name: $0.toolName, arguments: Redaction.redact($1, mask: Redaction.hidden)) })
        case .toolOutput(let item):
            guard let text = words(item.segments), text.utf8.count <= replayLimit else { return nil }
            return .output(id: item.id, tool: item.toolName, text: Redaction.redact(text, mask: Redaction.hidden))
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

    private static func repeatNote(_ tool: String, _ count: Int) -> String {
        note("\(tool) gave the same result \(count) times in a row. Use the result you have, or try a different approach. Do not repeat the call unchanged.")
    }

    /// Stands in for a large result that came back byte for byte as it did for call `first`, so the transcript does not carry it twice.
    private static func stub(of call: Transcript.ToolCall, first: Int) -> String {
        "[Same result as call \(first): \(call.toolName) \(call.arguments.jsonString.brief(120)). Use that result.]"
    }

    private static func cycleNote(_ pattern: String) -> String {
        note("your recent calls were \(pattern), a cycle rather than progress. Do not repeat it. Try a different approach, or tell the user now what you did and what is blocking you.")
    }

    private static let checkpointNote = note("this is taking long. Finish, or tell the user what is blocking you.")

    /// The tool a call really runs: `use_tool` carries the deferred tool's name and arguments in its own.
    private static func effective(_ call: Transcript.ToolCall) -> (name: String, arguments: GeneratedContent) {
        guard call.toolName == "use_tool",
              let name = try? call.arguments.value(String.self, forProperty: "tool"),
              let json = try? call.arguments.value(String.self, forProperty: "argumentsJSON"),
              let arguments = try? GeneratedContent(json: json.isEmpty ? "{}" : json) else { return (call.toolName, call.arguments) }
        return (name, arguments)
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
    private static func key(of call: (name: String, arguments: GeneratedContent)) -> String { call.name + "\u{0}" + canonical(call.arguments) }

    private static func canonical(_ arguments: GeneratedContent) -> String {
        let json = arguments.jsonString
        guard let value = try? JSONSerialization.jsonObject(with: Data(json.utf8), options: .fragmentsAllowed),
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .fragmentsAllowed]) else { return json }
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
        let session = lease.take(entries) ?? Self.session(model, lease.tools, entries)
        let baseline = session.usage
        var shown = text, shownThinking = thinking, tokens = 0, called = false
        let started = ContinuousClock.now
        var firstToken: Duration?, input = (total: 0, cached: 0), reasoned = 0, measured = false, finished = false
        defer {
            let result = finished ? "finished" : Task.isCancelled ? "cancelled" : "failed"
            let usage = measured ? "\(input.total) input tokens, \(input.cached) cached, \(reasoned) reasoning tokens" : "usage not reported"
            RickLog.info("model round \(result): \(usage), first token \(firstToken.map { $0.formatted(.units(allowed: [.milliseconds], width: .abbreviated)) } ?? "never")\(TurnTag.logSuffix)")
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
                visible.text = snapshot.content
                let latest = text + snapshot.content
                if latest != shown { shown = latest; emit(.textSnapshot(latest)) }
            }
        } catch let error as LanguageModelSession.ToolCallError where error.underlyingError is StepYield {}
        // A name no tool has makes the session throw a bare ParsingError, in either order against a shim's yield. Unlike unparseable
        // arguments, it leaves the call as the transcript's last entry, so it ends the round like a yield and `output(of:)` answers it.
        catch is GeneratedContent.ParsingError where session.transcript.last.map(Self.isCalls) == true {}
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
        if let call = produced.firstIndex(where: Self.isCalls) {
            produced = Array(produced[...call])
            let latest = text + Self.text(of: produced)
            if latest != shown { emit(.textSnapshot(latest)) }
        }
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

    /// How the loop guard judges the repeats of a call: not at all, by the result they give, or by the call alone.
    enum Effect { case tolerant, reads, acts }

    /// What a read's result is for repeat detection: its text and every picture, so the same words over a changed screen are progress. O(size of the result).
    private static func signature(of output: (text: String, images: [ImageSource])) -> Int {
        var hasher = Hasher()
        hasher.combine(output.text)
        for image in output.images { hasher.combine(image.base64Data) }
        return hasher.finalize()
    }

    /// The tool `call` reaches and the arguments it is called with. A deferred tool is reached through `use_tool`, which answers for it.
    private func reached(_ call: Transcript.ToolCall) -> (tool: any Tool, arguments: GeneratedContent)? {
        let direct = tools.first { $0.name == call.toolName }
        guard let tool = direct ?? tools.first(where: { $0.name == "use_tool" }) else { return nil }
        return (tool, direct == nil ? Self.bridged(call).arguments : call.arguments)
    }

    /// Whether the tool `call` reaches says its identical calls are expected.
    private func tolerates(_ call: Transcript.ToolCall) -> Bool { reached(call).map { RepeatTolerance.allows($0.tool, $0.arguments) } ?? false }

    /// Whether the tool `call` reaches says this call only reads.
    private func reads(_ call: Transcript.ToolCall) -> Bool { reached(call).map { RepeatTolerance.reads($0.tool, $0.arguments) } ?? false }

    /// A call to a deferred tool by its own name, as a call to `use_tool` for it.
    private static func bridged(_ call: Transcript.ToolCall) -> Transcript.ToolCall {
        call.toolName == "use_tool" ? call : Transcript.ToolCall(id: call.id, toolName: "use_tool", arguments: GeneratedContent(properties: ["tool": call.toolName, "argumentsJSON": call.arguments.jsonString]))
    }

    /// Whether `call` is a read that will run without asking anyone, so it may start beside its neighbors. A tool that does not say, or arguments that do not decode, mean no.
    private func runsUnasked(_ call: Transcript.ToolCall) async -> Bool {
        guard let reader = tools.first(where: { $0.name == call.toolName }) as? any ConcurrentRead else { return false }
        return await Self.runsUnasked(reader, call.arguments)
    }

    private static func runsUnasked<T: ConcurrentRead>(_ tool: T, _ arguments: GeneratedContent) async -> Bool {
        guard let decoded = try? T.Arguments(arguments) else { return false }
        return await tool.runsUnasked(decoded)
    }

    /// Adds what the person wrote in a prompt to the trust ledger. The app's context block, its own notes, attached file text and widget card data are not the person's words.
    private func learnGoal(_ entry: Transcript.Entry) {
        guard case .prompt(let prompt) = entry else { return }
        for case .text(let segment) in prompt.segments where !segment.content.hasPrefix("<rick_context>") && !segment.content.hasPrefix(SystemPrompt.notePrefix) && !segment.content.hasPrefix(AttachedFile.marker) { trust.learn(goal: WidgetCard.typedWords(segment.content)) }
    }

    /// Runs one call through the tool itself, which holds the gate, approval and failure ledger. A denial, a failure
    /// or arguments that do not decode become the output the model reads; only cancellation ends the turn.
    private func output(of call: Transcript.ToolCall, clock: TurnClock) async throws -> (text: String, images: [ImageSource]) {
        guard let tool = tools.first(where: { $0.name == call.toolName }) else {
            // A deferred tool called by its own name runs through use_tool, which also answers a name nothing has.
            if tools.contains(where: { $0.name == "use_tool" }) { return try await output(of: Self.bridged(call), clock: clock) }
            ToolTrace.CallScope.current?.fail()
            return (ToolNames.unknown(call.toolName, among: tools.map(\.name)), [])
        }
        let span = Perf.begin(.toolCall)
        defer { Perf.end(span, "tool=\(call.toolName)") }
        let grace = Self.nestedLoops.contains(call.toolName) ? .zero : budget.steerGrace
        do { return try await TaskControl.$task.withValue(turn ?? TaskControl.task) { try await stallGuarded(clock, limit: budget.toolStall, onStall: ToolStall(limit: budget.toolStall), steer: steer, steerGrace: grace) { try await Self.invoke(tool, call.arguments, trust: trust, values: tools.lazy.compactMap { ($0 as? any ValueCarrying)?.values }.first) } } }
        catch is CancellationError { throw CancellationError() }
        catch is StepInterrupt {
            ToolTrace.CallScope.current?.stall()
            return ("Interrupted: the user sent a new message while \(call.toolName) was running, so Rick stopped waiting for it. It may have partly or fully taken effect. Verify the current state before repeating it; do not repeat it blindly.", [])
        }
        catch let stall as ToolStall {
            ToolTrace.CallScope.current?.stall()
            emit(.notice("The \(call.toolName) tool stopped responding."))
            return ("The \(call.toolName) tool gave no sign of progress for \(stall.limit.components.seconds) seconds, so Rick stopped waiting. It may have partly run. Check the current state before repeating it, and do not repeat it blindly.", [])
        }
        catch ChatError.declined(let reason) { ToolTrace.CallScope.current?.fail(); return (reason, []) }
        catch { ToolTrace.CallScope.current?.fail(); return (ToolFailureLedger.failureMessage(call.toolName, error), []) }
    }

    /// With `values`, `{{name}}` in the arguments is filled first, and the result is remembered for `keep`. A name nothing keeps is reported after the result.
    private static func invoke<T: Tool>(_ tool: T, _ arguments: GeneratedContent, trust: TrustLedger? = nil, values: TurnValues? = nil) async throws -> (text: String, images: [ImageSource]) {
        let (arguments, unknown) = values?.resolve(arguments) ?? (arguments, [])
        if let reason = trust?.violation(tool.name, arguments) { throw ChatError.declined(reason) }
        let decoded: T.Arguments
        do { decoded = try T.Arguments(arguments) }
        catch {
            guard let json = withEmptyFields(arguments, of: tool), let filled = try? T.Arguments(GeneratedContent(json: json)) else {
                throw ChatError.invalidRequest("The arguments did not match. \(expectation(of: tool))")
            }
            decoded = filled
        }
        let output = try await TrustSeed.$current.withValue(trust?.keys ?? []) { try await tool.call(arguments: decoded) }
        let result = text(ofResult: output)
        trust?.observe(tool.name, arguments, result: result)
        if !(tool is any ValueCarrying) { values?.record(result: result) }
        return (unknown.isEmpty ? result : result + "\n[No kept value named \(unknown.joined(separator: ", ")), so the text stayed as typed.]", (output as? PictureResult)?.images ?? [])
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

    /// Tool results with a picture are sent whole until `block` more than `keep` have piled up, then every one but the newest `keep` is sent with a short note in its place,
    /// and the next prune comes `block` pictures later. The older prefix is the same for `block` rounds in a row, so the provider's message cache survives them.
    /// Two passes, O(entries + segments); the entries themselves are left as recorded.
    static func keepingRecentPictures(_ entries: [Transcript.Entry], keep: Int = 2, block: Int = 4) -> [Transcript.Entry] {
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
