import Foundation
import RAgents
import FoundationModels
import RChat
import RHome
import RStore
import RTools
import Testing
@testable import REngine

private let finishes: @Sendable (Scene) async -> Void = { scene in
    scene.updates.yield(.session("s1"))
    scene.updates.yield(.text("All done"))
    scene.updates.yield(.finished(.completed("All done")))
}

private let hangs: @Sendable (Scene) async -> Void = { _ in try? await Task.sleep(for: .seconds(600)) }

private func probe(installed: Bool = true, loggedIn: Bool? = true, for kind: AgentKind = .codex) -> AgentProbe {
    installed ? AgentProbe(installed: true, version: "1", loggedIn: loggedIn, detail: "ok") : AgentProbe(installed: false, detail: AgentError.notInstalled(kind).localizedDescription)
}

private func folder() throws -> String {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("handoff" + UUID().uuidString.prefix(6), isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url.resolvingSymlinksInPath().path
}

@MainActor private func refusal(_ rig: Rig, _ job: BackgroundJob) async -> EngineError? {
    do { _ = try await rig.engine.startBackground(job); return nil } catch { return error as? EngineError }
}

@MainActor private func nothingStarted(_ rig: Rig) async -> Bool {
    ((try? await rig.store.recent(limit: 5, excluding: nil)) ?? []).isEmpty
}

@MainActor @Test func aChatHandoffRunsTheAgentInTheNamedFolderAsABackgroundTaskThatReportsBack() async throws {
    let adapter = ScriptedAdapter(script: finishes), dir = try folder()
    let rig = try Rig(agents: .fake([.codex: adapter]))
    let delegate = EngineTaskDelegate(engine: rig.engine, store: rig.store)
    let started = try await delegate.start(brief: "Fix the bug. Run the tests.", userWords: "fix it", history: [], target: .auto, agent: .codex, directory: dir, from: "chat1")
    #expect(await waitUntil { (try? await rig.store.task(started.id))?.status == .completed })
    let record = try #require(try await rig.store.task(started.id))
    #expect(record.origin == TaskRecord.backgroundOrigin && record.report == "All done")
    #expect(adapter.sessions.first?.scene.turn.cwd.path == dir && adapter.sessions.first?.scene.turn.prompt == "Fix the bug. Run the tests.")
    let listed = await delegate.list().map(\.id), summary = await delegate.summary(started.id)
    #expect(listed == [started.id] && summary?.report == "All done")
    #expect(await waitUntil { delegate.running.isEmpty })
    await rig.stop()
}

@MainActor @Test func aHandoffNeedsAnAbsoluteExistingFolderThatIsNeitherRootNorHome() async throws {
    let adapter = ScriptedAdapter(script: finishes)
    let rig = try Rig(agents: .fake([.codex: adapter]))
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    for directory in [nil, "", "   ", "relative/app", "/definitely/not/here", "/", "~", home, home + "/", "/etc/hosts"] as [String?] {
        let error = await refusal(rig, BackgroundJob(brief: "Fix it", userWords: "", agent: .codex, directory: directory))
        #expect(error?.code == .usage, "\(directory ?? "nil")")
    }
    #expect(await refusal(rig, BackgroundJob(brief: "Fix it", userWords: "", agent: .codex))?.message.contains("Give directory") == true)
    let empty = await nothingStarted(rig)
    #expect(adapter.sessions.isEmpty && empty)
    await rig.stop()
}

@MainActor @Test func aHandoffFollowsSymlinksAndRefusesRootHomeAndCredentialFoldersInAnyCase() async throws {
    let adapter = ScriptedAdapter(script: finishes)
    let rig = try Rig(agents: .fake([.codex: adapter]))
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let links = FileManager.default.temporaryDirectory.appendingPathComponent("links" + UUID().uuidString.prefix(6), isDirectory: true)
    try FileManager.default.createDirectory(at: links, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: links) }
    for (name, target) in [("root", "/"), ("home", home), ("ssh", home + "/.ssh"), ("lib", home + "/Library")] {
        try FileManager.default.createSymbolicLink(atPath: links.appendingPathComponent(name).path, withDestinationPath: target)
    }
    let refused = ["root", "home", "ssh", "lib"].map { links.appendingPathComponent($0).path } + [home.uppercased(), home.lowercased(), home + "/Desktop/..", home + "/.ssh", home + "/.gnupg", home + "/.aws", home + "/.config", home + "/Library", home + "/Library/Caches",
        "/Users", (home as NSString).deletingLastPathComponent, "/System", "/Library", "/private", "/Volumes", "/tmp/../"]
    for directory in refused {
        let error = await refusal(rig, BackgroundJob(brief: "Fix it", userWords: "", agent: .codex, directory: directory))
        #expect(error?.code == .usage && error?.message.contains("Name the project folder itself") == true, "\(directory)")
    }
    let empty = await nothingStarted(rig)
    #expect(adapter.sessions.isEmpty && empty)
    await rig.stop()
}

