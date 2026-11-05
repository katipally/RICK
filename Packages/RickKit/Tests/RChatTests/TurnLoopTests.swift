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
    private var offered: [(tools: Int, disallowed: Bool)] = []
    func offer(tools: Int, disallowed: Bool) { lock.withLock { offered.append((tools, disallowed)) } }
    /// What each request carried as its tool definitions and whether it forbade calls.
    var offers: [(tools: Int, disallowed: Bool)] { lock.withLock { offered } }
    func add(_ transcript: [Transcript.Entry]) { lock.withLock { requests.append(transcript) } }
    private var tagged: [TurnTag?] = []
    func tag(_ tag: TurnTag?) { lock.withLock { tagged.append(tag) } }
    /// The turn and round the work was labeled with when each request arrived.
    var tags: [TurnTag?] { lock.withLock { tagged } }
    func executorMade() { lock.withLock { made += 1 } }
    /// Sessions the model has served, since a session makes its executor once.
    var executors: Int { lock.withLock { made } }
    var all: [[Transcript.Entry]] { lock.withLock { requests } }
    /// Returns once the model has been asked `count` times, so a test can act while a request is in flight.
    func requests(reaching count: Int) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while all.count < count, ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(5)) }
    }
    static func == (a: RequestLog, b: RequestLog) -> Bool { a === b }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }
}

private enum Move: Hashable, Sendable {
    case reason(String), say(String), call(id: String, tool: String, json: String)
    /// Holds the request open, so a test can cut it short. The stream shows a text delta only once the next one arrives, so the last delta before a pause is not shown.
    case pause(Duration)
    /// A call whose arguments stop halfway.
    case startCall(id: String, tool: String, json: String)
    /// The model's own count of the request it just read.
    case read(tokens: Int)
    /// The request fails with this HTTP status.
    case fail(status: Int)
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
            configuration.log.tag(TurnTag.current)
            configuration.log.offer(tools: request.enabledToolDefinitions.count, disallowed: request.generationOptions.toolCallingMode == .disallowed)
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
                case .pause(let span): try await Task.sleep(for: span)
                case .fail(let status): throw HTTPFailure(status: status)
                case .startCall(let id, let tool, let json):
                    await channel.send(.toolCalls(entryID: callsID, action: .toolCall(id: id, name: tool, action: .appendArguments(String(json.prefix(json.count / 2)), tokenCount: 1))))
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
    var details: [(id: String, name: String, arguments: String, result: String)] { lock.withLock { events.compactMap { if case .toolDetail(let id, let name, let arguments, let result) = $0 { (id, name, arguments, result) } else { nil } } } }
    var steers: [String] { lock.withLock { events.compactMap { if case .steered(let text) = $0 { text } else { nil } } } }
    var retries: [ModelStreamEvent] { lock.withLock { events.filter { if case .retrying = $0 { true } else { false } } } }
}

private let userPrompt = "Look up alpha"
private let promptEntry = Transcript.Entry.prompt(.init(segments: [.text(.init(content: userPrompt))]))

@Test func theStandardBudgetIsSizedForDesktopWork() {
    let standard = TurnBudget.standard
    #expect(standard.rounds == 48 && standard.toolCalls == 120 && standard.checkpoint == .seconds(180))
}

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
        case .data: "D"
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

@Test func anEmptyReplyGetsOneNudgeFromRickAndTheAnswerToItIsWhatTheUserGets() async throws {
    let model = ToolScriptModel(rounds: [[call("c1", "alpha")], [.say("")], [.say("It says alpha.")]], byRequest: true)
    let emitted = Emitted()
    let outcome = try await run(loop(model, [ProbeTool()], emitted))
    let nudge = "P:Note from Rick: Give your final answer to the user now."
    #expect(TurnLoop.finalAnswerNudge.hasPrefix("Note from Rick:"))
    #expect(shape(outcome.added) == ["P:Look up alpha", "C:c1=probe", "O:c1=RESULT:alpha", nudge, "R:It says alpha."])
    #expect(model.log.all.count == 3 && shape(model.log.all[2]).last == nudge)
    #expect(emitted.texts.last == "It says alpha.")
}

@Test func aNudgeRoundThatFailsEndsWithTheEmptyReplyNoticeInsteadOfThrowing() async throws {
    let model = ToolScriptModel(rounds: [[call("c1", "alpha")], [.say("")], [.fail(status: 400)]], byRequest: true)
    let emitted = Emitted()
    let outcome = try await run(loop(model, [ProbeTool()], emitted))
    let notice = "The model returned an empty reply. Ask again, or switch to another model."
    #expect(shape(outcome.added) == ["P:Look up alpha", "C:c1=probe", "O:c1=RESULT:alpha", "P:" + TurnLoop.finalAnswerNudge, "R:" + notice])
    #expect(model.log.all.count == 3 && emitted.texts.last == notice)
}

@Test func aRoundThatForbidsToolCallsStillCarriesTheToolDefinitionsTheTranscriptNeeds() async throws {
    let model = ToolScriptModel(rounds: [[call("c1", "alpha")], [.say("")], [.say("It says alpha.")]], byRequest: true)
    _ = try await run(loop(model, [ProbeTool()]))
    #expect(model.log.offers.map(\.disallowed) == [false, false, true])
    #expect(model.log.offers.map(\.tools) == [1, 1, 1])
}

