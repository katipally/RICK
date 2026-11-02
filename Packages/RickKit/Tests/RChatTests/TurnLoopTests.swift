import Foundation
import FoundationModels
import Testing
import os
@testable import RChat

/// What a scripted model was asked, one transcript per model request.
private final class RequestLog: Hashable, @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [[Transcript.Entry]] = []
    private var made = 0
    func add(_ transcript: [Transcript.Entry]) { lock.withLock { requests.append(transcript) } }
    func executorMade() { lock.withLock { made += 1 } }
    /// Sessions the model has served, since a session makes its executor once.
    var executors: Int { lock.withLock { made } }
    var all: [[Transcript.Entry]] { lock.withLock { requests } }
    static func == (a: RequestLog, b: RequestLog) -> Bool { a === b }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

private enum Move: Hashable, Sendable {
    case reason(String), say(String), call(id: String, tool: String, json: String)
    /// The model's own count of the request it just read.
    case read(tokens: Int)
}

/// A `LanguageModel` that plays one list of moves per round. A round is the number of tool calls already
/// made since the turn's prompt, so a replayed history never shifts the script. With `byRequest` a round is
/// the request's position instead, so a retry of the same round can play something else.
private struct ToolScriptModel: LanguageModel {
    var rounds: [[Move]]
    var byRequest = false
    /// HTTP statuses the first requests fail with, one per request.
    var failures: [Int] = []
    /// The first requests hang until cancelled.
    var stalls = 0
    var log = RequestLog()
    var capabilities = LanguageModelCapabilities([.toolCalling, .reasoning])
    var executorConfiguration: Executor.Configuration { .init(rounds: rounds, byRequest: byRequest, failures: failures, stalls: stalls, log: log) }

    struct Executor: LanguageModelExecutor {
        struct Configuration: Hashable, Sendable { var rounds: [[Move]]; var byRequest: Bool; var failures: [Int]; var stalls: Int; var log: RequestLog }
        typealias Model = ToolScriptModel
        let configuration: Configuration
        init(configuration: Configuration) throws { self.configuration = configuration; configuration.log.executorMade() }

        func respond(to request: LanguageModelExecutorGenerationRequest, model: ToolScriptModel, streamingInto channel: LanguageModelExecutorGenerationChannel) async throws {
            let transcript = Array(request.transcript)
            configuration.log.add(transcript)
            let seen = configuration.log.all.count
            if seen <= configuration.stalls { try await Task.sleep(for: .seconds(30)) }
            let failing = seen - configuration.stalls
            if failing > 0, failing <= configuration.failures.count { throw HTTPFailure(status: configuration.failures[failing - 1]) }
            let reasoningID = UUID().uuidString, callsID = UUID().uuidString
            var responseID = UUID().uuidString
            let lastPrompt = transcript.lastIndex { if case .prompt = $0 { true } else { false } } ?? 0
            let made = transcript[lastPrompt...].filter { if case .toolCalls = $0 { true } else { false } }.count
            let round = configuration.byRequest ? configuration.log.all.count - 1 : made
            for move in configuration.rounds[min(round, configuration.rounds.count - 1)] {
                switch move {
                case .read(let tokens): await channel.send(.response(entryID: responseID, action: .updateUsage(input: .init(totalTokenCount: tokens, cachedTokenCount: 0), output: .init(totalTokenCount: 0, reasoningTokenCount: 0))))
                case .reason(let text): await channel.send(.reasoning(entryID: reasoningID, action: .appendText(text, tokenCount: 1)))
                case .say(let text): await channel.send(.response(entryID: responseID, action: .appendText(text, tokenCount: 1)))
                case .call(let id, let tool, let json):
                    responseID = UUID().uuidString
                    let middle = json.index(json.startIndex, offsetBy: json.count / 2)
                    for piece in [String(json[..<middle]), String(json[middle...])] {
                        await channel.send(.toolCalls(entryID: callsID, action: .toolCall(id: id, name: tool, action: .appendArguments(piece, tokenCount: 1))))
                    }
                }
            }
        }
    }
}

@Generable private struct ProbeArguments { var query: String }

/// Records every real run, in order, and answers `RESULT:<query>` unless told to do something else.
private final class ProbeTool: Tool, @unchecked Sendable {
    typealias Arguments = ProbeArguments
    let name: String
    let description = "Looks something up."
    private let lock = NSLock()
    private var queries: [String] = []
    private let behavior: @Sendable (String) async throws -> String
    init(name: String = "probe", behavior: @escaping @Sendable (String) async throws -> String = { "RESULT:\($0)" }) {
        self.name = name; self.behavior = behavior
    }
    var ran: [String] { lock.withLock { queries } }
    func call(arguments: ProbeArguments) async throws -> String {
        lock.withLock { queries.append(arguments.query) }
        return try await behavior(arguments.query)
    }
}

