import Foundation
import os
import RChat
import RHome
import RStore
import Testing
@testable import REngine

private let epoch = Date(timeIntervalSince1970: 1_800_000_000)

private final class ScriptedHost: StepHost {
    struct State: Sendable {
        var shells: [String: StepOutput] = [:]
        var toolReplies: [String: String] = [:]
        var llmReplies: [String] = []
        var answer = StepAnswer.approved
        var stdin: [String: String] = [:]
        var env: [String: [String: String]] = [:]
        var toolCalls: [(String, String)] = []
        var prompts: [String] = []
        var saved: [Int] = []
        var parked: [(step: String, token: String)] = []
        var events: [RickEvent] = []
        var asked: [(message: String, preview: String?, token: String)] = []
    }
    let state = OSAllocatedUnfairLock(initialState: State())
    let hasModel: Bool
    init(hasModel: Bool = true) { self.hasModel = hasModel }

    func shell(_ step: RoutineStep, stdin: String?, env: [String: String]) async throws -> StepOutput {
        state.withLock { $0.stdin[step.id] = stdin; $0.env[step.id] = env }
        return state.withLock { $0.shells[step.id] } ?? StepOutput(text: "", ok: true, exit: 0)
    }
    func tool(_ name: String, arguments json: String) async throws -> String {
        state.withLock { $0.toolCalls.append((name, json)) }
        return state.withLock { $0.toolReplies[name] } ?? ""
    }
    func model() async -> (any StepModel)? { hasModel ? ScriptedModel(host: self) : nil }
    func ask(message: String, preview: String?, token: String, wait: Duration) async -> StepAnswer {
        state.withLock { $0.asked.append((message, preview, token)); return $0.answer }
    }
    func record(_ event: RickEvent) async { state.withLock { $0.events.append(event) } }
    func save(cursor: Int, outputs: StepOutputs) async { state.withLock { $0.saved.append(cursor) } }
    func park(step: String, token: String, expires: Date) async { state.withLock { $0.parked.append((step, token)) } }
}

private struct ScriptedModel: StepModel {
    let host: ScriptedHost
    func complete(prompt: String, data: String?, schemaJSON: String?, maxTokens: Int) async throws -> String {
        host.state.withLock { state in
            state.prompts.append(prompt + (data.map { "|" + $0 } ?? ""))
            return state.llmReplies.isEmpty ? "" : state.llmReplies.removeFirst()
        }
    }
}

private func step(_ id: String, _ action: RoutineStep.Action, when: String? = nil, timeout: Int = 30, keepGoing: Bool = false, maxOutput: Int = 16_384, reports: Bool = false) -> RoutineStep {
    RoutineStep(id: id, action: action, when: when.flatMap { try? StepCondition(parsing: $0) }, timeout: timeout, continuesOnError: keepGoing, maxOutput: maxOutput, reports: reports)
}

private func run(_ command: String = "ls", stdin: String? = nil, env: [String: String] = [:], parse: Bool = false) -> RoutineStep.Action {
    .run(command: command, cwd: nil, env: env.mapValues(StepTemplate.init), stdin: stdin.map(StepTemplate.init), parseJSON: parse)
}

private func runner(_ steps: [RoutineStep], _ host: ScriptedHost, now: Date = epoch, deadline: Date = epoch.addingTimeInterval(600), tokens: Int = 50_000) -> StepRunner {
    StepRunner(steps: steps, host: host, now: { now }, deadline: deadline, tokens: tokens)
}

private func fresh() -> StepOutputs { StepOutputs(slot: epoch) }

