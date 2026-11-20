import Foundation
import os
import RChat
import RHome
import RMCP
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
    env.armingDelay = .milliseconds(20)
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
    let pending = rig.approver.pending
    #expect(pending.count == 1)
    let (_, listing) = await rick(rig, ["approvals"])
    #expect(listing.out.contains(pending[0].id) && listing.out.contains("externalEffect") && listing.out.contains("  Move report.pdf to Archive/"))
    let (allowed, said) = await rick(rig, ["approve", pending[0].id, "--allow"], input: ["y"], interactive: true)
    #expect(allowed == 0 && said.out.contains("allowed") && said.err.contains("Move report.pdf to Archive/"))
    let (stale, why) = await rick(rig, ["approve", pending[0].id, "--deny"])
    #expect(stale == 1 && why.err.contains("stale"))
    #expect(await waitUntil { (try? await rig.store.recent(limit: 5, excluding: nil))?.first?.status == .completed })
    await rig.stop()
}

@Test @MainActor func steerAddsAMessageToARunningTaskNeverLaunchesTheAppAndSaysWhyWhenItCannot() async throws {
    let rig = try Rig()
    rig.script("steer", applySteer)
    guard case .task(let record) = try await rig.engine.perform(.run(goal: "steer me", options: RunOptions(surface: "cli:test"))) else { Issue.record("no task"); return }
    #expect(await waitUntil { (try? await rig.store.events(of: record.id, limit: 50).events)?.contains { if case .toolStarted = $0.event { true } else { false } } == true })
    let (blank, _) = await rick(rig, ["steer", record.id, "  "])
    #expect(blank == 2)
    let (code, io) = await rick(rig, ["steer", record.id, "use", "the", "other", "folder"])
    #expect(code == 0 && io.out == "steered \(record.id)\n")
    #expect(await waitUntil { (try? await rig.store.task(record.id))?.status == .completed })
    let steered = try await rig.store.events(of: record.id, limit: 100).events.compactMap { if case .steered(let text) = $0.event { text } else { nil } }
    #expect(steered == ["use the other folder"])
    let (gone, why) = await rick(rig, ["steer", record.id, "again"])
    #expect(gone == 1 && why.err.contains("is not running"))
    let (usage, hint) = await rick(rig, ["steer", record.id])
    #expect(usage == 2 && hint.err.contains("Usage: rick steer ID"))
    let (env, capture, _) = environment(rig, socket: rig.path + ".none", launch: { true })
    #expect(await RickCLI.main(["steer", record.id, "hello"], env: env) == 3)
    #expect(!capture.err.contains("launching") && capture.err.contains("Start Rick with: rick app start"))
    #expect(helpText.contains("rick steer ID"))
    await rig.stop()
}

private let shellAsk: Script = { job, approver, c in
    _ = try? await approver.authorize(ApprovalRequest(tool: "shell", action: "run", summary: "Run in /tmp:\nrm -rf build\nmake deploy-prod", risk: .system, taskID: job.taskID, caller: "cli"))
    c.yield(.textSnapshot("done")); c.yield(.stop(.endTurn))
}

@Test @MainActor func anApprovalCardIsPrintedInFullAndWrappedToTheTerminalNeverCut() async throws {
    let rig = try Rig()
    rig.script("shell", shellAsk)
    let (code, io) = await rick(rig, ["run", "shell it", "--no-wait"])
    #expect(code == 5 && io.err.contains("rm -rf build\nmake deploy-prod"))
    await rig.stop()
    let narrow = try Rig()
    narrow.script("shell", shellAsk)
    let (_, wrapped) = await rick(narrow, ["run", "shell it"], input: ["n"], interactive: true, width: 12)
    #expect(wrapped.err.contains("rm -rf build\nmake\ndeploy-prod"))
    #expect(Layout.wrap("aaaaaaaaaaaaaaaaaaaa", width: 8).split(separator: "\n").map(String.init) == ["aaaaaaaa", "aaaaaaaa", "aaaa"])
    #expect(Layout.wrap("one two three four", width: 9) == "one two\nthree\nfour")
    #expect(Layout.wrap("anything at all", width: nil) == "anything at all")
    await narrow.stop()
}

@Test @MainActor func aTerminalApprovalAnswersFromTheCLIAndNoAnswersDeny() async throws {
    let rig = try Rig()
    rig.script("move", moveFile)
    let (yes, allowed) = await rick(rig, ["run", "move report.pdf"], input: ["y"], interactive: true)
    #expect(yes == 0 && allowed.err.contains("Allow? [y/n]") && allowed.err.contains("answered from cli:") && allowed.out == "Moved report.pdf to Archive.\n")
    let (no, denied) = await rick(rig, ["run", "move report.pdf"], input: ["n"], interactive: true)
    #expect(no == 4 && denied.err.contains("answered from cli:"))
    await rig.stop()
}

