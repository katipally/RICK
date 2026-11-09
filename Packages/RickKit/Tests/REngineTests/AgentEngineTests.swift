import Foundation
import FoundationModels
import os
import RAgents
import RChat
import RHome
import RStore
import Testing
@testable import RCLI
@testable import REngine

/// What a scripted agent sees of the world: its answers from Rick, and whether Rick closed it.
final class Scene: Sendable {
    let updates: AsyncStream<AgentUpdate>.Continuation
    private let answers: AsyncStream<(String, Bool)>
    let closed = OSAllocatedUnfairLock(initialState: false)
    let interrupted = OSAllocatedUnfairLock(initialState: false)
    let turn: AgentTurn
    let feed: AsyncStream<(String, Bool)>.Continuation

    init(_ updates: AsyncStream<AgentUpdate>.Continuation, _ turn: AgentTurn) {
        self.updates = updates; self.turn = turn
        (answers, feed) = AsyncStream<(String, Bool)>.makeStream()
    }

    func answer() async -> (String, Bool)? {
        var it = answers.makeAsyncIterator()
        return await it.next()
    }
}

final class ScriptedSession: AgentSession {
    let updates: AsyncStream<AgentUpdate>
    let scene: Scene
    private let work: Task<Void, Never>
    init(_ turn: AgentTurn, script: @escaping @Sendable (Scene) async -> Void) {
        let (stream, sink) = AsyncStream<AgentUpdate>.makeStream(bufferingPolicy: .unbounded)
        updates = stream
        scene = Scene(sink, turn)
        let scene = scene
        work = Task { await script(scene); sink.finish() }
    }
    func respond(_ approvalID: String, allow: Bool) async { scene.feed.yield((approvalID, allow)) }
    func interrupt() async { scene.interrupted.withLock { $0 = true } }
    func close() async { scene.closed.withLock { $0 = true }; work.cancel(); scene.updates.finish() }
}

final class ScriptedAdapter: AgentAdapter, @unchecked Sendable {
    let kind: AgentKind
    let probed: AgentProbe
    let failure: AgentError?
    let script: @Sendable (Scene) async -> Void
    private let made = OSAllocatedUnfairLock(initialState: [ScriptedSession]())
    var sessions: [ScriptedSession] { made.withLock { $0 } }

    init(_ kind: AgentKind = .codex, probe: AgentProbe = AgentProbe(installed: true, version: "1.0", loggedIn: true, detail: "/fake/bin, 1.0"), failure: AgentError? = nil, script: @escaping @Sendable (Scene) async -> Void) {
        self.kind = kind; probed = probe; self.failure = failure; self.script = script
    }
    func probe() async -> AgentProbe { probed }
    func start(_ turn: AgentTurn) async throws -> any AgentSession {
        if let failure { throw failure }
        let session = ScriptedSession(turn, script: script)
        made.withLock { $0.append(session) }
        return session
    }
}

private let finishes: @Sendable (Scene) async -> Void = { scene in
    scene.updates.yield(.session("s1"))
    scene.updates.yield(.toolStarted(id: "c1", name: "shell", argument: "ls", risk: .system))
    scene.updates.yield(.toolFinished(id: "c1", name: "shell", ok: true, result: "a.txt"))
    scene.updates.yield(.text("All done"))
    scene.updates.yield(.finished(.completed("All done")))
}

private let asksThenReports: @Sendable (Scene) async -> Void = { scene in
    scene.updates.yield(.toolStarted(id: "c1", name: "shell", argument: "ls", risk: .system))
    scene.updates.yield(.approval(AgentApproval(id: "r1", tool: "shell", action: "run", summary: "Codex wants to run: ls", toolID: "c1")))
    guard let (_, allow) = await scene.answer() else { return }
    scene.updates.yield(.toolFinished(id: "c1", name: "shell", ok: allow, result: allow ? "a.txt" : "declined"))
    scene.updates.yield(.text(allow ? "ran it" : "was told no"))
    scene.updates.yield(.finished(.completed(allow ? "ran it" : "was told no")))
}