struct StepRunnerTests {
    @Test func stepsRunInOrderAndAReferenceReachesAShellOnlyAsStdinAndEnvironment() async throws {
        let host = ScriptedHost()
        host.state.withLock { $0.shells["a"] = StepOutput(text: "x'; rm -rf ~", ok: true, exit: 0) }
        let result = await runner([step("a", run("echo")), step("b", run("wc", stdin: "${a.text}", env: ["WHO": "$a.text"]))], host).run(outputs: fresh())
        #expect(result.end == .done)
        #expect(host.state.withLock { $0.stdin["b"] } == "x'; rm -rf ~")
        #expect(host.state.withLock { $0.env["b"] } == ["WHO": "x'; rm -rf ~"])
        #expect(host.state.withLock { $0.saved } == [1, 2])
    }

    @Test func aFailedStepStopsTheRunUnlessItContinuesOnError() async throws {
        let host = ScriptedHost()
        host.state.withLock { $0.shells["a"] = StepOutput(text: "boom", ok: false, exit: 3) }
        let stopped = await runner([step("a", run()), step("b", run())], host).run(outputs: fresh())
        #expect(stopped.end == .failed(step: "a", why: "exit 3: boom") && stopped.outputs.steps["b"] == nil)
        let kept = await runner([step("a", run(), keepGoing: true), step("b", run())], host).run(outputs: fresh())
        #expect(kept.end == .done && kept.outputs.steps["b"]?.ok == true)
    }

    @Test func aFalseConditionSkipsTheStepAndALaterStepSeesItAsNotRun() async throws {
        let host = ScriptedHost()
        host.state.withLock { $0.shells["a"] = StepOutput(text: "", ok: true, exit: 0) }
        let result = await runner([step("a", run()), step("b", run(), when: "$a.text")], host).run(outputs: fresh())
        #expect(result.outputs.steps["b"]?.skipped == true && host.state.withLock { $0.stdin.keys.contains("b") } == false)
    }

    @Test func theSilentTokenEndsTheRunAtOnceWithoutTheRemainingSteps() async throws {
        let host = ScriptedHost()
        host.state.withLock { $0.shells["a"] = StepOutput(text: " ROUTINE_OK\n", ok: true, exit: 0) }
        let result = await runner([step("a", run()), step("b", run())], host).run(outputs: fresh())
        #expect(result.end == .silent && result.outputs.steps["b"] == nil)
    }

    @Test func eachOutputIsCutKeepingItsHeadAndEndAndAllTogetherAreCapped() async throws {
        let host = ScriptedHost()
        host.state.withLock { $0.shells["a"] = StepOutput(text: String(repeating: "h", count: 1_000) + String(repeating: "t", count: 9_000), ok: true, exit: 0) }
        let result = await runner([step("a", run(), maxOutput: 1_000)], host).run(outputs: fresh())
        let text = try #require(result.outputs.steps["a"]).text
        #expect(result.outputs.steps["a"]?.truncated == true && text.hasPrefix("hhhh") && text.hasSuffix("tttt") && text.contains("characters omitted") && text.count < 1_200)
        let big = (0..<6).map { step("s\($0)", run(), maxOutput: 65_536) }
        for item in big { host.state.withLock { $0.shells[item.id] = StepOutput(text: String(repeating: "z", count: 60_000), ok: true, exit: 0) } }
        let over = await runner(big, host).run(outputs: fresh())
        guard case .failed(_, let why) = over.end else { Issue.record("expected failure"); return }
        #expect(why.contains("larger than"))
    }

    @Test func theTimeLimitEndsTheStepPhaseBeforeTheNextStep() async throws {
        let host = ScriptedHost()
        let result = await runner([step("a", run())], host, now: epoch.addingTimeInterval(601)).run(outputs: fresh())
        #expect(result.end == .failed(step: "a", why: "The time limit for this routine's steps ran out."))
    }