@Test @MainActor func anApprovalAnsweredElsewhereFirstReleasesTheWaitingPrompt() async throws {
    let rig = try Rig()
    rig.script("move", moveFile)
    let (env, io, _) = environment(rig, interactive: true)
    let waiting = Task { await RickCLI.main(["run", "move report.pdf"], env: env) }
    #expect(await waitUntil { await rig.approver.pending.count == 1 })
    let id = rig.approver.pending[0].id
    rig.approver.answer(id, .allowOnce, by: .notch)
    let code = await waiting.value
    #expect(code == 0 && io.err.contains("answered from notch"))
    await rig.stop()
}

@Test @MainActor func unattendedDeniesInsteadOfAsking() async throws {
    let rig = try Rig()
    rig.script("move", moveFile)
    let (code, io) = await rick(rig, ["run", "move report.pdf", "--unattended"])
    #expect(code == 5 && io.err.contains("answered from policy"))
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

@Test @MainActor func aChatLandsInASessionAsTheCommandLinesOwn() async throws {
    let rig = try Rig()
    rig.script("first", say("one"))
    rig.script("second", say("two"))
    _ = await rick(rig, ["chat"], input: ["first", "second", "/exit"])
    let sessions = try #require(rig.host.sessions)
    let chats = try await sessions.segments(includeAutomation: true).items
    #expect(chats.count == 1 && chats[0].source == "cli" && chats[0].messageCount == 4)
    let stored = await sessions.messages(inSegment: chats[0].id)
    #expect(stored.map(\.role) == [.user, .assistant, .user, .assistant] && stored.map { $0.reply.text } == ["first", "one", "second", "two"])
    let tasks = try await rig.store.recent(limit: 10, excluding: nil)
    #expect(tasks.count == 2 && tasks.allSatisfy { $0.conversation == chats[0].id })
    await rig.stop()
}

@Test @MainActor func runSessionContinuesAChatFromEitherPlaceAndAnUnknownOneIsRefused() async throws {
    let rig = try Rig()
    rig.script("first", say("one"))
    rig.script("again", { job, _, c in c.yield(.textSnapshot("history \(job.history.count)")); c.yield(.stop(.endTurn)) })
    let (_, started) = await rick(rig, ["run", "first", "--json"])
    let session = try #require((try JSONSerialization.jsonObject(with: Data(started.out.utf8)) as? [String: Any])?["session"] as? String)
    let (code, continued) = await rick(rig, ["run", "--session", session, "again"])
    #expect(code == 0 && continued.out == "history 2\n")
    let sessions = try #require(rig.host.sessions)
    #expect(await sessions.messages(inSegment: session).count == 4)
    let (missing, io) = await rick(rig, ["run", "--session", "nope", "again"])
    #expect(missing == 2 && io.err.contains("no longer exists"))
    await rig.stop()
}

@Test @MainActor func sessionsListAndShowTheNotchsChatsToo() async throws {
    let rig = try Rig()
    let sessions = try #require(rig.host.sessions)
    let id = try await sessions.startConversation(source: "notch")
    try await sessions.append(role: .user, content: [.text("plan my week")], status: .complete, to: id)
    try await sessions.append(role: .assistant, content: [.text("Monday first.")], status: .complete, to: id)
    let (_, listed) = await rick(rig, ["sessions"])
    #expect(listed.out.contains(id) && listed.out.contains("chat") && listed.out.contains("plan my week"))
    let (code, shown) = await rick(rig, ["sessions", "show", id])
    #expect(code == 0 && shown.out == "user: plan my week\n\nassistant: Monday first.\n")
    await rig.stop()
}

@Test @MainActor func showingAChatSkipsAStoppedReplyThatSaidNothing() async throws {
    let rig = try Rig()
    let sessions = try #require(rig.host.sessions)
    let id = try await sessions.startConversation(source: "notch")
    try await sessions.append(role: .user, content: [.text("plan my week")], status: .complete, to: id)
    try await sessions.append(role: .assistant, content: [], status: .aborted, to: id)
    let (code, shown) = await rick(rig, ["sessions", "show", id])
    #expect(code == 0 && shown.out == "user: plan my week\n")
    await rig.stop()
}

@Test @MainActor func showingAChatNamesAReplyStoppedAfterToolStepsThatSaidNothing() async throws {
    let rig = try Rig()
    let sessions = try #require(rig.host.sessions)
    let id = try await sessions.startConversation(source: "notch")
    try await sessions.append(role: .user, content: [.text("clean up")], status: .complete, to: id)
    try await sessions.append(role: .assistant, content: [.tool(ToolStep(name: "files", status: .done)), .tool(ToolStep(name: "shell", status: .cancelled, result: "Stopped"))], status: .aborted, to: id)
    try await sessions.append(role: .user, content: [.text("again")], status: .complete, to: id)
    try await sessions.append(role: .assistant, content: [.tool(ToolStep(name: "files", status: .cancelled, result: "Interrupted"))], status: .interrupted, to: id)
    try await sessions.append(role: .user, content: [.text("fine")], status: .complete, to: id)
    try await sessions.append(role: .assistant, content: [.tool(ToolStep(name: "files", status: .done))], status: .complete, to: id)
    let (code, shown) = await rick(rig, ["sessions", "show", id])
    #expect(code == 0 && shown.out == "user: clean up\n\nassistant: [stopped after 1 step]\n\nuser: again\n\nassistant: [interrupted]\n\nuser: fine\n")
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
    #expect(code == 3 && io.err.contains("refused") && io.err.contains("unsigned or ad-hoc") && io.err.contains("Sign Rick.app") && io.err.contains("signed build"))
    await rig.stop()
}

@Test @MainActor func anUnavailableModelExitsEight() async throws {
    let rig = try Rig(unavailable: true)
    let (code, io) = await rick(rig, ["run", "hello"])
    #expect(code == 8 && io.err.contains("Model unavailable"))
    await rig.stop()
}

@Test @MainActor func thereIsNoBypassFlagAndABareMCPCommandPrintsItsUsage() async throws {
    let rig = try Rig()
    for flag in ["--yolo", "--bypass-permissions", "--dangerously-skip-permissions", "--allow-all", "--allow"] where flag != "--allow" {
        let (code, io) = await rick(rig, ["run", "hello", flag])
        #expect(code == 2 && io.err.contains("Unknown option"))
    }
    for command in ["mcp"] {
        let (code, io) = await rick(rig, [command])
        #expect(code == 2 && io.err.contains("Usage: rick mcp"))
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
    let listed = try #require(JSONSerialization.jsonObject(with: Data(json.out.utf8)) as? [String: Any])
    #expect(listed["tasks"] is [Any] && listed["conversations"] is [Any])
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

private struct Offline: LocalizedError { var errorDescription: String? { "Model unavailable: only a sentence" } }

@Test @MainActor func budgetAndTimeoutExitsComeFromTheStopReasonNotTheReplyText() async throws {
    let rig = try Rig()
    let notice = "I stopped before finishing: this turn used its 30 minutes of working time."
    rig.script("tools", { _, _, c in c.yield(.textSnapshot("partial")); c.yield(.turnStats(rounds: 3, limit: .toolCalls)); c.yield(.stop(.endTurn)) })
    rig.script("clock", { _, _, c in c.yield(.textSnapshot("partial")); c.yield(.turnStats(rounds: 2, limit: .wallClock)); c.yield(.stop(.endTurn)) })
    rig.script("quote", { _, _, c in c.yield(.textSnapshot(notice)); c.yield(.turnStats(rounds: 1, limit: nil)); c.yield(.stop(.endTurn)) })
    for (prompt, exit, rounds) in [("tools", 6, 3), ("clock", 9, 2), ("quote", 0, 1)] {
        let (code, io) = await rick(rig, ["run", prompt, "--json"])
        let object = try JSONSerialization.jsonObject(with: Data(io.out.utf8)) as! [String: Any]
        #expect(code == Int32(exit) && object["exit"] as? Int == exit && object["rounds"] as? Int == rounds)
    }
    await rig.stop()
}

@Test @MainActor func aReplyEndingNeedsUserExitsTenWithItsQuestion() async throws {
    let rig = try Rig()
    rig.script("which", { _, _, c in c.yield(.textSnapshot("Which folder?")); c.yield(.outcome(.needsUser("Which folder?"))); c.yield(.stop(.endTurn)) })
    let (code, io) = await rick(rig, ["run", "which", "--json"])
    let object = try JSONSerialization.jsonObject(with: Data(io.out.utf8)) as! [String: Any]
    #expect(code == 10 && object["exit"] as? Int == 10 && object["outcome"] as? String == "needs_user" && object["outcome_detail"] as? String == "Which folder?")
    await rig.stop()
}

@Test @MainActor func runJSONReportsWhatTheTurnUsedWithTheCachedPartApart() async throws {
    let rig = try Rig()
    rig.script("cached", { _, _, c in c.yield(.textSnapshot("ok")); c.yield(.turnStats(rounds: 2, limit: nil, usage: TurnUsage(input: 12, cacheWrite: 300, cacheRead: 4_000, output: 90))); c.yield(.stop(.endTurn)) })
    rig.script("uncounted", { _, _, c in c.yield(.textSnapshot("ok")); c.yield(.turnStats(rounds: 1, limit: nil)); c.yield(.stop(.endTurn)) })
    let (_, io) = await rick(rig, ["run", "cached", "--json"])
    let usage = (try JSONSerialization.jsonObject(with: Data(io.out.utf8)) as! [String: Any])["usage"] as? [String: Int]
    #expect(usage == ["input": 12, "cache_write": 300, "cache_read": 4_000, "output": 90])
    let (_, bare) = await rick(rig, ["run", "uncounted", "--json"])
    #expect(((try JSONSerialization.jsonObject(with: Data(bare.out.utf8)) as! [String: Any])["usage"] as? [String: Int])?.values.allSatisfy { $0 == 0 } == true)
    await rig.stop()
}

@Test @MainActor func onlyAModelThatCouldNotStartExitsEightNotATextThatSaysSo() async throws {
    let rig = try Rig()
    rig.script("boom", { _, _, _ in throw Offline() })
    let (code, io) = await rick(rig, ["run", "boom"])
    #expect(code == 1 && io.err.contains("Model unavailable"))
    await rig.stop()
}

@Test @MainActor func aTypedModelFailureExitsEightAndRunJSONCarriesItsKindMessageAndAction() async throws {
    let rig = try Rig()
    let message = "gone-model-7 is not served by the provider."
    rig.script("gone", { _, _, _ in throw ChatError.modelDeclined(ModelFailure(.modelNotFound, message, actions: [.openSettings]).noted().message) })
    let (code, io) = await rick(rig, ["run", "gone", "--json"])
    let object = try JSONSerialization.jsonObject(with: Data(io.out.utf8)) as! [String: Any]
    #expect(code == 8 && object["exit"] as? Int == 8)
    #expect(object["error"] as? [String: String] == ["kind": "modelNotFound", "message": message, "action": "openSettings"])
    let (streamCode, stream) = await rick(rig, ["run", "gone", "--stream-json"])
    #expect(streamCode == 8 && stream.out.contains("\"modelFailure\""))
    await rig.stop()
}

@Test @MainActor func anUntypedFailureIsStillNamedInRunJSON() async throws {
    let rig = try Rig()
    rig.script("boom", { _, _, _ in throw Offline() })
    let (code, io) = await rick(rig, ["run", "boom", "--json"])
    let error = (try JSONSerialization.jsonObject(with: Data(io.out.utf8)) as! [String: Any])["error"] as? [String: String]
    #expect(code == 1 && error?["kind"] == "failed" && error?["message"]?.contains("only a sentence") == true)
    await rig.stop()
}

@Test func budgetFlagLaysLimitsOverTheDefaults() throws {
    let budget = try #require(try Args(["run", "go", "--budget", "turns=4,tools=7,tokens=900,time=5m"]).budget())
    #expect(budget.rounds == 4 && budget.toolCalls == 7 && budget.outputTokens == 900 && budget.wallClock == .seconds(300))
    #expect(try Args(["--budget=time=90s"]).budget()?.wallClock == .seconds(90))
    #expect(try Args(["--budget=time=2h"]).budget()?.wallClock == .seconds(7200))
    #expect(try Args(["--budget=time=45"]).budget()?.wallClock == .seconds(45))
    #expect(try Args(["--budget=tools=3"]).budget()?.rounds == TurnBudget.standard.rounds)
    #expect(try Args(["run"]).budget() == nil)
    for bad in ["turns=0", "turns=5m", "time=5x", "time=", "bogus=1", "tools", "tools=-1", "tools=99999999999999999999", "", ","] {
        #expect(throws: Args.Invalid.self, "\(bad)") { _ = try Args(["--budget", bad]).budget() }
    }
    #expect(throws: Args.Invalid.self) { _ = try Args(["--budget"]) }
}

@Test @MainActor func theBudgetFlagReachesTheTurnAndABadOneNeverConnects() async throws {
    let rig = try Rig()
    let seen = OSAllocatedUnfairLock<[TurnBudget?]>(initialState: [])
    rig.script("limit", { job, _, c in seen.withLock { $0.append(job.budget) }; c.yield(.textSnapshot("ok")); c.yield(.stop(.endTurn)) })
    let (code, _) = await rick(rig, ["run", "limit", "--budget", "tools=2,time=30s"])
    #expect(code == 0)
    _ = await rick(rig, ["run", "limit"])
    #expect(seen.withLock { $0 }.map { $0?.toolCalls } == [2, nil] && seen.withLock { $0 }.first??.wallClock == .seconds(30))
    let (bad, io) = await rick(rig, ["run", "limit", "--budget", "turns=0"])
    #expect(bad == 2 && io.err.contains("--budget") && seen.withLock { $0 }.count == 2)
    await rig.stop()
}

@Test @MainActor func chatStreamJsonPrintsEveryTurnsEventsAndNothingElseOnStdout() async throws {
    let rig = try Rig()
    rig.script("one", say("First."))
    rig.script("two", say("Second."))
    let (code, io) = await rick(rig, ["chat", "--stream-json"], input: ["one", "two"])
    let events = try io.out.split(separator: "\n").map { try EventEnvelope.decoder.decode(EventEnvelope.self, from: Data($0.utf8)) }
    #expect(code == 0 && Set(events.map(\.taskID)).count == 2 && events.filter { if case .turnEnded = $0.event { true } else { false } }.count == 2)
    await rig.stop()
}

/// `evals/run.py` reads these keys by name, so a rename here must change the runner too.
@Test @MainActor func streamJsonEventsKeepTheShapeTheBenchmarkRunnerReads() async throws {
    let rig = try Rig()
    rig.script("steps", { _, _, c in
        c.yield(.toolStep(.started(id: "1", name: "files", argument: "search")))
        c.yield(.toolStep(.finished(id: "1", status: .done, result: "ok", duration: 0.01)))
        c.yield(.textSnapshot("Done.")); c.yield(.turnStats(rounds: 2, limit: .toolCalls)); c.yield(.stop(.endTurn))
    })
    rig.script("move", moveFile)
    func events(_ args: [String]) async throws -> [[String: Any]] {
        let (_, io) = await rick(rig, args)
        return try io.out.split(separator: "\n").map { try JSONSerialization.jsonObject(with: Data($0.utf8)) as! [String: Any] }
    }
    func payload(_ lines: [[String: Any]], _ name: String) -> [String: Any]? { lines.lazy.compactMap { ($0["event"] as? [String: Any])?[name] as? [String: Any] }.first }
    let steps = try await events(["run", "steps", "--stream-json"])
    #expect(steps.allSatisfy { $0["taskID"] is String && $0["seq"] is Int })
    #expect(payload(steps, "toolStarted")?["name"] as? String == "files")
    #expect(payload(steps, "turnStats")?["rounds"] as? Int == 2 && payload(steps, "turnStats")?["limit"] as? String == "toolCalls")
    #expect(payload(steps, "turnEnded")?["status"] as? String == "failed" && payload(steps, "turnEnded")?["outcome"] as? String == "limitReached")
    #expect(payload(steps, "textSnapshot")?["text"] as? String == "Done." || payload(steps, "textDelta")?["text"] is String)
    let asked = try await events(["run", "move", "--stream-json", "--no-wait"])
    let request = try #require(payload(asked, "approvalRequested"))
    #expect(request["id"] is String && request["risk"] as? String == "externalEffect")
    let resolved = try JSONSerialization.jsonObject(with: EventEnvelope.encoder.encode(EventEnvelope(seq: 1, taskID: "t", turnID: nil, event: .approvalResolved(id: "a", decision: .allowOnce, by: .cli)))) as! [String: Any]
    let body = ((resolved["event"] as? [String: Any])?["approvalResolved"]) as? [String: Any]
    #expect(body?["id"] as? String == "a" && body?["decision"] as? String == "allowOnce" && body?["by"] as? String == "cli")
    await rig.stop()
}

@Test func modelArgumentTakesARouteOrAProviderWithAnOptionalId() {
    for good in ["apple", "pcc", "anthropic", "google", "anthropic:claude-opus-5-5", "google:gemini-3.8-flash"] { #expect(ModelArgument(good) != nil, "\(good)") }
    #expect(ModelArgument("anthropic:claude-opus-5-5")?.route == "anthropic" && ModelArgument("anthropic:claude-opus-5-5")?.model == "claude-opus-5-5" && ModelArgument("apple")?.model == nil)
    for bad in ["", "gpt", "auto", "local", "auto:x", "pcc:x", "apple:x", "local:x", "anthropic:", ":x", "anthropic:a b", "anthropic:a/b", "Anthropic", "anthropic:x:y", "yolo"] { #expect(ModelArgument(bad) == nil, "\(bad)") }
}

@Test @MainActor func theModelFlagReachesTheTurnAndABadOneNeverStartsATask() async throws {
    let rig = try Rig()
    let seen = OSAllocatedUnfairLock<[String?]>(initialState: [])
    rig.script("pick", { job, _, c in seen.withLock { $0.append(job.model.map { $0.route + ":" + ($0.model ?? "-") }) }; c.yield(.textSnapshot("ok")); c.yield(.stop(.endTurn)) })
    #expect(await rick(rig, ["run", "pick", "--model", "anthropic:claude-opus-5-5"]).0 == 0)
    #expect(await rick(rig, ["chat", "--model=pcc"], input: ["pick"]).0 == 0)
    _ = await rick(rig, ["run", "pick"])
    #expect(seen.withLock { $0 } == ["anthropic:claude-opus-5-5", "pcc:-", nil])
    let (code, io) = await rick(rig, ["run", "pick", "--model", "gpt-9"])
    #expect(code == 2 && io.err.contains("--model") && seen.withLock { $0 }.count == 3)
    await rig.stop()
}

@Test @MainActor func theEngineRefusesAModelItCannotParseEvenFromAnotherClient() async throws {
    let rig = try Rig()
    let client = try await EngineClient.connect(path: rig.path, name: "test")
    await #expect(throws: EngineError.self) { _ = try await client.request(.run(goal: "pick", options: RunOptions(surface: "cli", model: "yolo"))) }
    #expect(rig.book.prompts.isEmpty)
    client.close()
    await rig.stop()
}

@Test @MainActor func approveFromAScriptIsRefusedShowsWhatItIsApprovingAndStillLetsAScriptDeny() async throws {
    let rig = try Rig()
    rig.script("shell", shellAsk)
    _ = await rick(rig, ["run", "shell it", "--no-wait"])
    let (code, io) = await rick(rig, ["approve", "--allow"])
    #expect(code == 2 && io.err.contains("rm -rf build") && io.err.contains("Allow scripts to answer approvals") && io.out.isEmpty)
    #expect(rig.approver.pending.count == 1)
    let (unflagged, usage) = await rick(rig, ["approve"])
    #expect(unflagged == 2 && usage.err.contains("Say which"))
    let (denied, said) = await rick(rig, ["approve", "--deny"])
    #expect(denied == 0 && said.out.contains("denied") && said.err.contains("make deploy-prod"))
    await rig.stop()
}

@Test @MainActor func aSettingThatAllowsScriptsLetsApproveAllowFromAPipe() async throws {
    let rig = try Rig(scripts: true)
    rig.script("shell", shellAsk)
    _ = await rick(rig, ["run", "shell it", "--no-wait"])
    let (code, io) = await rick(rig, ["approve", "--allow"])
    #expect(code == 0 && io.out.contains("allowed"))
    await rig.stop()
}

@Test @MainActor func approveAtATerminalNeedsATypedYAfterTheArmingDelay() async throws {
    let rig = try Rig()
    rig.script("shell", shellAsk)
    _ = await rick(rig, ["run", "shell it", "--no-wait"])
    var (env, io, _) = environment(rig, input: ["y"], interactive: true)
    env.armingDelay = .milliseconds(300)
    let began = ContinuousClock.now
    let code = await RickCLI.main(["approve"], env: env)
    #expect(code == 0 && ContinuousClock.now - began >= .milliseconds(300) && io.err.contains("Type y to allow") && io.out.contains("allowed"))
    let again = await rick(rig, ["run", "shell it", "--no-wait"])
    #expect(again.0 == 5)
    let (no, refused) = await rick(rig, ["approve", "--allow"], input: ["nope"], interactive: true)
    #expect(no == 0 && refused.out.contains("denied"))
    await rig.stop()
}

@Test @MainActor func flagsThatAreNotBuiltYetAreUsageErrorsNotSilentlyIgnored() async throws {
    let rig = try Rig()
    for args in [["run", "--allow", "files.read:~/Projects", "do it"], ["run", "do it", "--deny"], ["chat", "--allow", "shell:ls"]] {
        let (code, io) = await rick(rig, args)
        #expect(code == 2 && io.err.contains("not built yet"), "\(args)")
    }
    let (cwd, said) = await rick(rig, ["chat", "--cwd", "/tmp"])
    #expect(cwd == 2 && said.err.contains("--cwd goes with --agent"))
    #expect(rig.book.prompts.isEmpty)
    await rig.stop()
}

// MARK: sessions rm and export

@MainActor private func finishedTask(_ rig: Rig, _ answer: String = "Hi") async throws -> String {
    rig.script("hello", say(answer))
    let (_, io) = await rick(rig, ["run", "hello", "--json"])
    return try #require((try JSONSerialization.jsonObject(with: Data(io.out.utf8)) as? [String: Any])?["task_id"] as? String)
}

@Test @MainActor func removingASessionNeedsAPersonAndATypedYAndLeavesTheAuditChainWhole() async throws {
    let rig = try Rig()
    let id = try await finishedTask(rig)
    let (script, refused) = await rick(rig, ["sessions", "rm", id])
    let afterScript = try await rig.store.task(id)
    #expect(script == 2 && refused.err.contains("person at a terminal") && afterScript != nil)
    let (no, kept) = await rick(rig, ["sessions", "rm", id], input: ["n"], interactive: true)
    let afterNo = try await rig.store.task(id)
    #expect(no == 4 && kept.out.contains("kept \(id)") && afterNo != nil)
    let (yes, gone) = await rick(rig, ["sessions", "rm", id], input: ["y"], interactive: true)
    let afterYes = try await rig.store.task(id), events = try await rig.store.events(of: id).events
    #expect(yes == 0 && gone.out.contains("removed \(id)") && afterYes == nil && events.isEmpty)
    let rows = try await rig.host.audit.recent().filter { $0.entry.tool == "sessions" }
    let chain = try await rig.host.audit.verify()
    #expect(rows.count == 2 && rows.contains { $0.entry.phase == .finished && $0.entry.result == "ok" } && chain.isIntact)
    await rig.stop()
}

@Test @MainActor func aTaskThatIsStillRunningCannotBeRemoved() async throws {
    let rig = try Rig()
    let running = try #require(await TurnRecorder.begin(goal: "still going", store: rig.store))
    let (code, said) = await rick(rig, ["sessions", "rm", running.taskID], input: ["y"], interactive: true)
    let after = try await rig.store.task(running.taskID)
    #expect(code == 2 && said.err.contains("Stop it first") && after != nil)
    await rig.stop()
}

@Test @MainActor func exportingASessionWritesAPrivateFileWithoutCredentialsAndNeverOverwrites() async throws {
    let rig = try Rig()
    let id = try await finishedTask(rig, "The token is sk-live-0123456789abcdefghij and the report is done.\nSecond line stays.")
    let file = rig.home.root.appendingPathComponent("out.json").path
    let (code, io) = await rick(rig, ["sessions", "export", id, "--out", file])
    #expect(code == 0 && io.out.contains("wrote \(file)"))
    let text = try String(contentsOfFile: file, encoding: .utf8)
    #expect(!text.contains("sk-live") && text.contains("Second line stays.") && text.contains("[redacted]") && text.contains(id))
    let object = try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    #expect(object["format"] as? String == "rick-session-1" && (object["events"] as? [Any])?.isEmpty == false)
    #expect((try FileManager.default.attributesOfItem(atPath: file)[.posixPermissions] as? Int) == 0o600)
    let (again, refused) = await rick(rig, ["sessions", "export", id, "--out", file])
    #expect(again == 1 && refused.err.contains("does not overwrite"))
    let (missing, _) = await rick(rig, ["sessions", "export", "t_nope", "--out", file + "2"])
    #expect(missing != 0 && !FileManager.default.fileExists(atPath: file + "2"))
    await rig.stop()
}

// MARK: mcp add, rm and test

private final class MCPBook: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (servers: [MCPServerConfig](), tested: [String]()))
    var servers: [MCPServerConfig] { state.withLock { $0.servers } }
    var tested: [String] { state.withLock { $0.tested } }
    func install(_ host: inout EngineHost) {
        host.addMCP = { [self] server in state.withLock { $0.servers.append(server) } }
        host.removeMCP = { [self] name in state.withLock { $0.servers.removeAll { $0.name == name } } }
        host.testMCP = { [self] name in
            state.withLock { $0.tested.append(name) }
            return [MCPToolInfo(name: "search", description: "Find pages.\nSecond line.", schema: .object([:]))]
        }
    }
}

@MainActor private func cardCommand(_ rig: Rig, answer: ApprovalDecision?) async -> Task<Void, Never> {
    Task { [approver = rig.approver] in
        while !Task.isCancelled {
            for card in approver.pending { if let answer { approver.answer(card.id, answer, by: .notch) } }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

@Test @MainActor func addingAnMCPServerShowsTheExactCommandAndAddsNothingUntilAPersonAllows() async throws {
    let book = MCPBook()
    let rig = try Rig(adjust: { book.install(&$0) })
    let running = Task { await rick(rig, ["mcp", "add", "files", "--", "/opt/bin/server", "--root", "/Users/me/My Files", "it's"]) }
    #expect(await waitUntil { await !rig.approver.pending.isEmpty })
    let card = try #require(rig.approver.pending.first)
    #expect(card.request.risk == .system && card.request.summary.contains("/opt/bin/server --root '/Users/me/My Files' 'it'\\''s'"))
    #expect(book.servers.isEmpty)
    rig.approver.answer(card.id, .allowOnce, by: .notch)
    let (code, io) = await running.value
    #expect(code == 0 && io.out.contains("added files") && book.servers.map(\.name) == ["files"] && book.servers[0].args == ["--root", "/Users/me/My Files", "it's"])
    await rig.stop()
}

@Test @MainActor func aDeniedOrTooLongOrMalformedMCPAddChangesNothing() async throws {
    let book = MCPBook()
    let rig = try Rig(adjust: { book.install(&$0) })
    let answering = await cardCommand(rig, answer: .deny)
    let (denied, _) = await rick(rig, ["mcp", "add", "files", "/opt/bin/server"])
    answering.cancel()
    let (long, longSaid) = await rick(rig, ["mcp", "add", "big", "/opt/bin/server", String(repeating: "a", count: 2500)])
    let (bad, badSaid) = await rick(rig, ["mcp", "add", "bad name", "/opt/bin/server"])
    let (control, controlSaid) = await rick(rig, ["mcp", "add", "ctl", "/opt/bin/server", "a\u{1B}[2Jb"])
    #expect(denied != 0 && long == 2 && longSaid.err.contains("too long") && bad == 2 && badSaid.err.contains("MCP names") && control == 2 && controlSaid.err.contains("control"))
    #expect(book.servers.isEmpty)
    await rig.stop()
}

@Test @MainActor func testingAnMCPServerListsToolsAndRemovingAsksFirst() async throws {
    let book = MCPBook()
    let rig = try Rig(adjust: { book.install(&$0) })
    let (code, io) = await rick(rig, ["mcp", "test", "files"])
    #expect(code == 0 && io.out.contains("search") && io.out.contains("Find pages.") && !io.out.contains("Second line") && book.tested == ["files"])
    let running = Task { await rick(rig, ["mcp", "rm", "files"]) }
    #expect(await waitUntil { await !rig.approver.pending.isEmpty })
    let card = try #require(rig.approver.pending.first)
    #expect(card.request.tool == "mcp" && card.request.action == "remove")
    rig.approver.answer(card.id, .deny, by: .notch)
    let (denied, _) = await running.value
    #expect(denied != 0)
    await rig.stop()
}

@Test @MainActor func anHTTPServerAddShowsItsAddressAndHeaderNamesNeverValues() async throws {
    let server = MCPServerConfig(name: "remote", transport: .http, url: "https://example.com/mcp", headers: ["Authorization": "Bearer ${TOKEN}"], protocolVersion: "2026-07-28")
    let card = try Engine.mcpCard(server)
    #expect(card.contains("https://example.com/mcp") && card.contains("Authorization") && !card.contains("TOKEN") && card.contains("MCP 2026-07-28"))
    #expect(throws: EngineError.self) { try Engine.mcpCard(MCPServerConfig(name: "x", transport: .http, url: "http://example.com/mcp")) }
}

@Test @MainActor func approvalsListsEveryLineOfACardWrappedToTheTerminal() async throws {
    let rig = try Rig()
    let card = "Claude Code wants to change /tmp/a.txt\n\nWrites 2 lines, 7 characters:\none two three four five six seven\ntwo"
    let asking = Task { try await rig.approver.authorize(ApprovalRequest(tool: "claude", action: "edit", summary: card, risk: .system)) }
    #expect(await waitUntil { await !rig.approver.pending.isEmpty })
    let (_, narrow) = await rick(rig, ["approvals"], width: 20)
    let rows = narrow.out.split(separator: "\n", omittingEmptySubsequences: false)
    #expect(narrow.out.contains("Writes 2 lines,") && narrow.out.contains("seven") && narrow.out.contains("  two") && rows.allSatisfy { $0.count <= 20 })
    let (_, piped) = await rick(rig, ["approvals"])
    #expect(piped.out.contains("  one two three four five six seven"))
    asking.cancel()
    await rig.stop()
}

@Test @MainActor func extractPrintsOneJSONReplyForTheContentExtractor() async throws {
    let rig = try Rig()
    let folder = FileManager.default.temporaryDirectory.appending(path: "rick-extract-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let note = folder.appending(path: "note.txt"), secret = folder.appending(path: "server.pem")
    try Data("budget for the harvest festival".utf8).write(to: note)
    try Data("x".utf8).write(to: secret)

    let (code, io) = await rick(rig, ["extract", note.path, "--limit", "11"])
    let reply = try JSONDecoder().decode(ExtractReply.self, from: Data(io.out.utf8))
    #expect(code == 0 && io.out.hasSuffix("\n") && io.out.filter { $0 == "\n" }.count == 1)
    #expect(reply.text?.text == "budget for " && reply.text?.truncated == true)

    let (skipped, skippedIO) = await rick(rig, ["extract", secret.path])
    #expect(skipped == 1 && skippedIO.out.contains("\"skipped\":true") && skippedIO.out.contains("credentials"))
    let (missing, _) = await rick(rig, ["extract", folder.appending(path: "nope.txt").path])
    #expect(missing == 1)
    let (usage, usageIO) = await rick(rig, ["extract"])
    #expect(usage == 2 && usageIO.err.contains("Usage: rick extract"))
    await rig.stop()
}

private struct ExtractReply: Decodable {
    struct Text: Decodable { let text: String; let truncated: Bool }
    let text: Text?
}

@MainActor @Test func stopWithAnIdStopsThatTaskAndStopAllStopsEveryTask() async throws {
    let rig = try Rig()
    rig.script("hang", partialThenHang)
    let first = try await rig.engine.startBackground(BackgroundJob(brief: "hang one", userWords: "go")).id
    let second = try await rig.engine.startBackground(BackgroundJob(brief: "hang two", userWords: "go")).id
    let (code, io) = await rick(rig, ["stop", first])
    #expect(code == 0 && io.out == "stopped \(first)\n")
    #expect(await waitUntil { (try? await rig.store.task(first))?.status == .cancelled })
    #expect(try await rig.store.task(second)?.status == .running)
    let (all, said) = await rick(rig, ["stop", "--all"])
    #expect(all == 0 && said.out.hasPrefix("Stopped every"))
    #expect(try await rig.store.task(second)?.status == .cancelled)
    await rig.stop()
}

@MainActor @Test func stopNeedsExactlyOneIdOrAll() async throws {
    let rig = try Rig()
    for line in [["stop"], ["stop", "a", "b"], ["stop", "--all", "a"]] {
        let (code, io) = await rick(rig, line)
        #expect(code == 2 && io.err.contains("Usage: rick stop ID | rick stop --all"), "\(line)")
    }
    let (code, io) = await rick(rig, ["stop", "nope"])
    #expect(code == 1 && io.err.contains("is not running"))
    #expect((try Args(["stop", "--all"])).flags == ["all"] && helpText.contains("rick stop ID | --all"))
    await rig.stop()
}