private let hangs: @Sendable (Scene) async -> Void = { scene in
    scene.updates.yield(.toolStarted(id: "c1", name: "shell", argument: "sleep", risk: .system))
    try? await Task.sleep(for: .seconds(600))
}

@MainActor private func cli(_ rig: Rig, _ args: [String], input: [String] = []) async -> (Int32, Capture) {
    let capture = Capture(input: input)
    let (interrupts, _) = AsyncStream<Void>.makeStream()
    var env = CLIEnvironment(home: rig.home, out: { capture.write(out: $0) }, err: { capture.write(err: $0) }, readLine: { capture.next() }, interactive: false, width: nil, color: false, surface: "cli:test",
                             launchApp: { false }, appRunning: { true }, interrupts: interrupts, socketPath: rig.path)
    env.launchWait = .seconds(2)
    return (await RickCLI.main(args, env: env), capture)
}

@MainActor func pendingOf(_ rig: Rig) -> [PendingApproval] { rig.approver.pending }

private func folder() -> String { FileManager.default.temporaryDirectory.path }

@Test @MainActor func aTaskHandedToAnAgentStreamsItsStepsAndAnswerThroughRicksEvents() async throws {
    let adapter = ScriptedAdapter(script: finishes)
    let rig = try Rig(agents: .fake([.codex: adapter]))
    let (code, io) = await cli(rig, ["run", "--agent", "codex", "--cwd", folder(), "fix the bug"])
    #expect(code == 0 && io.out == "All done\n")
    #expect(io.err.contains("> shell ls") && io.err.contains("shell done"))
    #expect(io.err.contains("Codex's own rules (~/.codex/rules) still apply") && io.err.contains("workspace-write"))
    #expect(io.err.contains("Allowed by Codex's own rules, Rick was not asked: shell ls"))
    #expect(adapter.sessions.first?.scene.turn.prompt == "fix the bug" && adapter.sessions.first?.scene.turn.cwd.path == folder())
    let tasks = try await rig.store.recent(limit: 5, excluding: nil)
    let id = try #require(tasks.first?.id)
    let notices = try await rig.store.events(of: id, limit: 100).events.compactMap { if case .notice(let text) = $0.event { text } else { nil } }
    #expect(notices.contains("Agent: Codex") && notices.contains("Codex session s1") && tasks.first?.status == .completed)
    #expect(adapter.sessions.first?.scene.closed.withLock { $0 } == true)
    await rig.stop()
}

@Test @MainActor func anAgentsAskIsAnApprovalAnySurfaceCanAnswerAndFirstAnswerWins() async throws {
    for allow in [true, false] {
        let rig = try Rig(agents: .fake([.codex: ScriptedAdapter(script: asksThenReports)]))
        let running = Task { await cli(rig, ["run", "--agent", "codex", "--cwd", folder(), "go"]) }
        #expect(await waitUntil { await !pendingOf(rig).isEmpty })
        let pending = try #require(rig.approver.pending.first)
        #expect(pending.request.caller == "external:codex" && pending.request.tool == "shell" && pending.request.risk == .system && pending.request.taskID != nil)
        #expect(rig.approver.answer(pending.id, allow ? .allowOnce : .deny, by: .cli) == .accepted)
        #expect(rig.approver.answer(pending.id, .allowOnce, by: .notch) == .staleApproval)
        let (code, io) = await running.value
        #expect(io.out == (allow ? "ran it\n" : "was told no\n") && code == (allow ? 0 : 4))
        await rig.stop()
    }
}

@Test @MainActor func anUnattendedAgentTaskIsDeniedEverythingItAsks() async throws {
    let rig = try Rig(agents: .fake([.codex: ScriptedAdapter(script: asksThenReports)]))
    let (code, io) = await cli(rig, ["run", "--agent", "codex", "--cwd", folder(), "--unattended", "go"])
    #expect(io.out == "was told no\n" && code == 5)
    await rig.stop()
}