    @Test func aToolStepGetsItsArgumentsResolvedAndAnExcludedToolNeverRuns() async throws {
        let host = ScriptedHost()
        host.state.withLock { $0.shells["a"] = StepOutput(text: "{\"n\": 7}", json: .object(["n": .number(7)]), ok: true, exit: 0); $0.toolReplies["files"] = "{\"saved\": true}" }
        let call = RoutineStep.Action.tool(name: "files", args: .object(["n": .string("$a.json.n"), "label": .string("count ${a.json.n}")]))
        let result = await runner([step("a", run()), step("t", call)], host).run(outputs: fresh())
        let sent = try #require(host.state.withLock { $0.toolCalls.first })
        #expect(sent.0 == "files" && sent.1.contains("\"n\"") && !sent.1.contains("$a") && sent.1.contains("count 7") && result.outputs.steps["t"]?.json?["saved"] == .bool(true))
        for name in ["shell", "schedule", "settings", "task"] {
            let refused = await runner([step("x", .tool(name: name, args: .object([:])))], host).run(outputs: fresh())
            #expect(refused.end == .failed(step: "x", why: "The \(name) tool cannot be used in a step."))
        }
        #expect(host.state.withLock { $0.toolCalls.count } == 1)
    }

    @Test func anLLMStepWithASchemaRepairsOnceThenFailsAndCountsItsTokens() async throws {
        let schema = JSONValue.object(["type": .string("object"), "required": .array([.string("total")]), "properties": .object(["total": .object(["type": .string("number")])])])
        let action = RoutineStep.Action.llm(prompt: "Total it", input: .string("$a.text"), schema: schema, maxTokens: 500)
        let host = ScriptedHost()
        host.state.withLock { $0.shells["a"] = StepOutput(text: "1,2", ok: true, exit: 0); $0.llmReplies = ["not json", "```json\n{\"total\": 3}\n```"] }
        let fixed = await runner([step("a", run()), step("m", action)], host).run(outputs: fresh())
        #expect(fixed.end == .done && fixed.outputs.steps["m"]?.json?["total"] == .number(3) && fixed.tokens > 0)
        let prompts = host.state.withLock { $0.prompts }
        #expect(prompts.count == 2 && prompts[0].hasSuffix("|1,2") && prompts[1].contains("did not fit the schema"))
        host.state.withLock { $0.llmReplies = ["{}", "{}"] }
        let failed = await runner([step("a", run()), step("m", action)], host).run(outputs: fresh())
        guard case .failed(let name, let why) = failed.end else { Issue.record("expected failure"); return }
        #expect(name == "m" && why.contains("total is missing"))
    }

    @Test func anLLMStepFailsPlainlyWithNoModelAndWhenTheTokenLimitIsSpent() async throws {
        let host = ScriptedHost(hasModel: false)
        let action = RoutineStep.Action.llm(prompt: "Hi", input: nil, schema: nil, maxTokens: 100)
        let none = await runner([step("m", action)], host).run(outputs: fresh())
        #expect(none.end == .failed(step: "m", why: "No model is ready for this step."))
        let spent = await runner([step("m", action)], ScriptedHost(), tokens: 0).run(outputs: fresh())
        guard case .failed(_, let why) = spent.end else { Issue.record("expected failure"); return }
        #expect(why.contains("limit of"))
    }

    @Test func anApprovalParksWithATokenAsksOnceAndDeclineStopsUnlessTold() async throws {
        let host = ScriptedHost()
        let ask = RoutineStep.Action.approval(message: StepTemplate("Save ${a.text}?"), preview: StepTemplate("$a.text"), declineStops: true)
        host.state.withLock { $0.shells["a"] = StepOutput(text: "report", ok: true, exit: 0); $0.answer = .declined }
        let declined = await runner([step("a", run()), step("ok", ask), step("b", run())], host).run(outputs: fresh())
        #expect(declined.end == .declined(step: "ok") && declined.outputs.steps["b"] == nil && declined.outputs.steps["ok"]?.approved == false)
        let parked = try #require(host.state.withLock { $0.parked.first })
        let card = try #require(host.state.withLock { $0.asked.first })
        #expect(parked.step == "ok" && parked.token.hasPrefix("rs_") && parked.token.count == 11 && card.message == "Save report?" && card.preview == "report" && card.token == parked.token)
        let go = RoutineStep.Action.approval(message: StepTemplate("Go?"), preview: nil, declineStops: false)
        let carried = await runner([step("ok", go), step("b", run(), when: "!$ok.approved")], host).run(outputs: fresh())
        #expect(carried.end == .done && carried.outputs.steps["b"]?.skipped == false)
    }

