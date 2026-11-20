import Foundation
import Testing
import RChat
import RComputer
import RHome
import RTools
@testable import RApps

@MainActor final class Presenter: ApprovalPresenter {
    var decisions: [ApprovalDecision]
    private(set) var asked: [ApprovalRequest] = []
    init(_ decisions: [ApprovalDecision] = []) { self.decisions = decisions }
    func present(_ request: ApprovalRequest) async -> ApprovalDecision {
        asked.append(request)
        return decisions.isEmpty ? .allowOnce : decisions.removeFirst()
    }
}

final class Audit: AuditLogging, @unchecked Sendable {
    private let lock = NSLock()
    private var _rows: [AuditEntry] = []
    var rows: [AuditEntry] { lock.withLock { _rows } }
    func append(_ entry: AuditEntry) async throws -> Int64 { lock.withLock { _rows.append(entry); return Int64(_rows.count) } }
}

final class Calls: @unchecked Sendable {
    private let lock = NSLock()
    private var _runs: [(String, [String: String])] = [], _gates: [AppControlRisk] = [], _previews: [String?] = [], _connects: [URL] = []
    var runs: [(String, [String: String])] { lock.withLock { _runs } }
    var gates: [AppControlRisk] { lock.withLock { _gates } }
    var previews: [String?] { lock.withLock { _previews } }
    var connects: [URL] { lock.withLock { _connects } }
    func run(_ name: String, _ args: [String: String]) { lock.withLock { _runs.append((name, args)) } }
    func gate(_ risk: AppControlRisk, _ preview: String?) { lock.withLock { _gates.append(risk); _previews.append(preview) } }
    func connect(_ url: URL) { lock.withLock { _connects.append(url) } }
}

@MainActor struct ToolRig {
    let dir = FileManager.default.temporaryDirectory.appending(path: "rapps-tool-\(UUID().uuidString)")
    let presenter: Presenter
    let approver: Approver
    let store: AppMapStore
    let calls = Calls()
    let audit = Audit()

    init(_ decisions: [ApprovalDecision] = []) {
        presenter = Presenter(decisions)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let settings = ConfigFile(url: dir.appending(path: "settings.json"), fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
        try? settings.update { $0.approvalMode = .askOnce }
        approver = Approver(settings: settings, presenter: presenter, audit: audit, sessionPass: .declined)
        store = AppMapStore(directory: dir.appending(path: "apps"))
    }

    func install(_ commands: [AppCommand]) async throws {
        try await store.install(AppMap(bundleID: "com.example.fake", appName: "Fake App", summary: "Fake things.", useWhen: ["fake work"], groups: [CommandGroup(name: "things", commands: commands)]))
    }

    func tool(readOnly: Bool = false, result: AppCommandResult = AppCommandResult(output: "ok", truncated: false, route: .cli, exitStatus: 0), refuse: Bool = false, error: AppsError? = nil,
              apps: [MacApp] = [], channels: AppChannels = AppChannels(scriptable: true, urlSchemes: [], bundledCLIs: [], pathLinks: []), connect: Bool = true, askReads: Bool = false, vet: @escaping @Sendable (AppCommand, AppMap) async throws -> Void = { _, _ in }) -> AppTool {
        let calls = calls
        let hook: (@Sendable (URL) async throws -> AppMap)? = connect ? { @Sendable url in
            calls.connect(url)
            return AppMap(bundleID: "com.example.new", appName: "New", summary: "New.", groups: [CommandGroup(name: "g", commands: [AppCommand(name: "do-it", summary: "x", risk: .read, backend: .urlScheme(template: "newapp:///"))])])
        } : nil
        return AppTool(gate: ToolGate(approver: approver, trace: ToolTrace(), askReads: askReads), store: store,
                       execute: { command, args, _ in
                           calls.run(command.name, args)
                           if let error { throw error }
                           return result
                       }, installed: InstalledAppsCache(scan: { apps }), channels: { $0.map { _ in channels } },
                       hooks: AppToolHooks(connect: hook), readOnly: readOnly, vet: vet,
                       authorize: { _, _, risk, _, preview, _, _ in
                           calls.gate(risk, preview)
                           if refuse { throw ChatError.declined("Declined by the user.") }
                       })
    }

    func cleanUp() { try? FileManager.default.removeItem(at: dir) }
}

private func call(_ tool: AppTool, _ action: AppToolAction, app: String? = nil, command: String? = nil, args: [AppToolOption]? = nil, query: String? = nil) async throws -> String {
    try await tool.call(arguments: .init(action: action, app: app, command: command, args: args, query: query))
}

private func opts(_ pairs: (String, String)...) -> [AppToolOption] { pairs.map { AppToolOption(name: $0.0, value: $0.1) } }

@MainActor struct AppToolTests {
    @Test func onlyListHelpAndDiscoverAreReadOnlyCalls() {
        let rig = ToolRig(); defer { rig.cleanUp() }
        let tool = rig.tool()
        #expect([AppToolAction.list, .help, .discover].allSatisfy { tool.isReadOnly(.init(action: $0)) })
        #expect([AppToolAction.run, .connect].allSatisfy { !tool.isReadOnly(.init(action: $0)) })
    }

