import Foundation
import FoundationModels
import Testing
import os
@testable import RChat

/// What a scripted model was asked, one transcript per model request.
private final class RequestLog: Hashable, @unchecked Sendable {
    private let lock = NSLock()
    private var requests: [[Transcript.Entry]] = []
    func add(_ transcript: [Transcript.Entry]) { lock.withLock { requests.append(transcript) } }
    var all: [[Transcript.Entry]] { lock.withLock { requests } }
    static func == (a: RequestLog, b: RequestLog) -> Bool { a === b }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

private enum Move: Hashable, Sendable {
    case reason(String), say(String), call(id: String, tool: String, json: String)
}

/// A `LanguageModel` that plays one list of moves per round. A round is the number of tool calls already
/// made since the turn's prompt, so a replayed history never shifts the script. With `byRequest` a round is
/// the request's position instead, so a retry of the same round can play something else.
private struct ToolScriptModel: LanguageModel {
    var rounds: [[Move]]
    var byRequest = false
    var log = RequestLog()
    var capabilities = LanguageModelCapabilities([.toolCalling, .reasoning])
    var executorConfiguration: Executor.Configuration { .init(rounds: rounds, byRequest: byRequest, log: log) }

    struct Executor: LanguageModelExecutor {
        struct Configuration: Hashable, Sendable { var rounds: [[Move]]; var byRequest: Bool; var log: RequestLog }
        typealias Model = ToolScriptModel
        let configuration: Configuration
        init(configuration: Configuration) throws { self.configuration = configuration }

        func respond(to request: LanguageModelExecutorGenerationRequest, model: ToolScriptModel, streamingInto channel: LanguageModelExecutorGenerationChannel) async throws {
            let transcript = Array(request.transcript)
            configuration.log.add(transcript)
            let reasoningID = UUID().uuidString, callsID = UUID().uuidString
            var responseID = UUID().uuidString
            let lastPrompt = transcript.lastIndex { if case .prompt = $0 { true } else { false } } ?? 0
            let made = transcript[lastPrompt...].filter { if case .toolCalls = $0 { true } else { false } }.count
            let round = configuration.byRequest ? configuration.log.all.count - 1 : made
            for move in configuration.rounds[min(round, configuration.rounds.count - 1)] {
                switch move {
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
}

private let userPrompt = "Look up alpha"
private let promptEntry = Transcript.Entry.prompt(.init(segments: [.text(.init(content: userPrompt))]))

private func loop(_ model: ToolScriptModel, _ tools: [any Tool], maxRounds: Int = TurnLoop.maxRounds, _ emitted: Emitted = Emitted()) -> TurnLoop {
    TurnLoop(model: model, tools: tools, options: GenerationOptions(), reasons: true, maxRounds: maxRounds) { emitted.add($0) }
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
    let outcome = try await run(loop(model, [tool], maxRounds: 3, emitted))
    #expect(tool.ran.count == 3)
    #expect(model.log.all.count == 3)
    #expect(emitted.texts.last?.contains("I stopped after 3 tool steps") == true)
    guard case .response(let response)? = outcome.added.last, case .text(let text)? = response.segments.first else {
        Issue.record("The turn must end with the notice"); return
    }
    #expect(text.content.contains("I stopped after 3 tool steps"))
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
