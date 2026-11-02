import Foundation
import os
import RChat
import RHome
import RStore
import Testing
@testable import RCLI
@testable import REngine

final class Capture: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (out: "", err: "", input: [String]()))
    var out: String { state.withLock { $0.out } }
    var err: String { state.withLock { $0.err } }
    init(input: [String] = []) { state.withLock { $0.input = input } }
    func write(out text: String) { state.withLock { $0.out += text } }
    func write(err text: String) { state.withLock { $0.err += text } }
    func next() -> String? { state.withLock { $0.input.isEmpty ? nil : $0.input.removeFirst() } }
}

@MainActor private func environment(_ rig: Rig, input: [String] = [], interactive: Bool = false, width: Int? = nil, socket: String? = nil, launch: @escaping @Sendable () async -> Bool = { false }) -> (CLIEnvironment, Capture, AsyncStream<Void>.Continuation) {
    let capture = Capture(input: input)
    let (interrupts, signal) = AsyncStream<Void>.makeStream()
    var env = CLIEnvironment(home: rig.home, out: { capture.write(out: $0) }, err: { capture.write(err: $0) }, readLine: {
        while !Task.isCancelled { if let line = capture.next() { return line }; if !interactive { return nil }; try? await Task.sleep(for: .milliseconds(10)) }
        return nil
    }, interactive: interactive, width: width, color: false, surface: "cli:test", launchApp: launch, appRunning: { true }, interrupts: interrupts, socketPath: socket ?? rig.path)
    env.launchWait = .seconds(2)
    return (env, capture, signal)
}

@MainActor private func rick(_ rig: Rig, _ args: [String], input: [String] = [], interactive: Bool = false, width: Int? = nil) async -> (Int32, Capture) {
    let (env, capture, _) = environment(rig, input: input, interactive: interactive, width: width)
    return (await RickCLI.main(args, env: env), capture)
}

@Test @MainActor func runStreamsTheAnswerToStdoutAndStepsToStderrAndExitsZero() async throws {
    let rig = try Rig()
    rig.script("hello", { _, _, c in
        c.yield(.toolStep(.started(id: "1", name: "files", argument: "search report.pdf")))
        c.yield(.toolStep(.finished(id: "1", status: .done, result: "1 match", duration: 0.01)))
        c.yield(.textSnapshot("Found it.")); c.yield(.stop(.endTurn))
    })
    let (code, io) = await rick(rig, ["run", "hello", "world"])
    #expect(code == 0 && io.out == "Found it.\n")
    #expect(io.err.contains("origin=cli:test") && io.err.contains("> files search report.pdf"))
    await rig.stop()
}

@Test @MainActor func jsonModePrintsOneObjectAndStreamJsonPrintsEveryEnvelope() async throws {
    let rig = try Rig()
    rig.script("hello", say("Hi"))
    let (code, io) = await rick(rig, ["run", "hello", "--json"])
    let object = try JSONSerialization.jsonObject(with: Data(io.out.utf8)) as! [String: Any]
    #expect(code == 0 && object["status"] as? String == "completed" && object["result"] as? String == "Hi" && object["exit"] as? Int == 0 && io.err.isEmpty)
    let (_, stream) = await rick(rig, ["run", "hello", "--stream-json"])
    let events = try stream.out.split(separator: "\n").map { try EventEnvelope.decoder.decode(EventEnvelope.self, from: Data($0.utf8)) }
    #expect(events.first.map { if case .taskCreated = $0.event { true } else { false } } == true)
    #expect(events.contains { if case .turnEnded = $0.event { true } else { false } } && !stream.out.contains("Hi\n"))
    await rig.stop()
}

@Test @MainActor func piedPromptsAndHugeAnswersSurviveIntact() async throws {
    let rig = try Rig()
    let big = String(repeating: "word ", count: 60_000)
    rig.script("line one", say(big))
    let (code, io) = await rick(rig, ["run", "-"], input: ["line one", "line two"])
    #expect(code == 0 && io.out == big + "\n")
    #expect(rig.book.prompts == ["line one\nline two"])
    await rig.stop()
}

@Test @MainActor func noWaitExitsFiveAndAnotherClientCanStillAnswer() async throws {
    let rig = try Rig()
    rig.script("move", moveFile)
    let (code, io) = await rick(rig, ["run", "move report.pdf", "--no-wait"])
    #expect(code == 5 && io.err.contains("exit 5"))
    let pending = await rig.approver.pending
    #expect(pending.count == 1)
    let (_, listing) = await rick(rig, ["approvals"])
    #expect(listing.out.contains(pending[0].id) && listing.out.contains("externalEffect"))
    let (allowed, said) = await rick(rig, ["approve", pending[0].id, "--allow"])
    #expect(allowed == 0 && said.out.contains("allowed"))
    let (stale, why) = await rick(rig, ["approve", pending[0].id, "--deny"])
    #expect(stale == 1 && why.err.contains("stale"))
    #expect(await waitUntil { (try? await rig.store.recent(limit: 5, excluding: nil))?.first?.status == .completed })
    await rig.stop()
}