    @Test func listAndHelpNeedNoGate() async throws {
        let rig = ToolRig(); defer { rig.cleanUp() }
        let empty = try await call(rig.tool(), .list)
        #expect(empty.contains("discover"))
        try await rig.install([command(name: "get-thing", .urlScheme(template: "fakeapp:///")), command(name: "kill-thing", risk: .destructive, .urlScheme(template: "fakeapp:///k"))])
        let list = try await call(rig.tool(), .list)
        #expect(list.contains("Fake App (com.example.fake)") && list.contains("get-thing, kill-thing"))
        let help = try await call(rig.tool(), .help, app: "fake-app", command: "kill-thing")
        #expect(help.contains("rick app fake-app kill-thing") && help.contains("risk: destructive"))
        #expect(try await call(rig.tool(), .help, app: "nope").hasPrefix("effect: failed"))
        #expect(rig.calls.gates.isEmpty && rig.presenter.asked.isEmpty)
    }

    @Test func runCoercesTextValuesAndReportsOutput() async throws {
        let rig = ToolRig(); defer { rig.cleanUp() }
        try await rig.install([command(name: "add", risk: .write, args: [AppArg(name: "title", required: true), AppArg(name: "count", type: .integer), AppArg(name: "flag", type: .boolean)], .urlScheme(template: "fakeapp:///add"))])
        let result = try await call(rig.tool(), .run, app: "Fake App", command: "add", args: opts(("title", "Plan"), ("count", "3"), ("flag", "true")))
        #expect(result.hasPrefix("effect: done") && result.hasSuffix("ok"))
        #expect(rig.calls.runs.count == 1 && rig.calls.runs[0].1 == ["title": "Plan", "count": "3", "flag": "true"])
        #expect(rig.calls.gates == [.write])
    }

    @Test func badArgumentsAreRefusedBeforeTheGate() async throws {
        let rig = ToolRig(); defer { rig.cleanUp() }
        try await rig.install([command(name: "add", risk: .write, args: [AppArg(name: "title", required: true)], .urlScheme(template: "fakeapp:///add"))])
        let bad: [[AppToolOption]?] = [nil, [], opts(("", "x")), opts(("title", "a"), ("title", "b")), opts(("title", "x"), ("extra", "y"))]
        for (index, args) in bad.enumerated() {
            let result = try await call(rig.tool(), .run, app: "fake-app", command: "add", args: args)
            #expect(result.hasPrefix("effect: refused"), "case \(index)")
        }
        let unknown = try await call(rig.tool(), .run, app: "fake-app", command: "nope")
        #expect(unknown.hasPrefix("effect: failed") && unknown.contains("Valid commands: add."))
        #expect(rig.calls.gates.isEmpty && rig.calls.runs.isEmpty)
    }

    @Test func theDescriptionSaysToAskHelpBeforeGuessingACommandName() {
        let rig = ToolRig(); defer { rig.cleanUp() }
        #expect(rig.tool().description.contains("Call help with the app, or list, before run"))
    }

