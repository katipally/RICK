import Foundation
import FoundationModels
import RHome
import os

/// Thrown by `YieldShim` to end a round at the model's tool call, so Rick runs the call instead of the session.
struct StepYield: Error {}

/// Shows the model a tool's name and schema but never runs it.
struct YieldShim: Tool {
    typealias Arguments = GeneratedContent
    let base: any Tool
    var name: String { base.name }
    var description: String { base.description }
    var parameters: GenerationSchema { base.parameters }
    var includesSchemaInInstructions: Bool { base.includesSchemaInInstructions }
    func call(arguments: GeneratedContent) async throws -> String { throw StepYield() }
}

/// A session cannot continue without a prompt, so a round after a tool run carries `TurnLoop.continueMarker`.
/// This strips it before the base model sees the transcript, which then ends on the tool output.
struct ContinuingModel<Base: LanguageModel>: LanguageModel {
    struct Config: Hashable, Sendable { var base: Base.Executor.Configuration }
    typealias Executor = ContinuingExecutor<Base>
    var base: Base
    var capabilities: LanguageModelCapabilities { base.capabilities }
    var executorConfiguration: Config { Config(base: base.executorConfiguration) }
}

struct ContinuingExecutor<Base: LanguageModel>: LanguageModelExecutor {
    typealias Configuration = ContinuingModel<Base>.Config
    typealias Model = ContinuingModel<Base>
    let inner: Base.Executor
    init(configuration: Configuration) throws { inner = try Base.Executor(configuration: configuration.base) }

    func prewarm(model: Model, transcript: Transcript) { inner.prewarm(model: model.base, transcript: transcript) }

    func respond(to request: LanguageModelExecutorGenerationRequest, model: Model, streamingInto channel: LanguageModelExecutorGenerationChannel) async throws {
        var request = request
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
    public var rounds = 16
    public var toolCalls = 48
    public var outputTokens = 64_000
    /// Working time, which does not include waiting for the person to answer an approval.
    public var wallClock = Duration.seconds(30 * 60)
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
    /// Desktop work is many small looks and acts, so it gets more rounds and calls. `ComputerBudget` still caps the actions themselves.
    public static let desktop: TurnBudget = { var budget = TurnBudget(); budget.rounds = 48; budget.toolCalls = 120; return budget }()
}

/// Rick's own tool loop. Every round ends at the model's first tool call; Rick then runs the calls in the order the model
/// made them and starts the next round from the extended transcript, in the same session so its key-value cache survives.
struct TurnLoop: Sendable {
    static let continueMarker = "\u{1}rick-continue"
    /// The same tool with the same arguments this many times in a row is a loop, not progress.
    static let repeatLimit = 3
    /// Tools that run a loop of their own. They stop at once for a new message and keep the work they finished.
    static let nestedLoops: Set<String> = ["desktop_worker"]
    /// The model reads this after the words of a reply a new message cut short. The person never sees it.
    static let interruptedMark = "\n[Interrupted by the user's new message.]"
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
        var lastCall: (key: String, count: Int) = ("", 0), looping = false
        var restarts = 0
        let clock = TurnClock(toolCalls: budget.toolCalls, now: now)
        let lease = sessions.lease(model: model, tools: tools)
        defer { lease.end() }
        for index in 0..<budget.rounds {
            try Task.checkCancellation()
            if clock.elapsed >= budget.wallClock { return stopped(.wallClock, rounds: rounds, ran: ran, skipped: [], text: text, added: added, tokens: tokens) }
            rounds += 1
            var next = index == 0 ? prompt : Prompt(Self.continueMarker)
            var carriesPrompt = index == 0
            func foldSteer() {
                let steered = steer?.drain() ?? []
                guard !steered.isEmpty else { return }
                let words = SteerQueue.joined(steered)
                let entry = Transcript.Entry.prompt(.init(segments: [.text(.init(content: words))]))
                entries.append(entry); added.append(entry)
                next = Prompt(words); carriesPrompt = true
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
                            if fitted.requestClipped, index == 0, turnStart == entries.count - 1, case .prompt(let request) = entries[turnStart] { next = try LocalTranscript.prompt(forSegments: request.segments) }
                            emit(.contextTrimmed)
                        }
                    }
                    let visible = VisibleText()
                    do { return try await step(carriesPrompt ? Array(entries.dropLast()) : entries, prompt: next, text: text, thinking: thinking, clock: clock, lease: lease, visible: visible, steer: restarts < SteerQueue.maxItems ? steer : nil) }
                    catch is StepInterrupt {
                        restarts += 1
                        if !visible.thinking.isEmpty { thinking = visible.thinking }
                        if !visible.text.allSatisfy(\.isWhitespace) {
                            let entry = Transcript.Entry.response(.init(segments: [.text(.init(content: visible.text + Self.interruptedMark))]))
                            entries.append(entry); added.append(entry); text += visible.text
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
            var round = try await modelRound()
            if Self.isSilent(round.produced), !sessions.isCritical { round = try await modelRound() }
            if Self.isSilent(round.produced) {
                let notice = sessions.isCritical ? Self.lowMemory : "The model returned an empty reply. Ask again, or switch to another model."
                emit(.textSnapshot(Self.join(text, notice)))
                added.append(.response(.init(segments: [.text(.init(content: notice))])))
                return Outcome(added: added, outputTokens: round.outputTokens, rounds: rounds)
            }
            entries += round.produced; added += round.produced
            text += Self.text(of: round.produced)
            thinking = Self.join(thinking, LocalTranscript.reasoning(in: round.produced))
            tokens = round.outputTokens; spent += round.outputTokens
            guard case .toolCalls(let calls)? = round.produced.last else {
                if steer?.pending.isEmpty == false, index + 1 < budget.rounds { continue }
                return Outcome(added: added, outputTokens: tokens, rounds: rounds)
            }
            var skipped: [String] = []
            var halted = TurnLimit.toolCalls
            for call in calls {
                try Task.checkCancellation()
                let result: String
                if ran.count >= budget.toolCalls {
                    result = "Not run: this turn used its limit of \(budget.toolCalls) tool calls."
                    skipped.append(call.toolName)
                } else if looping || Self.repeats(call, after: &lastCall) {
                    looping = true; halted = .repeated
                    result = "Not run: the same \(call.toolName) call was made \(Self.repeatLimit) times in a row."
                    skipped.append(call.toolName)
                } else if clock.elapsed >= budget.wallClock {
                    halted = .wallClock
                    result = "Not run: this turn used its working time."
                    skipped.append(call.toolName)
                } else if steer?.pending.isEmpty == false {
                    result = "Not run: the user sent a new message first. Reconsider in light of it."
                } else {
                    result = try await output(of: call, clock: clock)
                    ran.append(call.toolName)
                }
                let entry = Transcript.Entry.toolOutput(.init(id: call.id, toolName: call.toolName, segments: [.text(.init(content: result))]))
                entries.append(entry); added.append(entry)
            }
            if !skipped.isEmpty { return stopped(halted, rounds: rounds, ran: ran, skipped: skipped, text: text, added: added, tokens: tokens) }
            if spent >= budget.outputTokens { return stopped(.outputTokens, rounds: rounds, ran: ran, skipped: [], text: text, added: added, tokens: tokens) }
        }
        return stopped(.rounds, rounds: rounds, ran: ran, skipped: [], text: text, added: added, tokens: tokens)
    }