@Test @MainActor func aTerminalApprovalAnswersFromTheCLIAndNoAnswersDeny() async throws {
    let rig = try Rig()
    rig.script("move", moveFile)
    let (yes, allowed) = await rick(rig, ["run", "move report.pdf"], input: ["y"], interactive: true)
    #expect(yes == 0 && allowed.err.contains("Allow? [y/n]") && allowed.err.contains("answered from cli:test") && allowed.out == "Moved report.pdf to Archive.\n")
    let (no, denied) = await rick(rig, ["run", "move report.pdf"], input: ["n"], interactive: true)
    #expect(no == 4 && denied.err.contains("answered from cli:test"))
    await rig.stop()
}

@Test @MainActor func anApprovalAnsweredElsewhereFirstReleasesTheWaitingPrompt() async throws {
    let rig = try Rig()
    rig.script("move", moveFile)
    let (env, io, _) = environment(rig, interactive: true)
    let waiting = Task { await RickCLI.main(["run", "move report.pdf"], env: env) }
    #expect(await waitUntil { await rig.approver.pending.count == 1 })
    let id = await rig.approver.pending[0].id
    await rig.approver.answer(id, .allowOnce, by: .notch)
    let code = await waiting.value
    #expect(code == 0 && io.err.contains("answered from notch"))
    await rig.stop()
}

@Test @MainActor func unattendedDeniesInsteadOfAsking() async throws {
    let rig = try Rig()
    rig.script("move", moveFile)
    let (code, io) = await rick(rig, ["run", "move report.pdf", "--unattended"])
    #expect(code == 4 && io.err.contains("answered from policy"))
    await rig.stop()
}

@Test @MainActor func ctrlCStopsTheTaskCleanlyAndExits130() async throws {
    let rig = try Rig()
    rig.script("hang", partialThenHang)
    let (env, io, signal) = environment(rig)
    let running = Task { await RickCLI.main(["run", "hang"], env: env) }
    #expect(await waitUntil { io.out.contains("partial") })
    signal.yield()
    let code = await running.value
    #expect(code == 130)
    let record = try await rig.store.recent(limit: 1, excluding: nil).first
    let live = await rig.engine.info().running
    #expect(record?.status == .cancelled && live == 0)
    await rig.stop()
}

@Test @MainActor func aRealSigintReachesTheSameStopPath() async throws {
    let rig = try Rig()
    rig.script("hang", partialThenHang)
    let (base, io, _) = environment(rig)
    var env = base
    env.interrupts = CLIEnvironment.live().interrupts
    let running = Task { await RickCLI.main(["run", "hang"], env: env) }
    #expect(await waitUntil { io.out.contains("partial") })
    kill(getpid(), SIGINT)
    #expect(await running.value == 130)
    await rig.stop()
}

@Test @MainActor func resumeContinuesAStoppedTaskAndSinceSkipsWhatWasSeen() async throws {
    let rig = try Rig()
    let record = try await rig.store.create(TaskRecord(origin: "cli:t", goal: "Tidy Downloads", status: .failed, outcome: .interrupted), events: [.taskCreated(goal: "Tidy Downloads", origin: "cli:t")])
    rig.script("Tidy", say("Tidied."))
    let (code, io) = await rick(rig, ["resume", "--last"])
    #expect(code == 0 && io.out == "Tidied.\n")
    let (_, replay) = await rick(rig, ["resume", record.id, "--since", "0"])
    #expect(replay.err.contains("already completed"))
    await rig.stop()
}

@Test @MainActor func chatCarriesEarlierTurnsIntoTheNextOne() async throws {
    let rig = try Rig()
    rig.script("first", say("one"))
    rig.script("second", { job, _, c in c.yield(.textSnapshot("history \(job.history.count)")); c.yield(.stop(.endTurn)) })
    let (code, io) = await rick(rig, ["chat"], input: ["first", "", "second", "/exit"])
    #expect(code == 0 && io.out == "one\nhistory 2\n")
    await rig.stop()
}

