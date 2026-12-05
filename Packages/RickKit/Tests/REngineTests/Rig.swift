import Darwin
import Foundation
import FoundationModels
import os
import RChat
import RHome
import RMCP
import RStore
import RTools
@testable import REngine
@testable import REngineWire

@MainActor final class SilentPresenter: ApprovalPresenter {
    func present(_ request: ApprovalRequest) async -> ApprovalDecision {
        try? await Task.sleep(for: .seconds(600))
        return .deny
    }
}

struct FakeModel: ChatModel {
    let script: @Sendable (AsyncThrowingStream<ModelStreamEvent, Error>.Continuation) async throws -> Void
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let work = Task {
                do { try await script(continuation); continuation.finish() } catch { continuation.finish(throwing: error) }
            }
            continuation.onTermination = { _ in work.cancel() }
        }
    }
}

typealias Script = @Sendable (TurnJob, Approver, AsyncThrowingStream<ModelStreamEvent, Error>.Continuation) async throws -> Void

/// Text, then a tool step, which flushes the recorder's owed text so a watcher sees it before the task ends.
let partialThenHang: Script = { _, _, c in
    c.yield(.textSnapshot("partial"))
    c.yield(.toolStep(.started(id: "1", name: "files", argument: "search")))
    try await Task.sleep(for: .seconds(60))
}

func say(_ text: String) -> Script { { _, _, c in c.yield(.textSnapshot(text)); c.yield(.stop(.endTurn)) } }

/// Needs one approval for a reversible move, then reports it done.
let moveFile: Script = { job, approver, c in
    c.yield(.toolStep(.started(id: "1", name: "files", argument: "move report.pdf")))
    do { _ = try await approver.authorize(ApprovalRequest(tool: "files", action: "move", summary: "Move report.pdf to Archive/", risk: .externalEffect, taskID: job.taskID, caller: "cli")) }
    catch is ChatError {
        c.yield(.toolStep(.finished(id: "1", status: .denied, result: "declined", duration: 0.01)))
        c.yield(.textSnapshot("Not moved."))
        c.yield(.stop(.endTurn))
        return
    }
    c.yield(.toolStep(.finished(id: "1", status: .done, result: "moved", duration: 0.01)))
    c.yield(.textSnapshot("Moved report.pdf to Archive."))
    c.yield(.stop(.endTurn))
}

/// A tool step first, so a watcher knows the task is in flight, then waits for a steer, applies it the way the turn loop does between rounds, and ends.
let applySteer: Script = { job, _, c in
    c.yield(.toolStep(.started(id: "1", name: "files", argument: "search")))
    var items: [SteerQueue.Item] = []
    while items.isEmpty { try await Task.sleep(for: .milliseconds(10)); items = job.steer.drain() }
    c.yield(.toolStep(.finished(id: "1", status: .done, result: "ok", duration: 0.01)))
    c.yield(.steered(SteerQueue.joined(items)))
    c.yield(.textSnapshot("Switched.")); c.yield(.stop(.endTurn))
}

/// The same wait, but the message is never applied: the turn ends with it still queued.
let ignoreSteer: Script = { job, _, c in
    c.yield(.toolStep(.started(id: "1", name: "files", argument: "search")))
    while job.steer.pending.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    c.yield(.toolStep(.finished(id: "1", status: .done, result: "ok", duration: 0.01)))
    c.yield(.textSnapshot("Done.")); c.yield(.stop(.endTurn))
}

struct EchoTool: Tool {
    @Generable struct Arguments { var text: String }
    let name = "echo"
    let description = "Repeats the text."
    func call(arguments: Arguments) async throws -> String { "echo: " + arguments.text }
}

final class ScriptBook: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (scripts: [String: Script](), prompts: [String](), userWords: [String]()))
    var prompts: [String] { state.withLock { $0.prompts } }
    var userWords: [String] { state.withLock { $0.userWords } }
    func set(_ prefix: String, _ script: @escaping Script) { state.withLock { $0.scripts[prefix] = script } }
    func pick(_ prompt: String, userWords: String = "") -> Script { state.withLock { $0.prompts.append(prompt); $0.userWords.append(userWords); return $0.scripts.first { prompt.hasPrefix($0.key) }?.value ?? say("ok") } }
}