    /// Ends the turn at an exhausted budget with a plain account of what ran and what did not.
    private func stopped(_ reason: TurnLimit, rounds: Int, ran: [String], skipped: [String], text: String, added: [Transcript.Entry], tokens: Int) -> Outcome {
        let limit = switch reason {
        case .rounds: "used its limit of \(budget.rounds) model rounds"
        case .toolCalls: "used its limit of \(budget.toolCalls) tool calls"
        case .outputTokens: "used its limit of \(budget.outputTokens) output tokens"
        case .wallClock: "used its \(Self.spoken(budget.wallClock)) of working time"
        case .repeated: "made the same \(skipped.first ?? "tool") call with the same arguments \(Self.repeatLimit) times in a row, which is a loop, not progress"
        }
        let counts = ran.reduce(into: (order: [String](), count: [String: Int]())) { if $0.count[$1, default: 0] == 0 { $0.order.append($1) }; $0.count[$1, default: 0] += 1 }
        let done = ran.isEmpty ? "no tool calls ran" : "\(ran.count) tool call\(ran.count == 1 ? "" : "s") ran (" + counts.order.map { "\($0) x\(counts.count[$0]!)" }.joined(separator: ", ") + ")"
        let notDone = (skipped.isEmpty ? "" : "these requested calls did not run: " + skipped.joined(separator: ", ") + "; ") + "the final answer and any later steps"
        let notice = "\n\nI stopped before finishing: this turn \(limit). Done: \(done). Not done: \(notDone). Every call that started has finished, so nothing is half-run. Tell me to continue and I will pick up from there."
        emit(.textSnapshot(text + notice))
        return Outcome(added: added + [.response(.init(segments: [.text(.init(content: notice))]))], outputTokens: tokens, rounds: rounds, limit: reason)
    }

    /// True when `call` is the `repeatLimit`th identical call in a row. O(size of the arguments).
    private static func repeats(_ call: Transcript.ToolCall, after last: inout (key: String, count: Int)) -> Bool {
        let key = call.toolName + "\u{0}" + call.arguments.jsonString
        last = (key, last.key == key ? last.count + 1 : 1)
        return last.count >= repeatLimit
    }

