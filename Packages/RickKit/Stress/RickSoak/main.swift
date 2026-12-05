import Darwin
import Foundation
import RChat
import RCLI
import REngine
import RHome
import RMCP
import RStore

/// Headless stand-in for Rick.app, for the stress suite only. It never opens the GUI.
///   RickSoak serve                 an engine on RICK_HOME's socket, file database, scheduler running, every approval allowed; runs until stdin closes
///   RickSoak config-hammer KEY N   N edits of one settings.json key, to contend with other writers
///   RickSoak <rick arguments>      the real `rick` command line against that engine, never launching an app
let arguments = Array(CommandLine.arguments.dropFirst())
let home = RickHome.resolved()
precondition(!home.root.path.hasSuffix("/.rick"), "RickSoak refuses the real home")

struct Allow: ApprovalPresenter {
    func present(_ request: ApprovalRequest) async -> ApprovalDecision { .allowOnce }
}

struct Idle: ChatModel {
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelStreamEvent, Error> {
        AsyncThrowingStream { $0.yield(.textSnapshot("ok")); $0.yield(.stop(.endTurn)); $0.finish() }
    }
}

switch arguments.first {
case "serve":
    signal(SIGPIPE, SIG_IGN)
    try home.prepare()
    let database = try await RickDatabase.open(directory: home.data)
    let store = TaskStore(database: database)
    let settings = ConfigFile(url: home.settings, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
    settings.start()
    let approver = Approver(settings: settings, presenter: Allow(), audit: AuditStore(database: database), tasks: store, sessionPass: .declined)
    var host = EngineHost(store: store, approver: approver, audit: AuditStore(database: database), skills: SkillLibrary(directory: home.skills)) { job in
        PreparedTurn(model: Idle(), request: ModelRequest(messages: job.history + [.user(job.prompt)]))
    }
    host.agenda = AgendaStore(writer: database.writer)
    host.waits = WaitStore(database: database)
    host.sessions = SessionManager(database: database)
    let engine = Engine(host: host)
    let server = EngineServer(location: try SocketLocation.resolve(home: home), policy: .identifier(PeerPolicy.ownIdentifier() ?? "none"), backend: engine)
    try server.start()
    await engine.startScheduler()
    print("ready")
    fflush(stdout)
    await Task.detached { while readLine() != nil {} }.value
    server.stop()
    await engine.shutdown()
case "config-hammer":
    let key = arguments[1], count = Int(arguments[2]) ?? 0
    let file = ConfigFile(url: home.settings, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
    var failures = 0
    for index in 0..<count {
        do { try file.update { settings in if let spec = SettingsSchema.byKey[key], let next = try? spec.write(.int(index % 10_000), into: settings) { settings = next } } } catch { failures += 1 }
    }
    print("hammered \(count) failures \(failures)")
default:
    var env = CLIEnvironment.live()
    env.launchApp = { false }
    exit(await RickCLI.main(arguments, env: env))
}