/// A clock and a system time zone the test moves by hand.
final class TestTime: Sendable {
    private let state: OSAllocatedUnfairLock<(now: Date, zone: TimeZone)>
    init(_ start: Date, zone: TimeZone = TimeZone(identifier: "UTC")!) { state = OSAllocatedUnfairLock(initialState: (start, zone)) }
    var now: Date { get { state.withLock { $0.now } } set { state.withLock { $0.now = newValue } } }
    var zone: TimeZone { get { state.withLock { $0.zone } } set { state.withLock { $0.zone = newValue } } }
    var clock: @Sendable () -> Date { { self.now } }
    func advance(_ seconds: TimeInterval) { state.withLock { $0.now = $0.now.addingTimeInterval(seconds) } }
}

/// A store, approver, engine and server on a temp socket. Nothing here touches the real ~/.rick.
@MainActor final class Rig {
    let home: RickHome
    let store: TaskStore
    let approver: Approver
    let engine: Engine
    let server: EngineServer
    let location: SocketLocation
    let book = ScriptBook()
    let host: EngineHost
    let database: RickDatabase

    var path: String { location.path }

    init(policy: PeerPolicy = .identifier(PeerPolicy.ownIdentifier() ?? "none"), root: URL? = nil, fallback: URL? = nil, unavailable: Bool = false, start: Bool = true, agents: AgentCatalog = AgentCatalog(), tools: (@Sendable (Approver, TaskID?) -> [any Tool])? = nil, time: TestTime? = nil, probe: WaitProbe? = nil, scripts: Bool = false, adjust: (inout EngineHost) -> Void = { _ in }) throws {
        signal(SIGPIPE, SIG_IGN) // test pipes to a process the engine already refused
        let root = root ?? URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("rk" + UUID().uuidString.prefix(6), isDirectory: true)
        home = RickHome(root: root)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let database = try RickDatabase.inMemory()
        self.database = database
        store = TaskStore(database: database)
        let settings = ConfigFile(url: root.appendingPathComponent("settings.json"), fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
        try settings.update { $0.approvalMode = .askOnce }
        let approver = Approver(settings: settings, presenter: SilentPresenter(), audit: nil, tasks: store, sessionPass: .declined)
        self.approver = approver
        let book = book
        var host = EngineHost(store: store, approver: approver, audit: AuditStore(database: database), skills: SkillLibrary(directory: root.appendingPathComponent("skills"))) { job in
            if unavailable { throw ChatError.unavailable("No model is ready.") }
            let script = book.pick(job.prompt, userWords: job.userWords)
            return PreparedTurn(model: FakeModel { c in try await script(job, approver, c) }, request: ModelRequest(messages: job.history + [.user(job.prompt)]))
        }
        host.sessions = SessionManager(database: database)
        host.tools = { id in [EchoTool()] + (tools?(approver, id) ?? []) }
        host.agents = agents
        if let time {
            host.agenda = AgendaStore(writer: database.writer)
            host.waits = WaitStore(database: database)
            host.now = { time.now }
            host.systemZone = { time.zone }
        }
        if let probe { host.waitProbe = probe }
        host.scriptsMayAnswer = { scripts }
        adjust(&host)
        self.host = host
        engine = Engine(host: host)
        location = try SocketLocation.resolve(home: home, fallbackDirectory: fallback ?? root)
        server = EngineServer(location: location, policy: policy, backend: engine)
        if start { try server.start() }
    }

    func script(_ prefix: String, _ script: @escaping Script) { book.set(prefix, script) }

    /// Plays the person at the notch: answers every approval that appears until cancelled.
    func answering(_ decision: ApprovalDecision = .allowOnce) -> Task<Void, Never> {
        Task { [approver] in
            while !Task.isCancelled {
                for card in approver.pending { approver.answer(card.id, decision, by: .notch) }
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
    }

    func stop() async {
        server.stop()
        await engine.shutdown()
        try? FileManager.default.removeItem(at: home.root)
    }
}

/// Returns as soon as `condition` holds; `timeout` is scaled up because a starved test process, not a bug, is what makes a wait run long.
func waitUntil(_ timeout: Duration = .seconds(10), _ condition: @Sendable () async -> Bool) async -> Bool {
    let end = ContinuousClock.now + timeout * 6
    while ContinuousClock.now < end {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(10))
    }
    return await condition()
}

/// True once the peer has closed the socket and everything it sent has been read.
func drained(_ fd: Int32) -> Bool {
    var buffer = [UInt8](repeating: 0, count: 1 << 20)
    while true {
        let n = recv(fd, &buffer, buffer.count, MSG_DONTWAIT)
        if n == 0 { return true }
        if n < 0 { return false }
    }
}