    private static func spoken(_ time: Duration) -> String {
        let seconds = Int(time.components.seconds)
        return seconds % 60 == 0 ? "\(seconds / 60) minutes" : "\(seconds) seconds"
    }

    /// One model round. `produced` ends at the first tool call: anything the model says after it never reaches the transcript.
    private func step(_ entries: [Transcript.Entry], prompt: Prompt, text: String, thinking: String, clock: TurnClock, lease: SessionKeeper.Lease, visible: VisibleText, steer: SteerQueue?) async throws -> (produced: [Transcript.Entry], outputTokens: Int) {
        try await stallGuarded(clock, limit: budget.modelStall, onStall: ModelStall(limit: budget.modelStall), steer: steer) {
            try await self.stream(entries, prompt: prompt, text: text, thinking: thinking, clock: clock, lease: lease, visible: visible)
        }
    }

    private func stream(_ entries: [Transcript.Entry], prompt: Prompt, text: String, thinking: String, clock: TurnClock, lease: SessionKeeper.Lease, visible: VisibleText) async throws -> (produced: [Transcript.Entry], outputTokens: Int) {
        let session = lease.take(entries) ?? Self.session(model, lease.tools, entries)
        var shown = text, shownThinking = thinking, tokens = 0, called = false
        let started = ContinuousClock.now
        var firstToken: Duration?, input = (total: 0, cached: 0), reasoned = 0, measured = false, finished = false
        defer {
            let result = finished ? "finished" : Task.isCancelled ? "cancelled" : "failed"
            let usage = measured ? "\(input.total) input tokens, \(input.cached) cached, \(reasoned) reasoning tokens" : "usage not reported"
            RickLog.info("model round \(result): \(usage), first token \(firstToken.map { $0.formatted(.units(allowed: [.milliseconds], width: .abbreviated)) } ?? "never")")
        }
        do {
            for try await snapshot in session.streamResponse(to: prompt, options: options) {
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

    /// Runs one call through the tool itself, which holds the gate, approval and failure ledger. A denial, a failure
    /// or arguments that do not decode become the output the model reads; only cancellation ends the turn.
    private func output(of call: Transcript.ToolCall, clock: TurnClock) async throws -> String {
        guard let tool = tools.first(where: { $0.name == call.toolName }) else {
            return "There is no tool named \(call.toolName). Use only the tools you were given."
        }
        let grace = Self.nestedLoops.contains(call.toolName) ? .zero : budget.steerGrace
        do { return try await stallGuarded(clock, limit: budget.toolStall, onStall: ToolStall(limit: budget.toolStall), steer: steer, steerGrace: grace) { try await Self.invoke(tool, call.arguments) } }
        catch is CancellationError { throw CancellationError() }
        catch is StepInterrupt {
            return "Interrupted: the user sent a new message while \(call.toolName) was running, so Rick stopped waiting for it. It may have partly or fully taken effect. Verify the current state before repeating it; do not repeat it blindly."
        }
        catch let stall as ToolStall {
            emit(.notice("The \(call.toolName) tool stopped responding."))
            return "The \(call.toolName) tool gave no sign of progress for \(stall.limit.components.seconds) seconds, so Rick stopped waiting. It may have partly run. Check the current state before repeating it, and do not repeat it blindly."
        }
        catch ChatError.declined(let reason) { return reason }
        catch { return ToolFailureLedger.failureMessage(call.toolName, error) }
    }

    private static func invoke<T: Tool>(_ tool: T, _ arguments: GeneratedContent) async throws -> String {
        let decoded: T.Arguments
        do { decoded = try T.Arguments(arguments) }
        catch { throw ChatError.invalidRequest("The arguments did not match. \(expectation(of: tool))") }
        return text(ofResult: try await tool.call(arguments: decoded))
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
        let session = LanguageModelSession(model: ContinuingModel(base: model), tools: tools, transcript: Transcript(entries: entries))
        session.transcriptErrorHandlingPolicy = .preserveTranscript
        return session
    }

    /// A round that ends the turn without a call or any visible text.
    private static func isSilent(_ produced: [Transcript.Entry]) -> Bool {
        !(produced.last.map(isCalls) ?? false) && text(of: produced).allSatisfy(\.isWhitespace)
    }

    private static func isCalls(_ entry: Transcript.Entry) -> Bool { if case .toolCalls = entry { true } else { false } }

    private static func join(_ first: String, _ second: String) -> String {
        first.isEmpty ? second : second.isEmpty ? first : first + "\n\n" + second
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
        case let result as VerifiedWorkerResult: result.text
        case let receipt as TaskVerificationReceipt: receipt.receiptText
        default: "The tool returned a result Rick cannot read."
        }
    }
}