@MainActor @Test func aProjectFolderUnderHomeIsAcceptedAndOnlyAnAlreadyResolvedPathLaunches() async throws {
    let adapter = ScriptedAdapter(script: finishes)
    let rig = try Rig(agents: .fake([.codex: adapter]))
    let real = try folder()
    let link = FileManager.default.temporaryDirectory.appendingPathComponent("project-link" + UUID().uuidString.prefix(6))
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: URL(fileURLWithPath: real))
    defer { try? FileManager.default.removeItem(at: link) }
    let unresolved = await refusal(rig, BackgroundJob(brief: "Fix it", userWords: "", agent: .codex, directory: link.path))
    #expect(unresolved?.code == .usage && unresolved?.message.contains("changed after it was approved") == true)
    #expect(adapter.sessions.isEmpty)
    let record = try await rig.engine.startBackground(BackgroundJob(brief: "Fix it", userWords: "", agent: .codex, directory: real))
    #expect(await waitUntil { (try? await rig.store.task(record.id))?.status == .completed })
    #expect(adapter.sessions.first?.scene.turn.cwd.path == real)
    let underHome = await refusal(rig, BackgroundJob(brief: "Fix it", userWords: "", agent: .codex, directory: "~/Desktop/no-such-project-" + UUID().uuidString.prefix(6)))
    #expect(underHome?.message.contains("existing folder") == true)
    await rig.stop()
}

private struct SwapsFolderBeforeAnswering: ApprovalPresenter {
    let swap: @Sendable () -> Void
    func present(_ request: ApprovalRequest) async -> ApprovalDecision { swap(); return .allowOnce }
}