@Test @MainActor func engineDownExitsThreeAndLaunchingTheAppBringsItUp() async throws {
    let rig = try Rig(start: false)
    let (env, io, _) = environment(rig)
    #expect(await RickCLI.main(["run", "hello", "--no-launch"], env: env) == 3 && io.err.contains("rick app start"))
    let (unlaunchable, quiet, _) = environment(rig)
    #expect(await RickCLI.main(["run", "hello"], env: unlaunchable) == 3 && quiet.err.contains("Could not launch"))
    rig.script("hello", say("up"))
    let server = rig.server
    let (launching, spoken, _) = environment(rig, launch: { try? server.start(); return true })
    #expect(await RickCLI.main(["run", "hello"], env: launching) == 0 && spoken.err.contains("launching Rick.app") && spoken.out == "up\n")
    await rig.stop()
}

@Test @MainActor func aRefusedClientIsToldWhyAndExitsThree() async throws {
    let rig = try Rig(policy: .denyAll)
    let (code, io) = await rick(rig, ["run", "hello"])
    #expect(code == 3 && io.err.contains("refused"))
    await rig.stop()
}

@Test @MainActor func anUnavailableModelExitsEight() async throws {
    let rig = try Rig(unavailable: true)
    let (code, io) = await rick(rig, ["run", "hello"])
    #expect(code == 8 && io.err.contains("Model unavailable"))
    await rig.stop()
}

@Test @MainActor func thereIsNoBypassFlagAndUnbuiltCommandsSayTheyAreNotAvailable() async throws {
    let rig = try Rig()
    for flag in ["--yolo", "--bypass-permissions", "--dangerously-skip-permissions", "--allow-all", "--allow"] where flag != "--allow" {
        let (code, io) = await rick(rig, ["run", "hello", flag])
        #expect(code == 2 && io.err.contains("Unknown option"))
    }
    for command in ["routines", "waits", "stay-awake", "pair", "agents", "mcp"] {
        let (code, io) = await rick(rig, [command])
        #expect(code == 2 && io.err.contains("not available yet"))
    }
    let (code, io) = await rick(rig, ["frobnicate"])
    #expect(code == 2 && io.err.contains("Unknown command"))
    #expect(rig.book.prompts.isEmpty)
    await rig.stop()
}

@Test @MainActor func sessionsAdaptToTheTerminalWidthAndPipedOutputIsNeverCut() async throws {
    let rig = try Rig()
    rig.script("a very long goal", say("ok"))
    let goal = "a very long goal " + String(repeating: "that keeps going ", count: 12).trimmingCharacters(in: .whitespaces)
    _ = await rick(rig, ["run", goal])
    let (_, narrow) = await rick(rig, ["sessions"], width: 50)
    let (_, piped) = await rick(rig, ["sessions"])
    #expect(narrow.out.split(separator: "\n").allSatisfy { $0.count <= 50 } && narrow.out.contains("…"))
    #expect(piped.out.contains(goal) && !piped.out.contains("…"))
    let (_, json) = await rick(rig, ["sessions", "--json"])
    #expect(try JSONSerialization.jsonObject(with: Data(json.out.utf8)) is [Any])
    await rig.stop()
}

@Test @MainActor func toolsListAndCallGoThroughTheEngine() async throws {
    let rig = try Rig()
    let (_, list) = await rick(rig, ["tools"])
    #expect(list.out.contains("echo"))
    let (code, called) = await rick(rig, ["tools", "call", "echo", #"{"text":"hi"}"#])
    #expect(code == 0 && called.out == "echo: hi\n")
    let (missing, _) = await rick(rig, ["tools", "call", "nope"])
    #expect(missing == 1)
    await rig.stop()
}

@Test @MainActor func logsShowTheLastLinesAndHandleAMissingFile() async throws {
    let rig = try Rig(start: false)
    let (none, quiet) = await rick(rig, ["logs"])
    #expect(none == 0 && quiet.out.contains("No log yet"))
    try FileManager.default.createDirectory(at: rig.home.logs, withIntermediateDirectories: true)
    try (1...1000).map { "line \($0)" }.joined(separator: "\n").write(to: rig.home.logFile, atomically: true, encoding: .utf8)
    let (_, tail) = await rick(rig, ["logs", "-n", "3"])
    #expect(tail.out.contains("line 1000") && tail.out.contains("line 998") && !tail.out.contains("line 997"))
    await rig.stop()
}

@Test @MainActor func doctorReportsAnEngineThatIsDownWithExitThree() async throws {
    let rig = try Rig(start: false)
    let (code, io) = await rick(rig, ["doctor"])
    #expect(code == 3 && io.out.contains("FAIL") && io.out.contains("engine"))
    let engine = try Rig()
    let (ok, report) = await rick(engine, ["doctor", "--json"])
    #expect(ok == 0 && report.out.contains("\"name\":\"engine\""))
    await rig.stop(); await engine.stop()
}
