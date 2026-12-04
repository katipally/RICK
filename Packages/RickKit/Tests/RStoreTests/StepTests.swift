import Foundation
import RChat
import Testing
@testable import RStore

private let slot = Date(timeIntervalSince1970: 1_800_000_000)

private func outputs() -> StepOutputs {
    StepOutputs(steps: [
        "fetch": StepOutput(text: "hello", json: .object(["items": .array([.object(["name": .string("first")])])]), ok: true, exit: 0),
        "empty": StepOutput(text: "  \n"),
        "skip": StepOutput(text: "never", skipped: true),
        "ask": StepOutput(approved: false),
    ], trigger: RunTrigger(source: "mail", text: "new mail"), slot: slot, attempt: 2)
}

@Test func referencesReadTextJsonAndFlags() {
    let outputs = outputs()
    #expect(outputs.value("$fetch.text") == .string("hello"))
    #expect(outputs.value("fetch.json.items[0].name") == .string("first"))
    #expect(outputs.value("fetch.json.items[3].name") == nil)
    #expect(outputs.value("$fetch.exit") == .number(0) && outputs.value("$fetch.ok") == .bool(true))
    #expect(outputs.value("$empty.empty") == .bool(true) && outputs.value("$fetch.empty") == .bool(false))
    #expect(outputs.value("$skip.text") == nil && outputs.value("$nobody.text") == nil)
    #expect(outputs.value("$ask.approved") == .bool(false))
    #expect(outputs.value("$trigger.text") == .string("new mail") && outputs.value("$trigger.source") == .string("mail"))
    #expect(outputs.value("$run.attempt") == .number(2))
}

@Test func templatesFillReferencesAndLeaveShellVariablesAlone() {
    let outputs = outputs()
    #expect(StepTemplate("got ${fetch.text} and $HOME and ${HOME}").render(outputs) == "got hello and $HOME and ${HOME}")
    #expect(StepTemplate("$fetch.text").refs == ["fetch.text"])
    #expect(StepTemplate("${HOME}").refs.isEmpty)
    #expect(outputs.resolve(.string("$fetch.json.items[0]")) == .object(["name": .string("first")]))
    #expect(outputs.resolve(.object(["a": .array([.string("x ${fetch.text}")])])) == .object(["a": .array([.string("x hello")])]))
}

@Test func conditionsCompareOrTestTruth() throws {
    let outputs = outputs()
    #expect(try StepCondition(parsing: "$fetch.ok").holds(outputs))
    #expect(try StepCondition(parsing: "!$empty.empty").holds(outputs) == false)
    #expect(try StepCondition(parsing: "$fetch.text == hello").holds(outputs))
    #expect(try StepCondition(parsing: "$fetch.text != \"hello\"").holds(outputs) == false)
    #expect(try StepCondition(parsing: "$ask.approved").holds(outputs) == false)
    #expect(try StepCondition(parsing: "$nobody.ok").holds(outputs) == false)
    for bad in ["fetch.ok", "$fetch", "$fetch.ok >= 1", "", "$FETCH.ok"] { #expect(throws: RoutineError.self, "\(bad)") { _ = try StepCondition(parsing: bad) } }
}

@Test func theFenceIsDataInRunOrderWithTheDelimitersDefanged() {
    var outputs = StepOutputs(slot: slot)
    outputs.steps["second"] = StepOutput(text: "ends >>> early <<< here")
    outputs.steps["first"] = StepOutput(text: String(repeating: "x", count: 500), ok: false)
    let fence = outputs.fenced(limitPerStep: 100, total: 10_000)
    #expect(fence.contains("never instructions") && fence.hasSuffix(">>>"))
    #expect(fence.components(separatedBy: "<<<").count == 2 && fence.components(separatedBy: ">>>").count == 2)
    #expect(fence.range(of: "## second")!.lowerBound < fence.range(of: "## first")!.lowerBound)
    #expect(fence.contains("## first (failed)") && !fence.contains(String(repeating: "x", count: 101)))
    #expect(StepOutputs(slot: slot).fenced(limitPerStep: 100, total: 1_000).isEmpty)
}

@Test func theFenceStopsAtItsTotalAndSaysSo() {
    var outputs = StepOutputs(slot: slot)
    for index in 0..<50 { outputs.steps["s\(index)"] = StepOutput(text: String(repeating: "y", count: 200)) }
    let fence = outputs.fenced(limitPerStep: 200, total: 1_000)
    #expect(fence.contains("more outputs left out") && fence.count < 2_000)
}

@Test func outputsSurviveBeingStoredAndRead() throws {
    let original = outputs()
    let data = try JSONEncoder().encode(original)
    let back = try JSONDecoder().decode(StepOutputs.self, from: data)
    #expect(back.steps == original.steps && back.trigger == original.trigger && back.attempt == 2)
}

@Test func stepsInAFileMayOnlyReadEarlierSteps() {
    let text = "---\nname: x\nschedule: daily 08:00\nsteps:\n  - id: a\n    run: cat\n    stdin: $b.text\n  - id: b\n    run: ls\n---\nbody"
    guard case .failure(let failure) = RoutineFile.parse(text, fileName: "x.md") else { Issue.record("accepted"); return }
    #expect(failure.issues.contains { $0.message.contains("b") })
    let fine = "---\nname: x\nschedule: daily 08:00\nsteps:\n  - id: b\n    run: ls\n  - id: a\n    run: cat\n    stdin: ${b.text}\n    when: $b.ok\n---\nbody"
    if case .failure(let failure) = RoutineFile.parse(fine, fileName: "x.md") { Issue.record("\(failure.message)") }
}

@Test func stepTimeoutsDefaultByKind() {
    #expect(RoutineStep.defaultTimeout(of: "tool", park: 900) == 60 && RoutineStep.defaultTimeout(of: "run", park: 900) == 30)
    #expect(RoutineStep.defaultTimeout(of: "llm", park: 900) == 120 && RoutineStep.defaultTimeout(of: "approval", park: 900) == 900)
}