@MainActor @Test func aFolderThatLeadsElsewhereAfterTheCardWasShownIsRefusedAndNothingStarts() async throws {
    let adapter = ScriptedAdapter(script: finishes)
    let rig = try Rig(agents: .fake([.codex: adapter]))
    let base = URL(fileURLWithPath: try folder()), fm = FileManager.default
    let shown = base.appendingPathComponent("a"), other = base.appendingPathComponent("b"), link = base.appendingPathComponent("link")
    for place in [shown, other] { try fm.createDirectory(at: place.appendingPathComponent("proj"), withIntermediateDirectories: true) }
    try fm.createSymbolicLink(at: link, withDestinationURL: shown)
    let swap: @Sendable () -> Void = {
        let fm = FileManager.default
        try? fm.removeItem(at: link)
        try? fm.createSymbolicLink(at: link, withDestinationURL: other)
        try? fm.moveItem(at: shown, to: base.appendingPathComponent("moved"))
        try? fm.createSymbolicLink(at: shown, withDestinationURL: other)
    }
    let settings = ConfigFile(url: base.appendingPathComponent("settings.json"), fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
    let tool = TaskTool(delegate: EngineTaskDelegate(engine: rig.engine, store: rig.store), approver: Approver(settings: settings, presenter: SwapsFolderBeforeAnswering(swap: swap)), trace: ToolTrace(), messages: [], userWords: "", taskID: nil, caller: "chat")
    let said = try await tool.call(arguments: TaskArguments(GeneratedContent(json: #"{"op": "start", "brief": "Fix it", "agent": "codex", "directory": "\#(link.path)/proj"}"#)))
    #expect(said.contains("changed after it was approved"))
    #expect(adapter.sessions.isEmpty)
    let empty = await nothingStarted(rig)
    #expect(empty)
    await rig.stop()
}

@MainActor @Test func aMissingOrSignedOutAgentIsRefusedBeforeAnyTaskExistsAndSaysWhatToRun() async throws {
    let rig = try Rig(agents: .fake([.codex: ScriptedAdapter(probe: probe(installed: false), script: finishes), .claude: ScriptedAdapter(.claude, probe: probe(loggedIn: false), script: finishes)]))
    let dir = try folder()
    let missing = await refusal(rig, BackgroundJob(brief: "Fix it", userWords: "", agent: .codex, directory: dir))
    #expect(missing?.code == .unavailable && missing?.message.contains("Codex is not installed") == true && missing?.message.contains("codex login") == true)
    let signedOut = await refusal(rig, BackgroundJob(brief: "Fix it", userWords: "", agent: .claude, directory: dir))
    #expect(signedOut?.code == .unavailable && signedOut?.message.contains("not logged in") == true && signedOut?.message.contains("claude auth login") == true)
    #expect(await nothingStarted(rig))
    await rig.stop()
}

@MainActor @Test func aCLIThatWillNotSayIfItIsSignedInIsStartedAndAnAgentAbsentFromTheBuildIsRefused() async throws {
    let rig = try Rig(agents: .fake([.codex: ScriptedAdapter(probe: probe(loggedIn: nil), script: finishes)]))
    let dir = try folder()
    let record = try await rig.engine.startBackground(BackgroundJob(brief: "Fix it", userWords: "", agent: .codex, directory: dir))
    #expect(await waitUntil { (try? await rig.store.task(record.id))?.status == .completed })
    let absent = await refusal(rig, BackgroundJob(brief: "Fix it", userWords: "", agent: .claude, directory: dir))
    #expect(absent?.code == .unavailable && absent?.message.contains("not available in this build") == true)
    await rig.stop()
}

@MainActor @Test func aHandoffNeverRunsInTheSandboxAndAFolderWithoutAnAgentIsRefused() async throws {
    let adapter = ScriptedAdapter(script: finishes)
    let rig = try Rig(agents: .fake([.codex: adapter]))
    let dir = try folder()
    #expect(await refusal(rig, BackgroundJob(brief: "Fix it", userWords: "", target: .sandbox, agent: .codex, directory: dir))?.message.contains("not in the sandbox") == true)
    #expect(await refusal(rig, BackgroundJob(brief: "Fix it", userWords: "", directory: dir))?.message.contains("goes with agent") == true)
    let empty = await nothingStarted(rig)
    #expect(adapter.sessions.isEmpty && empty)
    await rig.stop()
}

@MainActor @Test func aRunningAgentTaskStopsFromTheChatAndRefusesASteerWithAnExplanation() async throws {
    let adapter = ScriptedAdapter(script: hangs)
    let rig = try Rig(agents: .fake([.codex: adapter]))
    let delegate = EngineTaskDelegate(engine: rig.engine, store: rig.store)
    let started = try await delegate.start(brief: "Fix the bug", userWords: "", history: [], target: .auto, agent: .codex, directory: try folder(), from: nil)
    #expect(await waitUntil { adapter.sessions.first != nil })
    #expect(delegate.running == [started.id])
    var said = ""
    do { try await delegate.steer(started.id, "skip the tests") } catch { said = error.localizedDescription }
    #expect(said.contains("Claude Code or Codex"))
    try await delegate.stop(started.id)
    #expect(await waitUntil { (try? await rig.store.task(started.id))?.status == .cancelled })
    #expect(adapter.sessions.first?.scene.closed.withLock { $0 } == true)
    #expect(await waitUntil { delegate.running.isEmpty })
    await rig.stop()
}