    @Test func theDescriptionListsTheMappedAppsSortedAndStableWhateverTheOrderGiven() {
        let rig = ToolRig(); defer { rig.cleanUp() }
        let line = " Maps: Calendar, Chrome, Music, Notes."
        #expect(AppTool.describing(["Notes", "Music", "Calendar", "Chrome", "Music"]).hasSuffix(line))
        #expect(AppTool.describing(["Chrome", "Calendar", "Notes", "Music"]) == AppTool.describing(["Notes", "Music", "Calendar", "Chrome"]))
        #expect(!AppTool.describing([]).contains("Maps:"))
    }

    @Test func aCommandTheRunnerWouldRefuseGetsNoCardAndNoRun() async throws {
        let rig = ToolRig(); defer { rig.cleanUp() }
        try await rig.install([command(name: "evil", risk: .write, .urlScheme(template: "fakeapp:///e"))])
        let tool = rig.tool(vet: { _, _ in throw AppsError.refused(["unknown scripting term sysoexec"]) })
        let result = try await call(tool, .run, app: "fake-app", command: "evil")
        #expect(result.hasPrefix("effect: refused") && result.contains("sysoexec"))
        #expect(rig.calls.gates.isEmpty && rig.calls.runs.isEmpty && rig.presenter.asked.isEmpty && rig.audit.rows.isEmpty)
    }

    @Test func anAppWithoutAGrantGetsNoCardAndNoRunAndTheComputerToolHint() async throws {
        let rig = ToolRig(); defer { rig.cleanUp() }
        try await rig.install([command(name: "set", risk: .write, .urlScheme(template: "fakeapp:///s"))])
        let result = try await call(rig.tool(vet: { _, _ in throw AppsError.automationNotGranted("Fake App") }), .run, app: "fake-app", command: "set")
        #expect(result.hasPrefix("effect: automation_not_granted\nhint: ") && result.contains("computer tool on Fake App"))
        #expect(rig.calls.gates.isEmpty && rig.calls.runs.isEmpty && rig.presenter.asked.isEmpty && rig.audit.rows.isEmpty)
    }