    @Test func aRestartResumesFromTheSavedStepWithTheSameTokenAndSavedOutputs() async throws {
        let host = ScriptedHost()
        let ask = RoutineStep.Action.approval(message: StepTemplate("Go?"), preview: nil, declineStops: true)
        var saved = fresh()
        saved.steps["a"] = StepOutput(text: "from before", ok: true, exit: 0)
        let result = await runner([step("a", run()), step("ok", ask), step("c", run(stdin: "${a.text}"))], host).run(from: 1, outputs: saved, resume: ("rs_abcd1234", .seconds(90)))
        #expect(result.end == .done && host.state.withLock { $0.parked.first?.token } == "rs_abcd1234" && host.state.withLock { $0.stdin["c"] } == "from before")
        #expect(host.state.withLock { $0.stdin.keys.contains("a") } == false)
    }

    @Test func anApprovalNobodyAnswersEndsTheRunAsDeclinedWithTheNoAnswerNote() async throws {
        let host = ScriptedHost()
        host.state.withLock { $0.answer = .noAnswer }
        let ask = RoutineStep.Action.approval(message: StepTemplate("Go?"), preview: nil, declineStops: true)
        let result = await runner([step("ok", ask)], host).run(outputs: fresh())
        #expect(result.end == .declined(step: "ok") && result.outputs.steps["ok"]?.text == "No answer came.")
    }

    @Test func theRunSummaryIsTheReportedStepElseTheLastRanNonApprovalStep() async throws {
        let host = ScriptedHost()
        for id in ["a", "b"] { host.state.withLock { $0.shells[id] = StepOutput(text: "out-\(id)", ok: true, exit: 0) } }
        let steps = [step("a", run(), reports: true), step("b", run())]
        let reported = await runner(steps, host).run(outputs: fresh())
        #expect(reported.summary(of: steps) == "out-a")
        let last = await runner([step("a", run()), step("b", run())], host).run(outputs: fresh())
        #expect(last.summary(of: [step("a", run()), step("b", run())]) == "out-b")
    }

    @Test func eventsShowTheCommandAsWrittenAndNeverTheDataPassedToIt() async throws {
        let host = ScriptedHost()
        _ = await runner([step("a", run("wc -c", stdin: "secret-token-value"))], host).run(outputs: fresh())
        let shown = host.state.withLock { $0.events.compactMap { event -> String? in if case .toolStarted(_, _, _, let argument) = event { argument } else { nil } } }
        #expect(shown == ["wc -c"])
    }

    @Test func schemaChecksCoverTypesRangesEnumsAndNesting() {
        let schema = JSONValue.object(["type": .string("object"), "properties": .object([
            "level": .object(["enum": .array([.string("low"), .string("high")])]),
            "n": .object(["type": .string("integer"), "minimum": .number(1), "maximum": .number(5)]),
            "items": .object(["type": .string("array"), "items": .object(["type": .string("string"), "maxLength": .number(3)])])])])
        func check(_ text: String) -> String? { StepSchema.check(StepRunner.json(in: text)!, against: schema) }
        #expect(check("{\"level\": \"low\", \"n\": 3, \"items\": [\"ab\"]}") == nil)
        #expect(check("{\"level\": \"mid\"}")?.contains("allowed") == true)
        #expect(check("{\"n\": 2.5}")?.contains("whole") == true && check("{\"n\": 9}")?.contains("above") == true)
        #expect(check("{\"items\": [\"abcd\"]}")?.contains("items[0]") == true)
        #expect(StepRunner.json(in: "not json") == nil)
    }
}