@Test @MainActor func quittingRickStopsTheAgentAndTheTaskEndsInterruptedAndIsNotRerun() async throws {
    let adapter = ScriptedAdapter(script: hangs)
    let rig = try Rig(agents: .fake([.codex: adapter]))
    let running = Task { await cli(rig, ["run", "--agent", "codex", "--cwd", folder(), "--json", "go"]) }
    #expect(await waitUntil { adapter.sessions.first != nil })
    await rig.engine.shutdown()
    let id = try #require(try await rig.store.recent(limit: 5, excluding: nil).first?.id)
    let record = try #require(try await rig.store.task(id))
    #expect(record.status == .failed && record.outcome == .interrupted)
    #expect(adapter.sessions.first?.scene.closed.withLock { $0 } == true)
    try await rig.store.recoverInterrupted()
    #expect(try await rig.store.queued().isEmpty)
    running.cancel()
    await rig.stop()
}

@Test @MainActor func stopCancelsTheAgentTask() async throws {
    let adapter = ScriptedAdapter(script: hangs)
    let rig = try Rig(agents: .fake([.codex: adapter]))
    let (code, _) = await {
        let running = Task { await cli(rig, ["run", "--agent", "codex", "--cwd", folder(), "go"]) }
        _ = await waitUntil { adapter.sessions.first != nil }
        let id = try? await rig.store.recent(limit: 5, excluding: nil).first?.id
        let client = try? await EngineClient.connect(path: rig.path, name: "test")
        _ = try? await client?.request(.stop(task: id ?? ""))
        return await running.value
    }()
    #expect(code == 7)
    #expect(adapter.sessions.first?.scene.closed.withLock { $0 } == true)
    await rig.stop()
}

@Test @MainActor func badAgentArgumentsAndMissingAgentsAreUsageErrorsNotSilentFallbacks() async throws {
    let rig = try Rig()
    let cases: [[String]] = [["run", "--agent", "codex", "x"], ["run", "--agent", "gemini", "x"], ["run", "--cwd", "/tmp", "x"], ["run", "--agent", "codex", "--cwd", "/definitely/not/here", "x"], ["run", "--agent", "codex", "--cwd", "relative", "x"]]
    for args in cases {
        let (code, io) = await cli(rig, args)
        #expect(code == 2 && io.out.isEmpty, "\(args): \(io.err)")
    }
    #expect(await cli(rig, ["run", "--agent", "codex", "x"]).1.err.contains("not available in this build"))
    await rig.stop()
}

@Test @MainActor func aMissingOrLoggedOutAgentEndsAsUnavailableAndACrashEndsFailed() async throws {
    let rig = try Rig(agents: .fake([.codex: ScriptedAdapter(failure: .notInstalled(.codex), script: finishes), .claude: ScriptedAdapter(.claude, script: { $0.updates.yield(.finished(.failed("Claude Code exited (status 3) before it finished."))) })]))
    let (missing, io) = await cli(rig, ["run", "--agent", "codex", "--cwd", folder(), "x"])
    #expect(missing == 8 && io.err.contains("not installed"))
    let (crashed, crashIO) = await cli(rig, ["run", "--agent", "claude", "--cwd", folder(), "x"])
    #expect(crashed == 1 && crashIO.err.contains("status 3"))
    await rig.stop()
}

@Test @MainActor func agentsAndDoctorSayWhichCLIsAreReady() async throws {
    let missing = AgentProbe(installed: false, detail: AgentError.notInstalled(.claude).localizedDescription)
    let rig = try Rig(agents: .fake([.codex: ScriptedAdapter(script: finishes), .claude: ScriptedAdapter(.claude, probe: missing, script: finishes)]))
    let (code, io) = await cli(rig, ["agents"])
    #expect(code == 0 && io.out.contains("codex") && io.out.contains("ready") && io.out.contains("claude") && io.out.contains("needs attention") && io.out.contains("not installed"))
    #expect(await cli(rig, ["doctor", "--no-launch"]).1.out.contains("codex"))
    #expect(await cli(rig, ["agents", "bogus"]).0 == 2)
    await rig.stop()
}