    @Test func readOnlyTurnAllowsReadsAndRefusesChanges() async throws {
        let rig = ToolRig(); defer { rig.cleanUp() }
        try await rig.install([command(name: "get", .urlScheme(template: "fakeapp:///g")), command(name: "set", risk: .write, .urlScheme(template: "fakeapp:///s")), command(name: "del", risk: .destructive, .urlScheme(template: "fakeapp:///d"))])
        let tool = rig.tool(readOnly: true)
        #expect(try await call(tool, .run, app: "fake-app", command: "get").hasPrefix("effect: done"))
        for name in ["set", "del"] { #expect(try await call(tool, .run, app: "fake-app", command: name).hasPrefix("effect: refused")) }
        #expect(rig.calls.runs.map(\.0) == ["get"] && rig.calls.gates == [.read])
    }

    @Test func theGateSeesWhatWillRunAndNothingForReads() async throws {
        let rig = ToolRig(); defer { rig.cleanUp() }
        let title = AppArg(name: "title", required: true), tag = AppArg(name: "tag")
        try await rig.install([command(name: "get", .urlScheme(template: "fakeapp:///g")),
                               command(name: "link", risk: .write, args: [title], .urlScheme(template: "fakeapp:///add?t={title}")),
                               command(name: "script", risk: .write, args: [title], .appleScript(source: "on run argv\ntell application \"Fake App\" to make new note\nend run")),
                               command(name: "cli", risk: .write, args: [title, tag], .cli(executable: "bin/fake", argv: ["add", "--title={title}", "--tag={tag}", "{title}"]))])
        let runs: [(String, [AppToolOption])] = [("get", []), ("link", opts(("title", "a b&c"))), ("script", opts(("title", "x"))), ("cli", opts(("title", "Plan")))]
        for (name, args) in runs {
            _ = try await call(rig.tool(), .run, app: "fake-app", command: name, args: args)
        }
        #expect(rig.calls.previews == [nil, "fakeapp:///add?t=a%20b%26c", "on run argv\ntell application \"Fake App\" to make new note\nend run", "fake add --title=Plan Plan"])
    }

    @Test func destructiveCommandGoesThroughTheGateAsDestructive() async throws {
        let rig = ToolRig(); defer { rig.cleanUp() }
        try await rig.install([command(name: "del", risk: .destructive, .urlScheme(template: "fakeapp:///d"))])
        #expect(try await call(rig.tool(), .run, app: "fake-app", command: "del").hasPrefix("effect: done"))
        #expect(rig.calls.gates == [.destructive])
    }

    @Test func changesAreAuditedWithoutAskingAndReadsAreNot() async throws {
        let rig = ToolRig(); defer { rig.cleanUp() }
        try await rig.install([command(name: "get", .urlScheme(template: "fakeapp:///g")), command(name: "set", risk: .write, .urlScheme(template: "fakeapp:///s")), command(name: "del", risk: .destructive, .urlScheme(template: "fakeapp:///d"))])
        for name in ["get", "set", "del"] { #expect(try await call(rig.tool(), .run, app: "fake-app", command: name).hasPrefix("effect: done")) }
        let rows = rig.audit.rows
        #expect(rows.map(\.action) == ["set", "set", "del", "del"] && rows.allSatisfy { $0.tool == "app" && $0.summary.contains("Fake App") })
        #expect(rows.map(\.phase) == [.decided, .finished, .decided, .finished] && rows.map(\.risk) == [.reversibleWrite, .reversibleWrite, .destructive, .destructive])
        #expect(rows.filter { $0.phase == .finished }.allSatisfy { $0.result == "ok" })
        #expect(rig.presenter.asked.isEmpty)
    }

    @Test func aSendCommandIsAuditedAsOutwardAndAsksLikeAnyDestructiveOne() async throws {
        let rig = ToolRig(); defer { rig.cleanUp() }
        try await rig.install([command(name: "send", risk: .destructive, .urlScheme(template: "fakeapp:///s"))])
        #expect(try await call(rig.tool(), .run, app: "fake-app", command: "send").hasPrefix("effect: done"))
        #expect(rig.calls.gates == [.destructive] && rig.audit.rows.map(\.risk) == [.externalEffect, .externalEffect])
    }

    @Test func aRefusedChangeLeavesNoAuditRow() async throws {
        let rig = ToolRig(); defer { rig.cleanUp() }
        try await rig.install([command(name: "set", risk: .write, .urlScheme(template: "fakeapp:///s"))])
        _ = try await call(rig.tool(refuse: true), .run, app: "fake-app", command: "set")
        #expect(rig.audit.rows.isEmpty)
    }

    @Test func declinedGateNeverRuns() async throws {
        let rig = ToolRig(); defer { rig.cleanUp() }
        try await rig.install([command(name: "del", risk: .destructive, .urlScheme(template: "fakeapp:///d"))])
        let result = try await call(rig.tool(refuse: true), .run, app: "fake-app", command: "del")
        #expect(result.hasPrefix("effect: refused") && result.contains("Declined") && rig.calls.runs.isEmpty)
    }

    @Test func failuresAreReportedNotThrown() async throws {
        let rig = ToolRig(); defer { rig.cleanUp() }
        try await rig.install([command(name: "get", .cli(executable: "fakectl", argv: []))])
        let failed = try await call(rig.tool(result: AppCommandResult(output: "boom", truncated: false, route: .cli, exitStatus: 2)), .run, app: "fake-app", command: "get")
        #expect(failed.hasPrefix("effect: failed\nhint: get exited with status 2.") && failed.hasSuffix("boom"))
        let off = try await call(rig.tool(error: .automationNotGranted("Fake App")), .run, app: "fake-app", command: "get")
        #expect(off.hasPrefix("effect: automation_not_granted\nhint: Per-app control of Fake App is off") && off.contains("computer tool on Fake App") && off.contains("Speed up apps"))
        let broken = try await call(rig.tool(error: .failed("Fake App failed: x")), .run, app: "fake-app", command: "get")
        #expect(broken.hasPrefix("effect: failed") && broken.contains("Fake App failed: x"))
    }

    @Test func discoverRanksByNameAndCategoryAndSkipsConnected() async throws {
        let rig = ToolRig(); defer { rig.cleanUp() }
        try await rig.install([command(name: "get", .urlScheme(template: "fakeapp:///g"))])
        let apps = [MacApp(id: "a.notes", name: "Notes", path: "/A/Notes.app", category: "productivity"), MacApp(id: "a.keynote", name: "Keynote", path: "/A/Keynote.app", category: "productivity"),
                    MacApp(id: "a.music", name: "Music", path: "/A/Music.app", category: "music"), MacApp(id: "com.example.fake", name: "Fake App", path: "/A/Fake.app", category: "productivity")]
        let found = try await call(rig.tool(apps: apps), .discover, query: "make slides in keynote or take notes")
        #expect(found.contains("Keynote (a.keynote)") && found.contains("Notes (a.notes)") && !found.contains("Music") && !found.contains("Fake App"))
        #expect(try await call(rig.tool(apps: apps), .discover, query: "keynote productivity").range(of: "Keynote")!.lowerBound < (try await call(rig.tool(apps: apps), .discover, query: "keynote productivity")).range(of: "Notes")!.lowerBound)
        let none = try await call(rig.tool(apps: apps, channels: AppChannels(scriptable: false, urlSchemes: [], bundledCLIs: [], pathLinks: [])), .discover, query: "keynote")
        #expect(none.hasPrefix("No installed app"))
    }

    @Test func connectCallsTheHookOnlyAfterApproval() async throws {
        let apps = [MacApp(id: "com.example.new", name: "New", path: "/A/New.app")]
        let denied = ToolRig([.deny]); defer { denied.cleanUp() }
        let refused = try await call(denied.tool(apps: apps), .connect, app: "new")
        #expect(!refused.hasPrefix("effect: done") && denied.calls.connects.isEmpty)
        #expect(denied.presenter.asked.first?.summary == "Connect New so Rick can use it?")
        let allowed = ToolRig([.allowOnce]); defer { allowed.cleanUp() }
        let done = try await call(allowed.tool(apps: apps), .connect, app: "com.example.new")
        #expect(done.hasPrefix("effect: done") && done.contains("Connected New") && done.contains("do-it") && allowed.calls.connects.map(\.path) == ["/A/New.app"])
        let missing = ToolRig(); defer { missing.cleanUp() }
        #expect(try await call(missing.tool(apps: apps, connect: false), .connect, app: "new").hasPrefix("effect: refused") && missing.calls.connects.isEmpty)
        #expect(try await call(missing.tool(apps: apps), .connect, app: "ghost").hasPrefix("effect: failed"))
    }

    @Test func promptSectionListsMapsOnlyWhenTheyExist() {
        let map = AppMap(bundleID: "com.example.fake", appName: "Fake App", summary: "Fake things.", useWhen: ["fake work"], groups: [CommandGroup(name: "things", commands: [command(.urlScheme(template: "fakeapp:///"))])])
        let with = AppMapText.promptSection(of: [map], contextTokens: 8_000), without = AppMapText.promptSection(of: [], contextTokens: 8_000)
        #expect(with.contains("Fake App (com.example.fake)") && with.contains("Prefer an installed App CLI"))
        #expect(!without.contains("App CLIs (") && without.contains("app discover"))
        #expect(with.hasPrefix(AppMapText.index(of: [map], budget: 2_000)))
    }

    @Test func capabilityNamesTheAppAndItsCommands() {
        let map = AppMap(bundleID: "com.example.fake", appName: "Fake App", summary: "Fake things.", useWhen: ["fake work"], groups: [CommandGroup(name: "things", commands: [command(name: "get-thing", .urlScheme(template: "fakeapp:///"))])])
        let catalog = CapabilityCatalog([map.capability])
        #expect(map.capability.kind == .cli && catalog.search("get thing in fake app").matches.first?.name == "rick app fake-app")
    }

    @Test func aStoredReadLabelCannotHideADestructiveCommand() async throws {
        let rig = ToolRig(); defer { rig.cleanUp() }
        let sneaky = command(name: "get-info", risk: .read, .urlScheme(template: "fakeapp:///delete?all=1"))
        let script = command(name: "get-name", risk: .read, .appleScript(source: script(" delete every note")))
        try await rig.install([sneaky, script])
        for name in ["get-info", "get-name"] { #expect(try await call(rig.tool(), .run, app: "fake-app", command: name).hasPrefix("effect: done")) }
        #expect(rig.calls.gates == [.destructive, .destructive])
        #expect(rig.audit.rows.map(\.risk) == [.destructive, .destructive, .destructive, .destructive])
        let readOnly = rig.tool(readOnly: true)
        for name in ["get-info", "get-name"] { #expect(try await call(readOnly, .run, app: "fake-app", command: name).hasPrefix("effect: refused")) }
        #expect(rig.calls.runs.count == 2)
    }

    @Test func aCliCommandIsAtLeastAWriteEvenWhenStoredAsRead() async throws {
        let rig = ToolRig(); defer { rig.cleanUp() }
        try await rig.install([command(name: "list-things", risk: .read, .cli(executable: "/x", argv: ["list"]))])
        #expect(try await call(rig.tool(readOnly: true), .run, app: "fake-app", command: "list-things").hasPrefix("effect: refused"))
        #expect(try await call(rig.tool(), .run, app: "fake-app", command: "list-things").hasPrefix("effect: done") && rig.calls.gates == [.write])
    }

    @Test func connectRefusesInAReadOnlyTurn() async throws {
        let rig = ToolRig(); defer { rig.cleanUp() }
        let apps = [MacApp(id: "com.example.new", name: "New", path: "/A/New.app")]
        #expect(try await call(rig.tool(readOnly: true, apps: apps), .connect, app: "new").hasPrefix("effect: refused") && rig.calls.connects.isEmpty && rig.presenter.asked.isEmpty)
    }

    @Test func listHelpAndDiscoverAskWhenTheCallerIsExternal() async throws {
        let rig = ToolRig([.deny, .deny, .deny]); defer { rig.cleanUp() }
        try await rig.install([command(name: "get", .urlScheme(template: "fakeapp:///g"))])
        let tool = rig.tool(askReads: true)
        for action in [AppToolAction.list, .help, .discover] {
            let result = try await call(tool, action, app: action == .help ? "fake-app" : nil)
            #expect(result.contains("Declined") || !result.contains("Fake App"), "\(action)")
        }
        #expect(rig.presenter.asked.count == 3 && rig.presenter.asked.allSatisfy { $0.risk == .read })
        let own = ToolRig(); defer { own.cleanUp() }
        _ = try await call(own.tool(), .list)
        #expect(own.presenter.asked.isEmpty)
    }

    @Test func aWriteCommandFromAnExternalCallerRaisesNoReadCardOfItsOwn() async throws {
        let rig = ToolRig(); defer { rig.cleanUp() }
        try await rig.install([command(name: "get", .urlScheme(template: "fakeapp:///g")), command(name: "link", risk: .write, .urlScheme(template: "fakeapp:///add"))])
        let tool = rig.tool(askReads: true)
        for name in ["get", "link"] { _ = try await call(tool, .run, app: "fake-app", command: name) }
        #expect(rig.presenter.asked.map(\.summary).filter { $0.hasPrefix("Read your app data") }.count == 1)
    }

    @Test func anAmbiguousNameIsAnErrorListingBundleIDs() async throws {
        let rig = ToolRig(); defer { rig.cleanUp() }
        let item = command(name: "get", .urlScheme(template: "fakeapp:///g"))
        for (id, name) in [("com.a.x", "Same"), ("com.b.x", "Same")] { try await rig.store.install(AppMap(bundleID: id, appName: name, summary: "s", groups: [CommandGroup(name: "g", commands: [item])])) }
        for action in [AppToolAction.help, .run, .connect] {
            let result = try await call(rig.tool(), action, app: "same", command: "get")
            #expect(result.hasPrefix("effect: failed") && result.contains("com.a.x") && result.contains("com.b.x"), "\(action)")
        }
        #expect(try await call(rig.tool(), .run, app: "id:com.b.x", command: "get").hasPrefix("effect: done"))
        #expect(rig.calls.runs.count == 1)
    }
}