@Test func twoEmptyRepliesInARowEndWithAnErrorTheUserCanSee() async throws {
    let model = ToolScriptModel(rounds: [[call("c1", "alpha")], [.say("  \n")]], byRequest: true)
    let emitted = Emitted()
    let outcome = try await run(loop(model, [ProbeTool()], emitted))
    let notice = "The model returned an empty reply. Ask again, or switch to another model."
    #expect(shape(outcome.added) == ["P:Look up alpha", "C:c1=probe", "O:c1=RESULT:alpha", "P:" + TurnLoop.finalAnswerNudge, "R:" + notice])
    #expect(model.log.all.count == 3)
    #expect(emitted.texts.last == notice)
}

@Test func aFirstRoundWithNoReplyAlsoGetsTheError() async throws {
    let outcome = try await run(loop(ToolScriptModel(rounds: [[.say("")]]), []))
    #expect(shape(outcome.added) == ["P:Look up alpha", "P:" + TurnLoop.finalAnswerNudge, "R:The model returned an empty reply. Ask again, or switch to another model."])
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

@Test func aMissingRequiredArgumentIsFilledEmptyAndAnUnknownToolBecomesOutputNotAnError() async throws {
    let model = ToolScriptModel(rounds: [
        [.call(id: "c1", tool: "probe", json: #"{"wrong":1}"#), .call(id: "c2", tool: "nope", json: "{}")],
        [.say("Ok.")]
    ])
    let tool = ProbeTool()
    let outcome = try await run(loop(model, [tool]))
    #expect(tool.ran == [""])
    let shaped = shape(outcome.added)
    #expect(shaped[2] == "O:c1=RESULT:")
    #expect(shaped[3] == "O:c2=There is no tool named nope. Use only the tools you were given.")
    #expect(shaped.last == "R:Ok.")
}

@Test func anUnknownToolNameAloneBecomesOutputNotAnError() async throws {
    let model = ToolScriptModel(rounds: [[.call(id: "c1", tool: "nope", json: "{}")], [.say("Ok.")]])
    let tool = ProbeTool()
    let shaped = shape(try await run(loop(model, [tool])).added)
    #expect(tool.ran.isEmpty)
    #expect(shaped == ["P:Look up alpha", "C:c1=nope", "O:c1=There is no tool named nope. Use only the tools you were given.", "R:Ok."])
}

@Test func anUnknownToolNameBeforeAValidCallStillRunsTheValidCall() async throws {
    let model = ToolScriptModel(rounds: [[.call(id: "c1", tool: "nope", json: "{}"), call("c2", "alpha")], [.say("Ok.")]])
    let tool = ProbeTool()
    let shaped = shape(try await run(loop(model, [tool])).added)
    #expect(tool.ran == ["alpha"])
    #expect(shaped == ["P:Look up alpha", "C:c1=nope,c2=probe", "O:c1=There is no tool named nope. Use only the tools you were given.", "O:c2=RESULT:alpha", "R:Ok."])
}

@Test func aCallMissingARequiredArgumentRunsWithItEmptyInsteadOfCostingARound() async throws {
    let model = ToolScriptModel(rounds: [
        [.call(id: "c1", tool: "probe", json: "{}")],
        [.call(id: "c2", tool: "probe", json: #"{"query":"fixed"}"#)],
        [.say("Done.")]
    ])
    let tool = ProbeTool()
    let shaped = shape(try await run(loop(model, [tool])).added)
    #expect(shaped[2] == "O:c1=RESULT:")
    #expect(tool.ran == ["", "fixed"] && shaped.last == "R:Done.")
}

@Test func argumentsThatAreNotJSONAtAllEndTheTurnWithTheSessionsErrorAndRunNothing() async {
    let model = ToolScriptModel(rounds: [[.call(id: "c1", tool: "probe", json: "{not json")], [.say("Unreachable.")]])
    let tool = ProbeTool()
    await #expect(throws: GeneratedContent.ParsingError.self) { _ = try await run(loop(model, [tool])) }
    #expect(tool.ran.isEmpty)
    #expect(model.log.all.count == 1)
}

@Test func theRoundBudgetStopsTheTurnAfterOneWrapUpRoundAndTellsTheUser() async throws {
    let model = ToolScriptModel(rounds: [[call("c", "again")]])
    let tool = ProbeTool()
    let emitted = Emitted()
    let outcome = try await run(loop(model, [tool], budget: TurnBudget(rounds: 2), emitted))
    #expect(tool.ran.count == 2)
    #expect(model.log.all.count == 3)
    #expect(outcome.limit == .rounds && outcome.rounds == 3)
    #expect(emitted.texts.last?.contains("used its limit of 2 model rounds") == true)
    guard case .response(let response)? = outcome.added.last, case .text(let text)? = response.segments.first else {
        Issue.record("The turn must end with the notice"); return
    }
    #expect(text.content.contains("used its limit of 2 model rounds"))
}

@Test func theThirdIdenticalCallIsWarnedAboutNotRunAndTheFourthEndsTheTurn() async throws {
    let model = ToolScriptModel(rounds: [[call("c", "again")]])
    let tool = ProbeTool()
    let emitted = Emitted()
    let outcome = try await run(loop(model, [tool], emitted))
    #expect(tool.ran.count == 2 && model.log.all.count == 5 && outcome.limit == .repeated)
    #expect(emitted.texts.last?.contains("I got stuck repeating the same probe call, so I stopped.") == true)
    let outputs = shape(outcome.added).filter { $0.hasPrefix("O:c=") }
    #expect(outputs[2] == "O:c=You called probe with the same arguments 3 times; the result will not change. Try a different approach or answer with what you have.")
    #expect(outputs[3] == "O:c=Not run: the same probe call was made 3 times in a row.")
}

@Test func differentArgumentsOrAnotherCallBetweenAreNotARepeat() async throws {
    let model = ToolScriptModel(rounds: [[call("c1", "a"), call("c2", "b"), call("c3", "a"), call("c4", "a")], [.say("Done.")]])
    let tool = ProbeTool()
    let outcome = try await run(loop(model, [tool]))
    #expect(tool.ran.count == 4 && outcome.limit == nil)
}

private func output(_ id: String, in outcome: TurnLoop.Outcome) -> String {
    shape(outcome.added).first { $0.hasPrefix("O:\(id)=") } ?? ""
}

private func distinctCalls(_ count: Int, tool: (Int) -> String = { _ in "probe" }) -> ToolScriptModel {
    ToolScriptModel(rounds: (1...count).map { [call("c\($0)", "q\($0)", tool: tool($0))] } + [[.say("Done.")]])
}

@Test func oneToolUsedAgainAndAgainWithNewArgumentsGetsANoteThenEndsTheTurnOnTheNextWindow() async throws {
    let model = distinctCalls(12)
    let tool = ProbeTool()
    let emitted = Emitted()
    let outcome = try await run(loop(model, [tool], emitted))
    #expect(output("c4", in: outcome) == "O:c4=RESULT:q4")
    #expect(output("c5", in: outcome).contains("RESULT:q5") && output("c5", in: outcome).contains("a cycle rather than progress") && output("c5", in: outcome).contains("probe x5"))
    #expect(tool.ran.count == 9 && outcome.limit == .repeated)
    #expect(output("c10", in: outcome).contains("Not run: this turn kept cycling"))
    #expect(emitted.texts.last?.contains("I got stuck repeating the same steps (probe x5), so I stopped.") == true)
}

@Test func twoToolsTakingTurnsThreeTimesIsACycleEvenWithNewArgumentsEachTime() async throws {
    let model = distinctCalls(6) { $0 % 2 == 0 ? "other" : "probe" }
    let outcome = try await run(loop(model, [ProbeTool(), ProbeTool(name: "other")]))
    #expect(output("c5", in: outcome) == "O:c5=RESULT:q5" && output("c6", in: outcome).contains("probe x3, other x3"))
    #expect(outcome.limit == nil)
}

@Test func aMixOfToolsThatNeverRepeatsAPatternIsLeftAlone() async throws {
    let names = ["probe", "other", "third", "probe", "third", "other", "probe", "probe", "other"]
    let model = distinctCalls(names.count) { names[$0 - 1] }
    let outcome = try await run(loop(model, [ProbeTool(), ProbeTool(name: "other"), ProbeTool(name: "third")]))
    #expect(outcome.limit == nil && !shape(outcome.added).contains { $0.contains("cycle rather than progress") })
}

@Test func aMultiActionToolMayRunManyTimesInARowWithNewArgumentsWithoutBeingCalledOveruse() async throws {
    let model = distinctCalls(14) { _ in "computer" }
    let tool = ProbeTool(name: "computer")
    let outcome = try await run(loop(model, [tool]))
    #expect(tool.ran.count == 14 && outcome.limit == nil)
    #expect(!shape(outcome.added).contains { $0.contains("cycle rather than progress") })
    #expect(shape(outcome.added).last == "R:Done.")
}

@Test func twoMultiActionToolsTakingTurnsAreStillACycle() async throws {
    let model = distinctCalls(6) { $0 % 2 == 0 ? "browse" : "computer" }
    let outcome = try await run(loop(model, [ProbeTool(name: "computer"), ProbeTool(name: "browse")]))
    #expect(output("c5", in: outcome) == "O:c5=RESULT:q5" && output("c6", in: outcome).contains("computer x3, browse x3"))
}

private func wrapUpFor(_ clause: String) -> String { "P:Note from Rick: this turn \(clause), so no more tools can run. In a short reply, say what you finished, what is left, and how the user can continue." }

@Test func aBudgetStopEndsWithTheModelsOwnWrapUpWhenItGivesOne() async throws {
    let summary = "I looked up a and b. Nothing else is left; ask me to continue."
    let model = ToolScriptModel(rounds: [[call("c1", "a")], [call("c2", "b")], [.say(summary)]], byRequest: true)
    let tool = ProbeTool()
    let emitted = Emitted()
    let outcome = try await run(loop(model, [tool], budget: TurnBudget(rounds: 2), emitted))
    #expect(tool.ran == ["a", "b"] && model.log.all.count == 3)
    #expect(outcome.limit == .rounds && outcome.rounds == 3)
    #expect(shape(outcome.added).suffix(2) == [wrapUpFor("used its limit of 2 model rounds"), "R:" + summary])
    #expect(shape(model.log.all[2]).last == wrapUpFor("used its limit of 2 model rounds"))
    #expect(emitted.texts.last == summary && !(emitted.texts.last ?? "").contains("I stopped before finishing"))
}

@Test func aLoopEndsWithTheModelsOwnWrapUpToo() async throws {
    let summary = "I kept asking the same thing. Tell me what to try instead."
    let model = ToolScriptModel(rounds: Array(repeating: [call("c", "again")], count: 4) + [[.say(summary)]], byRequest: true)
    let tool = ProbeTool()
    let outcome = try await run(loop(model, [tool]))
    #expect(tool.ran.count == 2 && model.log.all.count == 5 && outcome.limit == .repeated)
    #expect(shape(outcome.added).suffix(2) == [wrapUpFor("kept repeating the same steps"), "R:" + summary])
}

@Test func aBlankWrapUpFallsBackToThePlainNoticeAndKeepsTheLimit() async throws {
    let model = ToolScriptModel(rounds: [[call("c1", "a")], [call("c2", "b")], [.say("  ")]], byRequest: true)
    let emitted = Emitted()
    let outcome = try await run(loop(model, [ProbeTool()], budget: TurnBudget(rounds: 2), emitted))
    #expect(model.log.all.count == 3 && outcome.limit == .rounds)
    #expect(emitted.texts.last?.contains("I stopped before finishing: this turn used its limit of 2 model rounds.") == true)
    guard case .response(let response)? = outcome.added.last, case .text(let text)? = response.segments.first else {
        Issue.record("The turn must end with the notice"); return
    }
    #expect(text.content.contains("Done: 2 tool calls ran (probe x2)"))
}

@Test func aFirstRepeatIsWarnedAboutAndTheTurnContinuesWhenTheModelChangesCourse() async throws {
    let model = ToolScriptModel(rounds: [[call("c1", "again")], [call("c2", "again")], [call("c3", "again")], [call("c4", "other")], [.say("Done.")]])
    let tool = ProbeTool()
    let outcome = try await run(loop(model, [tool]))
    #expect(tool.ran == ["again", "again", "other"] && outcome.limit == nil)
    #expect(output("c3", in: outcome) == "O:c3=You called probe with the same arguments 3 times; the result will not change. Try a different approach or answer with what you have.")
    #expect(shape(outcome.added).last == "R:Done.")
}

@Test func aPollingToolMayBeCalledAgainWithTheSameArgumentsWithoutBeingCalledALoop() async throws {
    let model = ToolScriptModel(rounds: Array(repeating: [call("w", "same", tool: "wait_until")], count: 6) + [[.say("Done.")]])
    let tool = ProbeTool(name: "wait_until")
    let outcome = try await run(loop(model, [tool]))
    #expect(tool.ran.count == 6 && outcome.limit == nil)
    #expect(shape(outcome.added).filter { $0.hasPrefix("O:w=") }.allSatisfy { $0 == "O:w=RESULT:same" })
    #expect(shape(outcome.added).last == "R:Done.")
}

private struct PlanProbe: Tool {
    let name = UpdatePlanArguments.toolName
    let description = "Keeps a plan."
    func call(arguments: UpdatePlanArguments) async throws -> String { "Plan updated." }
}

private func planJSON(_ steps: [(String, String)]) -> String {
    let body = steps.map { #"{"step":"\#($0.0)","status":"\#($0.1)"}"# }.joined(separator: ",")
    return #"{"plan":[\#(body)]}"#
}

private func planCall(_ steps: [(String, String)]) -> Move {
    .call(id: "p1", tool: UpdatePlanArguments.toolName, json: planJSON(steps))
}

@Generable private struct UseToolStubArguments { var tool: String; var argumentsJSON: String }

/// Stands in for `use_tool`, which lives in RTools: it answers every call with `reply` and counts the runs.
private final class UseToolStub: Tool, @unchecked Sendable {
    typealias Arguments = UseToolStubArguments
    let name = "use_tool"
    let description = "Runs a deferred tool."
    private let lock = NSLock()
    private var runs = 0
    private let reply: String
    init(reply: String) { self.reply = reply }
    var ran: Int { lock.withLock { runs } }
    func call(arguments: UseToolStubArguments) async throws -> String { lock.withLock { runs += 1 }; return reply }
}

private func useToolCall(_ id: String, _ tool: String, _ arguments: String) -> Move {
    let json = (try? JSONEncoder().encode(["tool": tool, "argumentsJSON": arguments])).map { String(decoding: $0, as: UTF8.self) } ?? ""
    return .call(id: id, tool: "use_tool", json: json)
}

@Test func aTurnThatEndsWithPlanStepsOpenIsNudgedOnceToFinishThem() async throws {
    let model = ToolScriptModel(rounds: [[planCall([("Read", "completed"), ("Write", "pending"), ("Send", "in_progress")])], [.say("Read it.")], [.say("All done.")]], byRequest: true)
    let emitted = Emitted()
    let outcome = try await run(loop(model, [PlanProbe()], emitted))
    let nudge = "These plan steps are not done: Write; Send. Finish them, or say why they can't be done."
    #expect(shape(outcome.added) == ["P:Look up alpha", "C:p1=update_plan", "O:p1=Plan updated.", "R:Read it.", "P:" + nudge, "R:All done."])
    #expect(model.log.all.count == 3 && shape(model.log.all[2]).last == "P:" + nudge)
    #expect(emitted.texts.last == "Read it.\n\nAll done.")
}

@Test func aPlanMadeThroughUseToolIsTrackedAndNudgedOnceToo() async throws {
    let model = ToolScriptModel(rounds: [[useToolCall("p1", UpdatePlanArguments.toolName, planJSON([("Read", "completed"), ("Write", "pending")]))], [.say("Read it.")], [.say("All done.")]], byRequest: true)
    let outcome = try await run(loop(model, [UseToolStub(reply: "Plan updated:\n[x] Read\n[ ] Write")]))
    let nudge = "These plan steps are not done: Write. Finish them, or say why they can't be done."
    #expect(model.log.all.count == 3 && shape(outcome.added).filter { $0 == "P:" + nudge }.count == 1)
    #expect(shape(outcome.added).last == "R:All done.")
}

@Test func aPlanThatFailedThroughUseToolIsNotTracked() async throws {
    let model = ToolScriptModel(rounds: [[useToolCall("p1", UpdatePlanArguments.toolName, planJSON([("Write", "pending")]))], [.say("Done.")]], byRequest: true)
    let outcome = try await run(loop(model, [UseToolStub(reply: "update_plan failed: Give 1 to 12 steps.")]))
    #expect(model.log.all.count == 2 && !shape(outcome.added).contains { $0.hasPrefix("P:These plan steps") })
}

@Test func theNudgeNeverRepeatsEvenIfTheStepsStayOpen() async throws {
    let model = ToolScriptModel(rounds: [[planCall([("Write", "pending")])], [.say("First.")], [.say("Second.")], [.say("Third.")]], byRequest: true)
    let outcome = try await run(loop(model, [PlanProbe()]))
    #expect(model.log.all.count == 3 && shape(outcome.added).filter { $0.hasPrefix("P:These plan steps") }.count == 1)
}

@Test func aFinishedPlanOrNoPlanAtAllNeverGetsANudge() async throws {
    let finished = ToolScriptModel(rounds: [[planCall([("Read", "completed"), ("Write", "completed")])], [.say("Done.")]], byRequest: true)
    let outcome = try await run(loop(finished, [PlanProbe()]))
    #expect(finished.log.all.count == 2 && !shape(outcome.added).contains { $0.hasPrefix("P:These plan steps") })
    let none = ToolScriptModel(rounds: [[call("c1", "alpha")], [.say("Done.")]], byRequest: true)
    _ = try await run(loop(none, [ProbeTool()]))
    #expect(none.log.all.count == 2)
}

@Test func aPollingToolCalledThroughUseToolIsExemptFromTheIdenticalCallRule() async throws {
    let model = ToolScriptModel(rounds: Array(repeating: [useToolCall("w", "wait_until", #"{"query":"same"}"#)], count: 6) + [[.say("Done.")]])
    let tool = UseToolStub(reply: "RESULT:same")
    let outcome = try await run(loop(model, [tool]))
    #expect(tool.ran == 6 && outcome.limit == nil)
    #expect(shape(outcome.added).last == "R:Done.")
}

@Test func theCheckpointNoteIsAddedOnceAfterTheTurnHasWorkedLongEnough() async throws {
    let time = ManualClock()
    let tool = ProbeTool { _ in time.advance(.milliseconds(300)); return "slow" }
    let model = ToolScriptModel(rounds: [[call("c1", "a")], [call("c2", "b")], [call("c3", "c")], [.say("Done.")]])
    var budget = TurnBudget()
    budget.checkpoint = .milliseconds(500)
    var turn = recovering(model, [tool], budget: budget)
    turn.now = time.now
    let outcome = try await run(turn)
    #expect(output("c1", in: outcome) == "O:c1=slow" && output("c2", in: outcome).contains("this is taking long") && output("c3", in: outcome) == "O:c3=slow")
    #expect(outcome.limit == nil)
}

@Test func everyCallRecordsItsFullArgumentsAndAResultCappedForTheTurnsRecord() async throws {
    let tool = ProbeTool { _ in String(repeating: "x", count: 10_000) }
    let model = ToolScriptModel(rounds: [[call("c1", "alpha")], [.say("Done.")]])
    let emitted = Emitted()
    _ = try await run(loop(model, [tool], emitted))
    let detail = try #require(emitted.details.first)
    #expect(emitted.details.count == 1 && detail.id == "c1" && detail.name == "probe")
    #expect(detail.arguments.contains("alpha") && detail.result.count == 4_096)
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

@Test func everyModelRoundIsLabeledWithTheTurnAndItsOwnRound() async throws {
    let model = ToolScriptModel(rounds: [[call("c1", "alpha")], [call("c2", "beta")], [.say("Done.")]])
    let backend = LocalBackend(model: model, contextSize: 8192) { entries, _ in entries.count * 10 }
    for try await _ in FoundationChatModel(backend: backend, tools: [ProbeTool()]).stream(ModelRequest(messages: [.user("Go")], turnID: "task-7")) {}
    #expect(model.log.tags == [TurnTag(turn: "task-7", round: 1), TurnTag(turn: "task-7", round: 2), TurnTag(turn: "task-7", round: 3)])
    #expect(TurnTag.logSuffix == "", "outside a turn nothing is appended")
}

@Test func aTurnTagWritesOnlyWhatIsKnown() {
    #expect(TurnTag(turn: "abc", round: 2).suffix == ", turn abc, round 2")
    #expect(TurnTag(turn: "abc").suffix == ", turn abc")
    #expect(TurnTag(round: 4).suffix == ", round 4")
    #expect(TurnTag().suffix == "")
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
    #expect(tool.ran == ["a", "b"] && model.log.all.count == 2)
    #expect(outcome.limit == .toolCalls && outcome.rounds == 2)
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
    let model = ToolScriptModel(rounds: [[.say("one"), .say("two"), call("c", "x")], [call("d", "y")]], byRequest: true)
    let emitted = Emitted()
    let outcome = try await run(recovering(model, [ProbeTool()], budget: TurnBudget(outputTokens: 1), emitted))
    #expect(model.log.all.count == 2 && emitted.texts.last?.contains("output tokens") == true && outcome.limit == .outputTokens)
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
    #expect(ChatError.explaining(HTTPFailure(status: 401), stage: "x", provider: "OpenAI") == .modelDeclined("Your OpenAI key was rejected. Check it in Settings > Models."))
    #expect(ChatError.explaining(HTTPFailure(status: 429), stage: "x", provider: "OpenAI") == .modelDeclined("OpenAI is rate limiting Rick. Try again in a minute, or switch model in Settings."))
    #expect(ChatError.explaining(HTTPFailure(status: 503), stage: "x", provider: "OpenAI") == .modelDeclined("OpenAI is having trouble right now. Try again shortly."))
    #expect(ChatError.explaining(HTTPFailure(status: 413), stage: "x") == .modelDeclined("This conversation got too long. Start a new chat to continue."))
    #expect(ChatError.explaining(HTTPFailure(status: 402, message: "credit balance"), stage: "x", provider: "OpenAI") == .modelDeclined("Something went wrong. Try again, or start a new chat."))
    #expect(ChatError.explaining(URLError(.timedOut), stage: "x", provider: "OpenAI") == .modelDeclined("OpenAI took too long to answer. Try again."))
    #expect(ChatError.explaining(URLError(.notConnectedToInternet), stage: "x").errorDescription?.contains("can’t reach the internet") == true)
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

/// A turn clock that moves only when a test says so, so a budget is spent by what the test does and never by the machine's speed.
private final class ManualClock: Sendable {
    private let instant = OSAllocatedUnfairLock(initialState: ContinuousClock.now)
    var now: @Sendable () -> ContinuousClock.Instant { { [self] in instant.withLock { $0 } } }
    func advance(_ span: Duration) { instant.withLock { $0 += span } }
}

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
    #expect(ChatError.explaining(ModelStall(limit: quick), stage: "generate a response").localizedDescription.contains("took too long"))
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
    let time = ManualClock()
    let tool = ProbeTool { _ in
        let clock = TurnClock.current
        clock?.pause()
        time.advance(.milliseconds(1_200))
        try await Task.sleep(for: .milliseconds(100))
        clock?.resume()
        return "answered"
    }
    let model = ToolScriptModel(rounds: [[call("c1", "ask")], [.say("Done.")]])
    var turn = recovering(model, [tool], budget: TurnBudget(wallClock: .seconds(1), toolStall: .milliseconds(400)))
    turn.now = time.now
    let outcome = try await run(turn)
    #expect(shape(outcome.added).contains("O:c1=answered") && shape(outcome.added).last == "R:Done.")
}

@Test func theWallClockStopsTheTurnBetweenCallsAndSaysSo() async throws {
    let time = ManualClock()
    let tool = ProbeTool { _ in time.advance(.milliseconds(700)); return "slow" }
    let emitted = Emitted()
    let model = ToolScriptModel(rounds: [[call("c1", "a"), call("c2", "b")], [.say("Unreachable.")]])
    var turn = recovering(model, [tool], budget: TurnBudget(wallClock: .milliseconds(500)), emitted)
    turn.now = time.now
    let outcome = try await run(turn)
    #expect(tool.ran == ["a"] && model.log.all.count == 2 && outcome.limit == .wallClock)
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
    #expect(shape(outcome.added).suffix(2) == ["P:one more", "R:Second."])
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

private let interrupted = "\n[Interrupted by the user's new message.]"

private func steering(_ model: ToolScriptModel, _ tools: [any Tool], _ steer: SteerQueue, budget: TurnBudget = TurnBudget(), _ emitted: Emitted = Emitted()) -> TurnLoop {
    TurnLoop(model: model, tools: tools, options: GenerationOptions(), reasons: true, budget: budget, steer: steer) { emitted.add($0) }
}

/// Sends `text` once the model's `request`th request has had time to stream, as a person would: while the round waits for more.
private func message(_ text: String, into steer: SteerQueue, during request: Int, of model: ToolScriptModel, after settle: Duration = .milliseconds(300)) async {
    await model.log.requests(reaching: request)
    try? await Task.sleep(for: settle)
    steer.push(text)
}

@Test func aMessageDuringARoundCutsOnlyThatRoundKeepsWhatWasShownAndDoesNotSpendTheBudget() async throws {
    let steer = SteerQueue(), emitted = Emitted()
    let model = ToolScriptModel(rounds: [[.say("Partly"), .say(" more"), .say(" still"), .pause(.seconds(30))], [.say(" redone.")]], byRequest: true)
    async let result = run(steering(model, [], steer, emitted))
    await message("use beta", into: steer, during: 1, of: model)
    let outcome = try await result
    #expect(shape(outcome.added) == ["P:\(userPrompt)", "R:Partly more" + interrupted, "P:use beta", "R: redone."])
    let requests = model.log.all
    #expect(requests.count == 2 && outcome.rounds == 1)
    #expect(shape(requests[1]).filter { !$0.hasPrefix("I:") } == ["P:\(userPrompt)", "R:Partly more" + interrupted, "P:use beta"])
    #expect(emitted.steers == ["use beta"] && steer.pending.isEmpty)
    #expect(emitted.texts.last == "Partly more redone." && !emitted.texts.contains { $0.contains("Interrupted") })
}

@Test func aMessageDuringARoundKeepsTheThinkingAlreadyShown() async throws {
    let steer = SteerQueue(), emitted = Emitted()
    let model = ToolScriptModel(rounds: [[.reason("Weighing"), .reason(" options"), .reason(" now"), .say("Partly"), .say(" more"), .pause(.seconds(30))], [.reason("Again"), .say(" redone.")]], byRequest: true)
    async let result = run(steering(model, [], steer, emitted))
    await message("use beta", into: steer, during: 1, of: model)
    _ = try await result
    let shown = try #require(emitted.thinking.first { $0.contains("Weighing") })
    #expect(emitted.thinking.last == shown + "\n\nAgain")
}

@Test func aMessageDuringARoundKeepsEveryToolOutputThatAlreadyCame() async throws {
    let steer = SteerQueue(), tool = ProbeTool()
    let model = ToolScriptModel(rounds: [[call("c1", "alpha")], [.say("Looking"), .say(" around"), .say(" now"), .pause(.seconds(30))], [.say("Done.")]], byRequest: true)
    async let result = run(steering(model, [tool], steer))
    await message("check beta too", into: steer, during: 2, of: model)
    let outcome = try await result
    #expect(tool.ran == ["alpha"])
    #expect(shape(model.log.all[2]).filter { !$0.hasPrefix("I:") } == ["P:\(userPrompt)", "C:c1=probe", "O:c1=RESULT:alpha", "R:Looking around" + interrupted, "P:check beta too"])
    #expect(shape(outcome.added).last == "R:Done.")
}

@Test func aToolCallThatWasStillBeingWrittenIsDroppedAndNeverRuns() async throws {
    let steer = SteerQueue(), tool = ProbeTool()
    let model = ToolScriptModel(rounds: [[.say("Checking."), .say(" ok"), .say(" now"), .startCall(id: "c1", tool: "probe", json: #"{"query":"alpha"}"#), .pause(.seconds(30))], [.say("Fine.")]], byRequest: true)
    async let result = run(steering(model, [tool], steer))
    await message("never mind the lookup", into: steer, during: 1, of: model)
    let outcome = try await result
    #expect(tool.ran.isEmpty)
    let added = shape(outcome.added)
    #expect(added.count == 4 && added[1].hasPrefix("R:Checking. ok") && added[1].hasSuffix(interrupted) && added[2...] == ["P:never mind the lookup", "R:Fine."])
}

@Test func aMessageDuringASlowToolEndsTheWaitHonestlyAndLaterCallsAreNotRun() async throws {
    let steer = SteerQueue()
    let tool = ProbeTool { query in
        guard query == "slow" else { return "RESULT:" + query }
        steer.push("stop that, do beta")
        try await Task.sleep(for: .seconds(30))
        return "late"
    }
    let model = ToolScriptModel(rounds: [[call("c1", "slow"), call("c2", "next")], [.say("Reconsidered.")]], byRequest: true)
    let outcome = try await run(steering(model, [tool], steer, budget: TurnBudget(steerGrace: .milliseconds(50))))
    #expect(tool.ran == ["slow"])
    let added = shape(outcome.added)
    #expect(added.contains { $0.hasPrefix("O:c1=Interrupted: the user sent a new message while probe was running") && $0.contains("may have partly or fully taken effect") && $0.contains("do not repeat it blindly") })
    #expect(added.contains("O:c2=Not run: the user sent a new message first. Reconsider in light of it.") && added.suffix(2) == ["P:stop that, do beta", "R:Reconsidered."])
}

@Test func aMessageNeverCancelsAToolWhileTheClockWaitsOnAnApproval() async throws {
    let steer = SteerQueue()
    let tool = ProbeTool { _ in
        let clock = TurnClock.current
        clock?.pause()
        steer.push("hurry up")
        try await Task.sleep(for: .milliseconds(400))
        clock?.resume()
        return "answered"
    }
    let model = ToolScriptModel(rounds: [[call("c1", "ask")], [.say("Done.")]], byRequest: true)
    let outcome = try await run(steering(model, [tool], steer, budget: TurnBudget(steerGrace: .milliseconds(100))))
    #expect(shape(outcome.added) == ["P:\(userPrompt)", "C:c1=probe", "O:c1=answered", "P:hurry up", "R:Done."])
}

@Test func aToolThatRunsALoopOfItsOwnIsCancelledAtOnceNotAfterTheGrace() async throws {
    let steer = SteerQueue()
    let tool = ProbeTool(name: "desktop_worker") { _ in
        steer.push("wrong window")
        try await Task.sleep(for: .seconds(30))
        return "late"
    }
    let model = ToolScriptModel(rounds: [[call("c1", "open", tool: "desktop_worker")], [.say("Retrying.")]], byRequest: true)
    let outcome = try await run(steering(model, [tool], steer, budget: TurnBudget(steerGrace: .seconds(60))))
    #expect(shape(outcome.added).contains { $0.hasPrefix("O:c1=Interrupted: the user sent a new message while desktop_worker was running") })
}

@Test func theSteeredFlagHoldsWhileTheInterruptedStepUnwindsAndIsGoneForTheNextStep() async throws {
    let steer = SteerQueue()
    let seen = OSAllocatedUnfairLock(initialState: [String: Bool]())
    let slow = ProbeTool { _ in
        steer.push("new direction")
        do { try await Task.sleep(for: .seconds(30)) } catch { seen.withLock { $0["unwinding"] = TurnClock.current?.steered }; throw error }
        return "late"
    }
    let next = ProbeTool(name: "next") { _ in seen.withLock { $0["next"] = TurnClock.current?.steered }; return "ok" }
    let model = ToolScriptModel(rounds: [[call("c1", "slow")], [call("c2", "go", tool: "next")], [.say("Done.")]], byRequest: true)
    _ = try await run(steering(model, [slow, next], steer, budget: TurnBudget(steerGrace: .milliseconds(50))))
    #expect(seen.withLock { $0 } == ["unwinding": true, "next": false])
}

@Test func cancellingTheTurnIsStillAFullStopWithNoExtraRequest() async throws {
    let steer = SteerQueue()
    let model = ToolScriptModel(rounds: [[.say("Working"), .say("!"), .say("!"), .pause(.seconds(30))], [.say("Unreachable.")]], byRequest: true)
    let turn = steering(model, [], steer)
    let task = Task { try await run(turn) }
    await model.log.requests(reaching: 1)
    task.cancel()
    await #expect(throws: CancellationError.self) { _ = try await task.value }
    #expect(model.log.all.count == 1)
}

@Test func aSteerRestartsARoundOnlyAsOftenAsTheQueueHoldsMessages() async throws {
    let steer = SteerQueue(), emitted = Emitted()
    let cap = SteerQueue.maxItems
    let rounds = Array(repeating: [Move.say("x"), .say("y"), .say("z"), .pause(.seconds(30))], count: cap) + [[.say("Done."), .say("."), .pause(.milliseconds(300))]]
    let model = ToolScriptModel(rounds: rounds, byRequest: true)
    async let result = run(steering(model, [], steer, emitted))
    for request in 1...cap + 1 { await message("again", into: steer, during: request, of: model, after: .milliseconds(50)) }
    let outcome = try await result
    #expect(model.log.all.count == cap + 2 && outcome.rounds == 2)
    #expect(emitted.steers.count == cap + 1 && steer.pending.isEmpty)
}

@Test func arrivalReturnsAtOnceWhileAMessageWaitsAndOtherwiseWhenOneIsPushed() async {
    let queue = SteerQueue()
    queue.push("waiting")
    await queue.arrival()

    _ = queue.drain()
    let waiters = (0..<3).map { _ in Task { await queue.arrival(); return queue.pending.count } }
    try? await Task.sleep(for: .milliseconds(30))
    queue.push("now")
    for waiter in waiters { #expect(await waiter.value == 1) }
}

@Test func aCancelledArrivalIsReleasedAndLeavesTheQueueWorking() async {
    let queue = SteerQueue()
    let waiter = Task { await queue.arrival() }
    try? await Task.sleep(for: .milliseconds(30))
    waiter.cancel()
    await waiter.value
    let late = Task { await queue.arrival() }
    try? await Task.sleep(for: .milliseconds(30))
    queue.push("hello")
    await late.value
    let precancelled = Task { withUnsafeCurrentTask { $0?.cancel() }; _ = queue.drain(); await queue.arrival() }
    await precancelled.value
}