private func call(_ id: String, _ query: String, tool: String = "probe") -> Move { .call(id: id, tool: tool, json: #"{"query":"\#(query)"}"#) }

private final class Emitted: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [ModelStreamEvent] = []
    func add(_ event: ModelStreamEvent) { lock.withLock { events.append(event) } }
    var texts: [String] { lock.withLock { events.compactMap { if case .textSnapshot(let text) = $0 { text } else { nil } } } }
    var thinking: [String] { lock.withLock { events.compactMap { if case .thinkingSnapshot(let text) = $0 { text } else { nil } } } }
    var steers: [String] { lock.withLock { events.compactMap { if case .steered(let text) = $0 { text } else { nil } } } }
    var retries: [ModelStreamEvent] { lock.withLock { events.filter { if case .retrying = $0 { true } else { false } } } }
}

private let userPrompt = "Look up alpha"
private let promptEntry = Transcript.Entry.prompt(.init(segments: [.text(.init(content: userPrompt))]))

private func loop(_ model: ToolScriptModel, _ tools: [any Tool], budget: TurnBudget = TurnBudget(), sessions: SessionKeeper = SessionKeeper(), _ emitted: Emitted = Emitted()) -> TurnLoop {
    TurnLoop(model: model, tools: tools, options: GenerationOptions(), reasons: true, budget: budget, sessions: sessions) { emitted.add($0) }
}

private func run(_ loop: TurnLoop, history: [Transcript.Entry] = []) async throws -> TurnLoop.Outcome {
    try await loop.run(history: history, prompt: Prompt(userPrompt), promptEntry: promptEntry)
}

private func shape(_ entries: some Sequence<Transcript.Entry>) -> [String] {
    func text(_ segments: [Transcript.Segment]) -> String { segments.map { if case .text(let text) = $0 { text.content } else { "?" } }.joined() }
    return entries.map { entry in
        switch entry {
        case .instructions(let value): "I:" + text(value.segments)
        case .prompt(let value): "P:" + text(value.segments)
        case .response(let value): "R:" + text(value.segments)
        case .reasoning(let value): "Think:" + text(value.segments)
        case .toolCalls(let calls): "C:" + calls.map { "\($0.id)=\($0.toolName)" }.joined(separator: ",")
        case .toolOutput(let value): "O:\(value.id)=" + text(value.segments)
        @unknown default: "?"
        }
    }
}

@Test func aSingleToolCallRunsThroughRickAndTheModelSeesItsOutput() async throws {
    let model = ToolScriptModel(rounds: [[.say("Checking."), call("c1", "alpha")], [.say("It says alpha.")]])
    let tool = ProbeTool()
    let emitted = Emitted()
    let outcome = try await run(loop(model, [tool], emitted))
    #expect(tool.ran == ["alpha"])
    #expect(shape(outcome.added) == ["P:Look up alpha", "R:Checking.", "C:c1=probe", "O:c1=RESULT:alpha", "R:It says alpha."])
    let requests = model.log.all
    #expect(requests.count == 2)
    #expect(shape(requests[1]).filter { $0 != "I:" } == ["P:Look up alpha", "R:Checking.", "C:c1=probe", "O:c1=RESULT:alpha"])
    #expect(emitted.texts.last == "Checking.It says alpha.")
}

@Test func anEmptyReplyIsRetriedOnceAndTheRetryIsWhatTheUserGets() async throws {
    let model = ToolScriptModel(rounds: [[call("c1", "alpha")], [.say("")], [.say("It says alpha.")]], byRequest: true)
    let emitted = Emitted()
    let outcome = try await run(loop(model, [ProbeTool()], emitted))
    #expect(shape(outcome.added) == ["P:Look up alpha", "C:c1=probe", "O:c1=RESULT:alpha", "R:It says alpha."])
    #expect(model.log.all.count == 3)
    #expect(emitted.texts.last == "It says alpha.")
}

@Test func twoEmptyRepliesInARowEndWithAnErrorTheUserCanSee() async throws {
    let model = ToolScriptModel(rounds: [[call("c1", "alpha")], [.say("  \n")]])
    let emitted = Emitted()
    let outcome = try await run(loop(model, [ProbeTool()], emitted))
    let notice = "The model returned an empty reply. Ask again, or switch to another model."
    #expect(shape(outcome.added) == ["P:Look up alpha", "C:c1=probe", "O:c1=RESULT:alpha", "R:" + notice])
    #expect(model.log.all.count == 3)
    #expect(emitted.texts.last == notice)
}

@Test func aFirstRoundWithNoReplyAlsoGetsTheError() async throws {
    let outcome = try await run(loop(ToolScriptModel(rounds: [[.say("")]]), []))
    #expect(shape(outcome.added) == ["P:Look up alpha", "R:The model returned an empty reply. Ask again, or switch to another model."])
}

@Test func parallelCallsRunInTheModelsOrderWhateverTheirTiming() async throws {
    let model = ToolScriptModel(rounds: [[call("c1", "slow"), call("c2", "fast")], [.say("Done.")]])
    let tool = ProbeTool { query in
        if query == "slow" { try await Task.sleep(for: .milliseconds(80)) }
        return "RESULT:" + query
    }
    let outcome = try await run(loop(model, [tool]))
    #expect(tool.ran == ["slow", "fast"])
    #expect(shape(outcome.added) == ["P:Look up alpha", "C:c1=probe,c2=probe", "O:c1=RESULT:slow", "O:c2=RESULT:fast", "R:Done."])
}

@Test func aDeniedCallBecomesOutputAndTheModelKeepsGoing() async throws {
    let model = ToolScriptModel(rounds: [[call("c1", "delete")], [.say("Understood, nothing changed.")]])
    let tool = ProbeTool { _ in throw ChatError.declined("Declined by the user. Nothing was changed.") }
    let outcome = try await run(loop(model, [tool]))
    #expect(shape(outcome.added) == ["P:Look up alpha", "C:c1=probe", "O:c1=Declined by the user. Nothing was changed.", "R:Understood, nothing changed."])
}

@Test func aFailingToolBecomesOutputAndTheLedgerPausesItAfterThreeFailures() async throws {
    let model = ToolScriptModel(rounds: [[call("c1", "a")], [call("c2", "b")], [call("c3", "c")], [call("c4", "d")], [.say("Giving up.")]])
    let tool = ProbeTool { _ in throw SoftFailure("The server is down.") }
    let outcome = try await run(loop(model, RecoveringTools.wrap([tool])))
    #expect(tool.ran == ["a", "b", "c"])
    let outputs = outcome.added.compactMap { entry -> String? in
        guard case .toolOutput(let output) = entry, case .text(let text)? = output.segments.first else { return nil }
        return text.content
    }
    #expect(outputs.count == 4)
    #expect(outputs[0].contains("probe failed: The server is down."))
    #expect(outputs[3] == ToolFailureLedger.blockedMessage("probe"))
}

@Test func anUnwrappedToolThatThrowsAlsoBecomesOutput() async throws {
    let model = ToolScriptModel(rounds: [[call("c1", "a")], [.say("Sorry.")]])
    let outcome = try await run(loop(model, [ProbeTool { _ in throw SoftFailure("Disk full.") }]))
    #expect(shape(outcome.added)[2].hasPrefix("O:c1=probe failed: Disk full."))
    #expect(shape(outcome.added).last == "R:Sorry.")
}

@Test func badArgumentsAndUnknownToolsBecomeOutputNotErrors() async throws {
    let model = ToolScriptModel(rounds: [
        [.call(id: "c1", tool: "probe", json: #"{"wrong":1}"#), .call(id: "c2", tool: "nope", json: "{}")],
        [.say("Ok.")]
    ])
    let tool = ProbeTool()
    let outcome = try await run(loop(model, [tool]))
    #expect(tool.ran.isEmpty)
    let shaped = shape(outcome.added)
    #expect(shaped[2].hasPrefix("O:c1=probe failed:"))
    #expect(shaped[3] == "O:c2=There is no tool named nope. Use only the tools you were given.")
    #expect(shaped.last == "R:Ok.")
}

@Test func aCallMissingARequiredArgumentComesBackAsAnErrorTheModelCanCorrect() async throws {
    let model = ToolScriptModel(rounds: [
        [.call(id: "c1", tool: "probe", json: "{}")],
        [.call(id: "c2", tool: "probe", json: #"{"query":"fixed"}"#)],
        [.say("Done.")]
    ])
    let tool = ProbeTool()
    let shaped = shape(try await run(loop(model, [tool])).added)
    #expect(shaped[2].hasPrefix("O:c1=probe failed:") && shaped[2].contains("query (required)"))
    #expect(tool.ran.count == 1 && shaped.last == "R:Done.")
}

@Test func argumentsThatAreNotJSONAtAllEndTheTurnWithTheSessionsErrorAndRunNothing() async {
    let model = ToolScriptModel(rounds: [[.call(id: "c1", tool: "probe", json: "{not json")], [.say("Unreachable.")]])
    let tool = ProbeTool()
    await #expect(throws: GeneratedContent.ParsingError.self) { _ = try await run(loop(model, [tool])) }
    #expect(tool.ran.isEmpty)
    #expect(model.log.all.count == 1)
}

@Test func theRoundBudgetStopsTheTurnAndTellsTheUser() async throws {
    let model = ToolScriptModel(rounds: [[call("c", "again")]])
    let tool = ProbeTool()
    let emitted = Emitted()
    let outcome = try await run(loop(model, [tool], budget: TurnBudget(rounds: 2), emitted))
    #expect(tool.ran.count == 2)
    #expect(model.log.all.count == 2)
    #expect(outcome.limit == .rounds && outcome.rounds == 2)
    #expect(emitted.texts.last?.contains("used its limit of 2 model rounds") == true)
    guard case .response(let response)? = outcome.added.last, case .text(let text)? = response.segments.first else {
        Issue.record("The turn must end with the notice"); return
    }
    #expect(text.content.contains("used its limit of 2 model rounds"))
}

@Test func theSameCallThreeTimesInARowStopsTheTurnWithoutRunningTheThirdAndSaysSo() async throws {
    let model = ToolScriptModel(rounds: [[call("c", "again")]])
    let tool = ProbeTool()
    let emitted = Emitted()
    let outcome = try await run(loop(model, [tool], emitted))
    #expect(tool.ran.count == 2 && model.log.all.count == 3 && outcome.limit == .repeated)
    #expect(emitted.texts.last?.contains("made the same probe call with the same arguments 3 times in a row") == true)
    #expect(shape(outcome.added).contains("O:c=Not run: the same probe call was made 3 times in a row."))
}

@Test func differentArgumentsOrAnotherCallBetweenAreNotARepeat() async throws {
    let model = ToolScriptModel(rounds: [[call("c1", "a"), call("c2", "b"), call("c3", "a"), call("c4", "a")], [.say("Done.")]])
    let tool = ProbeTool()
    let outcome = try await run(loop(model, [tool]))
    #expect(tool.ran.count == 4 && outcome.limit == nil)
}

@Test func cancellingDuringAToolStopsWithoutAnotherRound() async throws {
    let model = ToolScriptModel(rounds: [[call("c1", "slow"), call("c2", "never")], [.say("Unreachable.")]])
    let started = AsyncStream<Void>.makeStream()
    let tool = ProbeTool { _ in started.continuation.yield(); try await Task.sleep(for: .seconds(30)); return "late" }
    let turn = loop(model, [tool])
    let task = Task { try await run(turn) }
    var signal = started.stream.makeAsyncIterator()
    await signal.next()
    task.cancel()
    await #expect(throws: CancellationError.self) { _ = try await task.value }
    #expect(tool.ran == ["slow"])
    #expect(model.log.all.count == 1)
}

@Test func cancellingBeforeTheFirstRoundNeverCallsTheModel() async {
    let model = ToolScriptModel(rounds: [[.say("Hi")]])
    let turn = loop(model, [])
    let task = Task {
        try await Task.sleep(for: .seconds(30))
        return try await run(turn)
    }
    task.cancel()
    await #expect(throws: CancellationError.self) { _ = try await task.value }
    #expect(model.log.all.isEmpty)
}

@Test func aReplyWithoutToolsIsOneRound() async throws {
    let model = ToolScriptModel(rounds: [[.say("Hello "), .say("there.")]])
    let emitted = Emitted()
    let outcome = try await run(loop(model, [ProbeTool()], emitted))
    #expect(shape(outcome.added) == ["P:Look up alpha", "R:Hello there."])
    #expect(emitted.texts.last == "Hello there.")
    #expect(model.log.all.count == 1)
}

@Test func anEmptyReplyIsTheSessionsErrorNotALoop() async {
    let model = ToolScriptModel(rounds: [[]])
    await #expect(throws: (any Error).self) { _ = try await run(loop(model, [ProbeTool()])) }
    #expect(model.log.all.count == 1)
}

@Test func aToolOnlyRoundNeedsNoTextBeforeTheCall() async throws {
    let model = ToolScriptModel(rounds: [[call("c1", "alpha")], [.say("Done.")]])
    let emitted = Emitted()
    let outcome = try await run(loop(model, [ProbeTool()], emitted))
    #expect(shape(outcome.added) == ["P:Look up alpha", "C:c1=probe", "O:c1=RESULT:alpha", "R:Done."])
    #expect(emitted.texts == ["Done."])
}

@Test func chatterAfterAToolCallIsNeitherShownNorKept() async throws {
    let model = ToolScriptModel(rounds: [[.say("Checking."), call("c1", "alpha"), .say(" chatter chatter")], [.say("Done.")]])
    let emitted = Emitted()
    let outcome = try await run(loop(model, [ProbeTool()], emitted))
    #expect(shape(outcome.added) == ["P:Look up alpha", "R:Checking.", "C:c1=probe", "O:c1=RESULT:alpha", "R:Done."])
    #expect(!emitted.texts.contains { $0.contains("chatter") })
    #expect(!model.log.all.flatMap { shape($0) }.contains { $0.contains("chatter") })
    #expect(emitted.texts.last == "Checking.Done.")
}

@Test func theContinueMarkerIsNeverSeenByTheModelOrKept() async throws {
    let model = ToolScriptModel(rounds: [[call("c1", "alpha")], [call("c2", "beta")], [.say("Done.")]])
    let outcome = try await run(loop(model, [ProbeTool()]))
    #expect(model.log.all.count == 3)
    for request in model.log.all + [outcome.added] {
        #expect(!shape(request).contains { $0.contains(TurnLoop.continueMarker) })
    }
    #expect(shape(model.log.all[2]).suffix(2) == ["C:c2=probe", "O:c2=RESULT:beta"])
}

@Test func thinkingAndTextAccumulateAcrossRounds() async throws {
    let model = ToolScriptModel(rounds: [[.reason("first"), .say("A"), call("c1", "alpha")], [.reason("second"), .say("B")]])
    let emitted = Emitted()
    _ = try await run(loop(model, [ProbeTool()], emitted))
    #expect(emitted.thinking.last == "first\n\nsecond")
    #expect(emitted.texts.last == "AB")
    for (earlier, later) in zip(emitted.texts, emitted.texts.dropFirst()) { #expect(later.hasPrefix(earlier)) }
}

@Test func earlierTurnsKeepTheirToolCallsAndResults() throws {
    let stored = NeutralMessage(role: .assistant, content: [
        .text("Let me look."),
        .tool(ToolStep(id: "s1", name: "probe", argument: "query alpha", status: .done, result: "RESULT:alpha")),
        .tool(ToolStep(id: "s2", name: "probe", argument: "", status: .running)),
        .text("Found it.")
    ])
    let prepared = try LocalTranscript.prepare(ModelRequest(messages: [.user("first"), stored, .user("second")]))
    #expect(shape(prepared.history) == ["P:first", "R:Let me look.", "C:s1=probe", "O:s1=RESULT:alpha", "R:Found it."])
    guard case .toolCalls(let calls) = prepared.history[2] else { Issue.record("Expected the replayed call"); return }
    #expect(calls.first?.arguments.jsonString.contains("query alpha") == true)
}

@Test func theNextTurnReachesTheModelWithTheEarlierToolHistory() async throws {
    let model = ToolScriptModel(rounds: [[.say("Yes, alpha.")]])
    let stored = NeutralMessage(role: .assistant, content: [
        .tool(ToolStep(id: "s1", name: "probe", argument: "alpha", status: .done, result: "RESULT:alpha")),
        .text("It is alpha.")
    ])
    let backend = LocalBackend(model: model, contextSize: 8192) { entries, _ in entries.count * 10 }
    var events: [ModelStreamEvent] = []
    for try await event in FoundationChatModel(backend: backend, tools: [ProbeTool()]).stream(
        ModelRequest(messages: [.user("What is it?"), stored, .user("Again?")])) { events.append(event) }
    #expect(events.last == .stop(.endTurn))
    #expect(shape(model.log.all[0]).filter { $0 != "I:" }.prefix(5) == ["P:What is it?", "C:s1=probe", "O:s1=RESULT:alpha", "R:It is alpha.", "P:Again?"])
}

@Test func theChatModelRunsToolsThroughTurnLoop() async throws {
    let model = ToolScriptModel(rounds: [[call("c1", "alpha")], [.say("Done.")]])
    let tool = ProbeTool()
    var events: [ModelStreamEvent] = []
    let backend = LocalBackend(model: model, contextSize: 8192) { entries, _ in entries.count * 10 }
    for try await event in FoundationChatModel(backend: backend, tools: [tool]).stream(ModelRequest(messages: [.user("Go")])) { events.append(event) }
    #expect(tool.ran == ["alpha"])
    #expect(events.last == .stop(.endTurn))
    #expect(events.contains(.textSnapshot("Done.")))
}

/// The real on-device model, one round trip through `TurnLoop` with a tool that changes nothing.
@Test(.enabled(if: ProcessInfo.processInfo.environment["RICK_RUN_LOCAL_MODEL_TESTS"] == "1"))
func realAppleModelRunsAToolThroughTurnLoop() async throws {
    #expect(AppleSystemModel.status.isAvailable)
    let tool = ProbeTool(name: "lookup_code") { _ in "The code is RICK-LOOP-5521." }
    let emitted = Emitted()
    let system = Transcript.Entry.instructions(.init(segments: [.text(.init(content: "Call lookup_code once with any query, then report the code it returns exactly."))], toolDefinitions: []))
    let ask = "Use lookup_code to find the code and tell me what it is."
    let outcome = try await TurnLoop(model: SystemLanguageModel.default, tools: [tool], options: GenerationOptions(maximumResponseTokens: 256), reasons: false) { emitted.add($0) }
        .run(history: [system], prompt: Prompt(ask), promptEntry: .prompt(.init(segments: [.text(.init(content: ask))])))
    print("REAL TurnLoop entries:", shape(outcome.added), "texts:", emitted.texts.last ?? "")
    #expect(tool.ran.count >= 1)
    #expect(emitted.texts.last?.contains("RICK-LOOP-5521") == true)
    #expect(!shape(outcome.added).contains { $0.contains(TurnLoop.continueMarker) })
}

/// The real model reading an earlier turn's replayed tool step, with no tool call needed to answer.
@Test(.enabled(if: ProcessInfo.processInfo.environment["RICK_RUN_LOCAL_MODEL_TESTS"] == "1"))
func realAppleModelReadsToolHistoryFromAnEarlierTurn() async throws {
    #expect(AppleSystemModel.status.isAvailable)
    let earlier = NeutralMessage(role: .assistant, content: [
        .tool(ToolStep(id: "s1", name: "lookup_code", argument: "current code", status: .done, result: "The code is RICK-HIST-3086.")),
        .text("I looked it up.")
    ])
    var answer = ""
    for try await event in FoundationChatModel(tools: [ProbeTool(name: "lookup_code")]).stream(ModelRequest(
        system: "Answer from the conversation. Do not call a tool if the answer is already there.",
        messages: [.user("Find the current code."), earlier, .user("Which code did lookup_code return earlier? Reply with the code only.")], maxTokens: 128)) {
        if case .textSnapshot(let text) = event { answer = text }
    }
    print("REAL history answer:", answer)
    #expect(answer.contains("RICK-HIST-3086"))
}

private final class Pauses: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [Duration] = []
    func add(_ delay: Duration) { lock.withLock { all.append(delay) } }
    var delays: [Duration] { lock.withLock { all } }
}

private func recovering(_ model: ToolScriptModel, _ tools: [any Tool], pauses: Pauses = Pauses(), budget: TurnBudget = TurnBudget(), context: ContextCompactor? = nil, _ emitted: Emitted = Emitted()) -> TurnLoop {
    TurnLoop(model: model, tools: tools, options: GenerationOptions(), reasons: true, budget: budget, context: context, pause: { pauses.add($0) }) { emitted.add($0) }
}

@Test func aTransientModelFailureIsRetriedWithBackoffAndTheTurnSucceeds() async throws {
    let pauses = Pauses()
    let model = ToolScriptModel(rounds: [[.say("Back.")]], failures: [503, 500])
    let outcome = try await run(recovering(model, [ProbeTool()], pauses: pauses))
    #expect(pauses.delays == [.seconds(1), .seconds(2)] && model.log.all.count == 3)
    #expect(shape(outcome.added).last == "R:Back.")
}

@Test func eachRetryIsAnnouncedWithItsAttemptDelayAndReason() async throws {
    let emitted = Emitted()
    let model = ToolScriptModel(rounds: [[.say("Back.")]], failures: [503, 429])
    _ = try await run(recovering(model, [ProbeTool()], emitted))
    #expect(emitted.retries == [.retrying(attempt: 1, delay: .seconds(1), reason: "the model did not answer"),
                                .retrying(attempt: 1, delay: .seconds(5), reason: "the model is rate limited")])
}

@Test func aFailureOfTheSecondRoundRetriesOnlyTheModelCallNotTheTool() async throws {
    let tool = ProbeTool()
    let pauses = Pauses()
    let model = FlakySecondRound()
    let turn = TurnLoop(model: model, tools: [tool], options: GenerationOptions(), reasons: false, pause: { pauses.add($0) }) { _ in }
    let outcome = try await run(turn)
    #expect(tool.ran == ["alpha"] && pauses.delays == [.seconds(1)])
    #expect(shape(outcome.added).last == "R:Done.")
}

@Test func anAuthFailureStopsAtOnceWithNoRetry() async {
    let pauses = Pauses()
    let model = ToolScriptModel(rounds: [[.say("x")]], failures: [401])
    await #expect(throws: HTTPFailure.self) { _ = try await run(recovering(model, [ProbeTool()], pauses: pauses)) }
    #expect(pauses.delays.isEmpty && model.log.all.count == 1)
}

@Test func retriesAreBoundedAndThenTheOriginalErrorSurfaces() async {
    let pauses = Pauses()
    let model = ToolScriptModel(rounds: [[.say("x")]], failures: [503, 503, 503, 503, 503])
    await #expect(throws: HTTPFailure.self) { _ = try await run(recovering(model, [ProbeTool()], pauses: pauses)) }
    #expect(pauses.delays == [.seconds(1), .seconds(2), .seconds(4)] && model.log.all.count == 4)
}

@Test func anOverflowCompactsThenRetriesTheSameRound() async throws {
    let model = ToolScriptModel(rounds: [[.say("Fits now.")]], failures: [413])
    let context = ContextCompactor(limit: 1_000_000, count: { $0.reduce(0) { total, entry in total + "\(entry)".count / 4 } })
    let history = (0..<20).flatMap { [Transcript.Entry.prompt(.init(segments: [.text(.init(content: "q\($0) " + String(repeating: "w", count: 400)))])), .response(.init(segments: [.text(.init(content: "a"))]))] }
    let emitted = Emitted()
    let outcome = try await run(recovering(model, [ProbeTool()], context: context, emitted), history: history)
    #expect(model.log.all.count == 2 && model.log.all[1].count < model.log.all[0].count)
    #expect(shape(outcome.added).last == "R:Fits now.")
}

@Test func theContextIsFittedBeforeEveryRoundSoNoRequestExceedsTheLimit() async throws {
    let count: @Sendable ([Transcript.Entry]) async throws -> Int = { $0.reduce(0) { total, entry in total + "\(entry)".count / 4 } }
    let big = String(repeating: "r", count: 6_000)
    let model = ToolScriptModel(rounds: [[call("c", "again")], [call("d", "next")], [call("e", "last")], [.say("Done.")]])
    let tool = ProbeTool { _ in big }
    let limit = 2_500
    let outcome = try await run(recovering(model, [tool], context: ContextCompactor(limit: limit, count: count)))
    for request in model.log.all { #expect(try await count(request) <= limit + 60) }
    #expect(tool.ran.count == 3 && shape(outcome.added).last == "R:Done.")
}

@Test func theToolCallBudgetSkipsTheRestOfARoundAndSaysWhatRanAndWhatDidNot() async throws {
    let model = ToolScriptModel(rounds: [[call("c1", "a"), call("c2", "b"), call("c3", "c")], [.say("Unreachable.")]])
    let tool = ProbeTool()
    let emitted = Emitted()
    let outcome = try await run(recovering(model, [tool], budget: TurnBudget(toolCalls: 2), emitted))
    #expect(tool.ran == ["a", "b"] && model.log.all.count == 1)
    #expect(outcome.limit == .toolCalls && outcome.rounds == 1)
    let notice = emitted.texts.last ?? ""
    #expect(notice.contains("limit of 2 tool calls") && notice.contains("2 tool calls ran (probe x2)") && notice.contains("did not run: probe"))
    #expect(shape(outcome.added).contains("O:c3=Not run: this turn used its limit of 2 tool calls."))
}

@Test func aTurnThatFinishesReportsItsRoundsAndNoLimit() async throws {
    let model = ToolScriptModel(rounds: [[call("c", "once")], [.say("Done.")]])
    let outcome = try await run(loop(model, [ProbeTool()]))
    #expect(outcome.rounds == 2 && outcome.limit == nil)
}

@Test func aWallClockBudgetThatIsNotWholeMinutesIsSpokenInSeconds() async throws {
    let tool = ProbeTool { _ in try await Task.sleep(for: .milliseconds(1_100)); return "slow" }
    let model = ToolScriptModel(rounds: [[call("c", "x")], [.say("Unreachable.")]])
    let emitted = Emitted()
    _ = try await run(recovering(model, [tool], budget: TurnBudget(wallClock: .seconds(1)), emitted))
    #expect(emitted.texts.last?.contains("seconds of working time") == true)
}

@Test func theRoundBudgetNoticeNamesTheToolsThatRan() async throws {
    let model = ToolScriptModel(rounds: [[call("c", "again")]])
    let emitted = Emitted()
    _ = try await run(recovering(model, [ProbeTool(), ProbeTool(name: "other")], budget: TurnBudget(rounds: 2), emitted))
    let notice = emitted.texts.last ?? ""
    #expect(notice.contains("2 model rounds") && notice.contains("Done: 2 tool calls ran (probe x2)") && notice.contains("nothing is half-run"))
}

@Test func theOutputTokenBudgetEndsTheTurnAfterTheRoundThatPassedIt() async throws {
    let model = ToolScriptModel(rounds: [[.say("one"), .say("two"), call("c", "x")], [.say("Unreachable.")]])
    let emitted = Emitted()
    let outcome = try await run(recovering(model, [ProbeTool()], budget: TurnBudget(outputTokens: 1), emitted))
    #expect(model.log.all.count == 1 && emitted.texts.last?.contains("output tokens") == true && outcome.limit == .outputTokens)
}

@Test func failuresMapToTheSpecsClassesAndResponses() {
    struct Odd: Error {}
    #expect(ErrorClassifier.classify(HTTPFailure(status: 429)) == .rateLimited)
    #expect(ErrorClassifier.classify(HTTPFailure(status: 401)) == .auth && ErrorClassifier.classify(HTTPFailure(status: 403)) == .auth)
    #expect(ErrorClassifier.classify(HTTPFailure(status: 502)) == .retryable && ErrorClassifier.classify(HTTPFailure(status: 413)) == .contextOverflow)
    #expect(ErrorClassifier.classify(HTTPFailure(status: 400)) == .fatal && ErrorClassifier.classify(Odd()) == .fatal)
    #expect(ErrorClassifier.classify(URLError(.timedOut)) == .retryable && ErrorClassifier.classify(URLError(.cancelled)) == .cancelled)
    #expect(ErrorClassifier.classify(CancellationError()) == .cancelled)
    #expect(ErrorClassifier.classify(ChatError.declined("no")) == .userDenied && ErrorClassifier.classify(ChatError.invalidRequest("bad")) == .toolBadArgs)
    #expect(ErrorClassifier.recovery(for: HTTPFailure(status: 429, retryAfter: .seconds(30)), attempt: 0) == .retry(after: .seconds(30)))
    #expect(ErrorClassifier.recovery(for: HTTPFailure(status: 429, retryAfter: .seconds(900)), attempt: 0) == .retry(after: .seconds(60)))
    #expect(ErrorClassifier.recovery(for: HTTPFailure(status: 429), attempt: 2) == .stop)
    #expect(ErrorClassifier.recovery(for: HTTPFailure(status: 413), attempt: 2) == .compact && ErrorClassifier.recovery(for: HTTPFailure(status: 413), attempt: 3) == .stop)
    #expect(ErrorClassifier.recovery(for: ChatError.declined("no"), attempt: 0) == .reportToModel)
    #expect(ErrorClassifier.recovery(for: CancellationError(), attempt: 0) == .stop)
    #expect(ChatError.explaining(HTTPFailure(status: 401), stage: "x") == .modelDeclined("The model provider rejected Rick’s credentials. Check the key in Settings, then retry."))
    #expect(ChatError.explaining(URLError(.timedOut), stage: "x").errorDescription?.contains("could not be reached") == true)
}

@Test func aToolThatFailsWithATransientErrorRunsOnceAndTheModelReadsTheFailure() async throws {
    let model = ToolScriptModel(rounds: [[call("c1", "net")], [.say("It failed.")]])
    let tool = ProbeTool { _ in throw URLError(.timedOut) }
    let pauses = Pauses()
    let outcome = try await run(recovering(model, [tool], pauses: pauses))
    #expect(tool.ran == ["net"] && pauses.delays.isEmpty)
    #expect(shape(outcome.added).contains { $0.hasPrefix("O:c1=probe failed:") })
}

/// Answers the first request with a tool call, fails the next with a 503 once, then answers.
private struct FlakySecondRound: LanguageModel {
    var log = RequestLog()
    var capabilities = LanguageModelCapabilities([.toolCalling])
    var executorConfiguration: Executor.Configuration { .init(log: log) }
    struct Executor: LanguageModelExecutor {
        struct Configuration: Hashable, Sendable { var log: RequestLog }
        typealias Model = FlakySecondRound
        let configuration: Configuration
        init(configuration: Configuration) throws { self.configuration = configuration }
        func respond(to request: LanguageModelExecutorGenerationRequest, model: FlakySecondRound, streamingInto channel: LanguageModelExecutorGenerationChannel) async throws {
            configuration.log.add(Array(request.transcript))
            switch configuration.log.all.count {
            case 1:
                await channel.send(.toolCalls(entryID: "calls", action: .toolCall(id: "c1", name: "probe", action: .appendArguments(#"{"query":"alpha"}"#, tokenCount: 1))))
            case 2: throw HTTPFailure(status: 503)
            default: await channel.send(.response(entryID: "answer", action: .appendText("Done.", tokenCount: 1)))
            }
        }
    }
}

private let quick = Duration.milliseconds(400)

@Test func aStalledModelRoundIsCancelledAndRetriedWithoutRunningAnyTool() async throws {
    let tool = ProbeTool()
    let pauses = Pauses(), emitted = Emitted()
    let model = ToolScriptModel(rounds: [[call("c1", "alpha")], [.say("Done.")]], stalls: 1)
    let outcome = try await run(recovering(model, [tool], pauses: pauses, budget: TurnBudget(modelStall: quick), emitted))
    #expect(tool.ran == ["alpha"] && pauses.delays == [.seconds(1)] && model.log.all.count == 3)
    #expect(emitted.retries.count == 1)
    #expect(shape(outcome.added).last == "R:Done.")
}

@Test func aModelThatKeepsStallingEndsTheTurnWithAnAnswerableError() async {
    let pauses = Pauses()
    let model = ToolScriptModel(rounds: [[.say("x")]], stalls: 10)
    await #expect(throws: ModelStall.self) { _ = try await run(recovering(model, [ProbeTool()], pauses: pauses, budget: TurnBudget(modelStall: quick))) }
    #expect(pauses.delays.count == 3)
    #expect(ChatError.explaining(ModelStall(limit: quick), stage: "generate a response").localizedDescription.contains("stopped responding"))
}

@Test func aStuckToolIsAbandonedOnceAndTheModelIsToldItMayHavePartlyRun() async throws {
    let tool = ProbeTool { _ in try await Task.sleep(for: .seconds(30)); return "late" }
    let emitted = Emitted()
    let model = ToolScriptModel(rounds: [[call("c1", "hang"), call("c2", "next")], [.say("Done.")]])
    let outcome = try await run(recovering(model, [tool], budget: TurnBudget(toolStall: quick), emitted))
    #expect(tool.ran == ["hang", "next"])
    let outputs = shape(outcome.added).filter { $0.hasPrefix("O:c1") }
    #expect(outputs.count == 1 && outputs[0].contains("may have partly run") && outputs[0].contains("do not repeat it blindly"))
    #expect(shape(outcome.added).last == "R:Done.")
}

@Test func timeSpentWaitingOnAnApprovalIsNeitherAStallNorSpentWorkingTime() async throws {
    let tool = ProbeTool { _ in
        let clock = TurnClock.current
        clock?.pause()
        try await Task.sleep(for: .milliseconds(1_200))
        clock?.resume()
        return "answered"
    }
    let model = ToolScriptModel(rounds: [[call("c1", "ask")], [.say("Done.")]])
    // The working-time budget also covers the model rounds, which a loaded machine can stretch past a few hundred milliseconds.
    let outcome = try await run(recovering(model, [tool], budget: TurnBudget(wallClock: .seconds(1), toolStall: .milliseconds(400))))
    #expect(shape(outcome.added).contains("O:c1=answered") && shape(outcome.added).last == "R:Done.")
}

@Test func theWallClockStopsTheTurnBetweenCallsAndSaysSo() async throws {
    let tool = ProbeTool { _ in try await Task.sleep(for: .milliseconds(700)); return "slow" }
    let emitted = Emitted()
    let model = ToolScriptModel(rounds: [[call("c1", "a"), call("c2", "b")], [.say("Unreachable.")]])
    let outcome = try await run(recovering(model, [tool], budget: TurnBudget(wallClock: .milliseconds(500)), emitted))
    #expect(tool.ran == ["a"] && model.log.all.count == 1 && outcome.limit == .wallClock)
    #expect((emitted.texts.last ?? "").contains("working time"))
    #expect(shape(outcome.added).contains("O:c2=Not run: this turn used its working time."))
}

@Test func aMessageSentDuringAToolLandsAfterTheToolAndBeforeTheNextRound() async throws {
    let steer = SteerQueue()
    let tool = ProbeTool { _ in steer.push("also check beta"); return "RESULT" }
    let emitted = Emitted()
    let model = ToolScriptModel(rounds: [[call("c1", "alpha")], [.say("Both done.")]], byRequest: true)
    let turn = TurnLoop(model: model, tools: [tool], options: GenerationOptions(), reasons: false, steer: steer) { emitted.add($0) }
    let outcome = try await run(turn)
    #expect(tool.ran == ["alpha"])
    #expect(shape(model.log.all[1]).suffix(2) == ["O:c1=RESULT", "P:also check beta"])
    #expect(shape(outcome.added) == ["P:\(userPrompt)", "C:c1=probe", "O:c1=RESULT", "P:also check beta", "R:Both done."])
    #expect(emitted.steers == ["also check beta"] && steer.pending.isEmpty)
}

@Test func aMessageSentDuringTheFinalAnswerContinuesTheTurnInsteadOfEndingIt() async throws {
    let steer = SteerQueue()
    let pushed = OSAllocatedUnfairLock(initialState: false)
    let model = ToolScriptModel(rounds: [[.say("First.")], [.say("Second.")]], byRequest: true)
    let turn = TurnLoop(model: model, tools: [], options: GenerationOptions(), reasons: false, steer: steer) { event in
        if case .textSnapshot = event, !pushed.withLock({ defer { $0 = true }; return $0 }) { steer.push("one more") }
    }
    let outcome = try await run(turn)
    #expect(shape(outcome.added) == ["P:\(userPrompt)", "R:First.", "P:one more", "R:Second."])
}

@Test func severalQueuedMessagesArriveTogetherInOrderAndAPromptTurnNeverWaits() async throws {
    let steer = SteerQueue()
    let tool = ProbeTool { _ in steer.push("one"); steer.push("two"); return "ok" }
    let model = ToolScriptModel(rounds: [[call("c1", "a")], [.say("Done.")]], byRequest: true)
    let turn = TurnLoop(model: model, tools: [tool], options: GenerationOptions(), reasons: false, steer: steer) { _ in }
    let outcome = try await run(turn)
    #expect(shape(outcome.added).contains("P:one\n\ntwo"))
    let quiet = ToolScriptModel(rounds: [[.say("Hi.")]])
    let plain = TurnLoop(model: quiet, tools: [], options: GenerationOptions(), reasons: false, steer: SteerQueue()) { _ in }
    _ = try await run(plain)
    #expect(quiet.log.all.count == 1)
}

@Test func theSteerQueueRejectsBlankMessagesBoundsItselfAndKeepsOrder() {
    let queue = SteerQueue()
    #expect(queue.push("   \n") == nil)
    let first = queue.push("first"), second = queue.push("second")
    #expect(queue.withdraw(first!.id) && !queue.withdraw(first!.id))
    #expect(queue.drain().map(\.text) == ["second"] && queue.drain().isEmpty && second != nil)
    var accepted = 0
    for number in 0..<5_000 where queue.push("message \(number)") != nil { accepted += 1 }
    #expect(accepted == SteerQueue.maxItems && queue.pending.count == SteerQueue.maxItems)
    _ = queue.drain()
    #expect(queue.push(String(repeating: "x", count: 100_000))?.text.count == SteerQueue.maxCharacters)
    var total = 0
    for _ in 0..<10 where queue.push(String(repeating: "y", count: SteerQueue.maxCharacters)) != nil { total += 1 }
    #expect(total == 3)
}

@Test func aContinuedReplyShowsOnlyWhatTheModelSaysAfterTheSplit() {
    var first = Reply()
    first.apply(snapshot: "First part."); first.apply(thinking: "plan one")
    first.finish(.complete)
    var next = first.continued()
    next.apply(snapshot: "First part.Second part."); next.apply(thinking: "plan one\n\nplan two")
    #expect(first.text == "First part." && next.text == "Second part." && next.thinking == "\n\nplan two")
}

@Test func aToolTurnKeepsOneSessionForAllItsRounds() async throws {
    let model = ToolScriptModel(rounds: [[call("c1", "alpha")], [call("c2", "beta")], [.say("Done.")]])
    let outcome = try await run(loop(model, [ProbeTool()]))
    #expect(outcome.rounds == 3 && model.log.all.count == 3)
    #expect(model.log.executors == 1)
}

@Test func theNextTurnTakesTheParkedSessionOnlyWhileTheToolDefinitionsAreTheSame() async throws {
    let sessions = SessionKeeper()
    let model = ToolScriptModel(rounds: [[call("c1", "alpha")], [.say("First.")]])
    let first = try await run(loop(model, [ProbeTool()], sessions: sessions))
    _ = try await run(loop(model, [ProbeTool()], sessions: sessions), history: first.added)
    #expect(model.log.executors == 1)
    let seen = shape(model.log.all.last!).filter { $0 != "I:" }
    #expect(seen.prefix(5) == ["P:Look up alpha", "C:c1=probe", "O:c1=RESULT:alpha", "R:First.", "P:Look up alpha"])
    let quiet = ToolScriptModel(rounds: [[.say("Hi.")]], log: model.log)
    _ = try await run(loop(quiet, [ProbeTool(name: "other")], sessions: sessions), history: first.added)
    #expect(model.log.executors == 2)
}

@Test func aSessionIsWarmedOnlyWhenNoTurnIsRunning() async throws {
    let sessions = SessionKeeper()
    let model = ToolScriptModel(rounds: [[.say("Hi.")]])
    let running = sessions.lease(model: model, tools: [ProbeTool()])
    sessions.prewarm(model: model, system: "You are Rick.", tools: [ProbeTool()])
    running.end()
    #expect(!sessions.isRunning)
    _ = try await run(loop(model, [ProbeTool()], sessions: sessions))
    #expect(model.log.executors == 1)
    sessions.prewarm(model: model, system: "You are Rick.", tools: [ProbeTool()])
    _ = try await run(loop(model, [ProbeTool()], sessions: sessions))
    #expect(model.log.executors == 1)
}

@Test func aParkedSessionIsDroppedAfterTheIdlePeriodAndWhenMemoryRunsShort() async throws {
    let sessions = SessionKeeper()
    let model = ToolScriptModel(rounds: [[.say("Hi.")]])
    func waitUntilDropped() async throws { for _ in 0..<500 where sessions.holdsSession { try await Task.sleep(for: .milliseconds(10)) } }
    sessions.keepParked(for: .milliseconds(30))
    _ = try await run(loop(model, [ProbeTool()], sessions: sessions))
    try await waitUntilDropped()
    #expect(!sessions.holdsSession)
    _ = try await run(loop(model, [ProbeTool()], sessions: sessions))
    try await waitUntilDropped()
    #expect(model.log.executors == 2)

    sessions.keepParked(for: .seconds(600))
    _ = try await run(loop(model, [ProbeTool()], sessions: sessions))
    #expect(sessions.holdsSession)
    sessions.dropParked()
    #expect(!sessions.holdsSession)
    _ = try await run(loop(model, [ProbeTool()], sessions: sessions))
    #expect(model.log.executors == 4)
}

@Test func aSmallTranscriptIsNotCountedByTheModelBeforeEachRound() async throws {
    let counts = OSAllocatedUnfairLock(initialState: 0)
    let model = ToolScriptModel(rounds: [[.read(tokens: 400), call("c1", "alpha")], [.read(tokens: 450), .say("Done.")]])
    var small = loop(model, [ProbeTool()])
    small.context = ContextCompactor(limit: 1_000_000, count: { _ in counts.withLock { $0 += 1 }; return 100 })
    _ = try await run(small)
    #expect(counts.withLock { $0 } == 0)
}

@Test func aTranscriptTheModelReportedAsLargeIsCountedBeforeTheNextRound() async throws {
    let counts = OSAllocatedUnfairLock(initialState: 0)
    let model = ToolScriptModel(rounds: [[.read(tokens: 900_000), .say("Checking."), call("c1", "alpha")], [.say("Done.")]])
    var large = loop(model, [ProbeTool()])
    large.context = ContextCompactor(limit: 1_000_000, count: { _ in counts.withLock { $0 += 1 }; return 100 })
    _ = try await run(large)
    #expect(counts.withLock { $0 } == 1)
}