@Test @MainActor func anAgentTaskThatNeverReportedASessionCannotBeResumedAndSaysWhy() async throws {
    let rig = try Rig(agents: .fake([.codex: ScriptedAdapter(script: { $0.updates.yield(.finished(.failed("boom"))) })]))
    _ = await cli(rig, ["run", "--agent", "codex", "--cwd", folder(), "x"])
    let id = try #require(try await rig.store.recent(limit: 5, excluding: nil).first?.id)
    let (code, io) = await cli(rig, ["resume", id])
    #expect(code == 2 && io.err.contains("never reported a session id"))
    await rig.stop()
}

@Test @MainActor func theClaudeApprovalBridgeAsksThroughTheSameApproverAndRefusesHardlineCommandsOutright() async throws {
    let adapter = ScriptedAdapter(.claude, script: hangs)
    let rig = try Rig(agents: .fake([.claude: adapter]))
    let running = Task { await cli(rig, ["run", "--agent", "claude", "--cwd", folder(), "go"]) }
    #expect(await waitUntil { adapter.sessions.first != nil })
    let id = try #require(try await rig.store.recent(limit: 5, excluding: nil).first?.id)

    let asking = Task { try await rig.engine.perform(.agentApproval(task: id, tool: "Bash", input: #"{"command":"git status"}"#, toolUseID: "tu1")) }
    #expect(await waitUntil { await pendingOf(rig).contains { $0.request.summary.contains("git status") } })
    let pending = try #require(rig.approver.pending.first { $0.request.summary.contains("git status") })
    #expect(pending.request.tool == "shell" && pending.request.caller == "external:claude")
    rig.approver.answer(pending.id, .allowOnce, by: .cli)
    #expect(try await asking.value == .verdict(allowed: true, message: ""))

    let refused = try await rig.engine.perform(.agentApproval(task: id, tool: "Bash", input: #"{"command":"sudo rm -rf /"}"#, toolUseID: "tu2"))
    guard case .verdict(false, let message) = refused else { Issue.record("expected a refusal, got \(refused)"); return }
    #expect(message.contains("never does this") && !rig.approver.pending.contains { $0.request.summary.contains("sudo") })
    #expect(try await rig.engine.perform(.agentApproval(task: "t_nope", tool: "Bash", input: "{}", toolUseID: "x")) == .verdict(allowed: false, message: "Rick is not running an agent for task t_nope, so this was declined."))
    running.cancel()
    await rig.stop()
}

// MARK: sessions

private let startsThenCrashes: @Sendable (Scene) async -> Void = { scene in
    scene.updates.yield(.session("s1"))
    scene.updates.yield(.finished(.failed("Codex exited (status 2) before it finished.")))
}

private func taskID(_ rig: Rig) async throws -> String { try #require(try await rig.store.recent(limit: 1, excluding: nil).first?.id) }

@Test @MainActor func resumingAnAgentTaskContinuesTheAgentsOwnSessionInItsFolderAndTellsItToCheckFirst() async throws {
    let calls = OSAllocatedUnfairLock(initialState: 0)
    let adapter = ScriptedAdapter(script: { scene in
        if calls.withLock({ $0 += 1; return $0 }) == 1 { await startsThenCrashes(scene) } else { await finishes(scene) }
    })
    let rig = try Rig(agents: .fake([.codex: adapter]))
    let (crashed, _) = await cli(rig, ["run", "--agent", "codex", "--cwd", folder(), "fix it"])
    let id = try await taskID(rig)
    let (code, io) = await cli(rig, ["resume", id])
    let turn = try #require(adapter.sessions.last?.scene.turn)
    let after = try await rig.store.task(id)
    #expect(crashed == 1 && code == 0 && io.out == "All done\n" && adapter.sessions.count == 2)
    #expect(turn.resume == "s1" && turn.cwd.path == folder() && turn.prompt.contains("check the current state") && turn.taskID == id)
    #expect(after?.status == .completed && after?.attempts == 2)
    await rig.stop()
}

@Test @MainActor func aSessionContinuesTheNamedTasksAgentSessionAndAnythingElseIsRefused() async throws {
    let adapter = ScriptedAdapter(script: finishes)
    let rig = try Rig(agents: .fake([.codex: adapter, .claude: ScriptedAdapter(.claude, script: finishes)]))
    _ = await cli(rig, ["run", "--agent", "codex", "--cwd", folder(), "first"])
    let id = try await taskID(rig)
    let (code, io) = await cli(rig, ["run", "--agent", "codex", "--session", id, "second"])
    #expect(code == 0 && io.out == "All done\n")
    let turn = try #require(adapter.sessions.last?.scene.turn)
    #expect(turn.resume == "s1" && turn.prompt == "second" && turn.cwd.path == folder())
    let (wrong, wrongSaid) = await cli(rig, ["run", "--agent", "claude", "--session", id, "second"])
    #expect(wrong == 2 && wrongSaid.err.contains("no Claude Code session"))
    let (missing, _) = await cli(rig, ["run", "--agent", "codex", "--session", "t_nope", "second"])
    #expect(missing != 0)
    let (bare, _) = await cli(rig, ["run", "--session", id, "second"])
    #expect(bare == 2 && adapter.sessions.count == 2)
    await rig.stop()
}

@Test @MainActor func runningWithASessionAndNoAgentContinuesThatChatsRequestAndAnswer() async throws {
    let seen = OSAllocatedUnfairLock(initialState: [[NeutralMessage]]())
    let rig = try Rig()
    rig.script("first", say("Found 3 files."))
    rig.script("second") { job, _, c in seen.withLock { $0.append(job.history) }; c.yield(.textSnapshot("ok")); c.yield(.stop(.endTurn)) }
    _ = await cli(rig, ["run", "first"])
    let chat = try #require(try await rig.store.task(try await taskID(rig))?.conversation)
    let (code, _) = await cli(rig, ["run", "--session", chat, "second"])
    let history = try #require(seen.withLock { $0.first })
    #expect(code == 0 && history.count == 2)
    await rig.stop()
}

@Test @MainActor func chattingWithAnAgentContinuesItsSessionLineAfterLine() async throws {
    let adapter = ScriptedAdapter(script: finishes)
    let rig = try Rig(agents: .fake([.codex: adapter]))
    let (code, _) = await cli(rig, ["chat", "--agent", "codex", "--cwd", folder()], input: ["one", "two"])
    #expect(code == 0 && adapter.sessions.count == 2)
    #expect(adapter.sessions[0].scene.turn.resume == nil && adapter.sessions[1].scene.turn.resume == "s1" && adapter.sessions[1].scene.turn.prompt == "two")
    await rig.stop()
}

@Test @MainActor func stopAllCancelsARunningAgentTaskForGood() async throws {
    let adapter = ScriptedAdapter(script: hangs)
    let rig = try Rig(agents: .fake([.codex: adapter]))
    let running = Task { await cli(rig, ["run", "--agent", "codex", "--cwd", folder(), "go"]) }
    #expect(await waitUntil { adapter.sessions.first != nil })
    await rig.engine.stopAll()
    let id = try #require(try await rig.store.recent(limit: 5, excluding: nil).first?.id)
    #expect(try await rig.store.task(id)?.status == .cancelled)
    #expect(adapter.sessions.first?.scene.closed.withLock { $0 } == true)
    try await rig.store.recoverInterrupted()
    #expect(try await rig.store.queued().isEmpty)
    #expect(try await rig.store.task(id)?.status == .cancelled)
    _ = await running.value
    await rig.stop()
}
