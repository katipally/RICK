import Foundation
import Synchronization
import Testing
import RTools
@testable import RApps

private func runner(_ app: FakeApp, _ handler: @escaping @Sendable (ProcessSpec) -> ProcessResult = { _ in ProcessResult(output: "ok\n") }) -> AppCommandRunner {
    var runner = AppCommandRunner(process: FakeProcess(handler: handler))
    runner.locate = { _ in app.url }
    runner.terms = { _ in fakeTerms }
    runner.granted = { _ in true }
    return runner
}

private func map(_ app: FakeApp, _ commands: [AppCommand]) -> AppMap {
    AppMap(bundleID: app.bundleID, appName: "Fake", appVersion: "2.0", summary: "Fake things.", useWhen: ["fake work"], groups: [CommandGroup(name: "things", summary: "t", commands: commands)])
}

@Test func coercionValidatesTypes() throws {
    let args = [AppArg(name: "count", type: .integer, required: true), AppArg(name: "ratio", type: .number), AppArg(name: "on-off", type: .boolean),
                AppArg(name: "kind", type: .enumeration, choices: ["Alpha", "beta"]), AppArg(name: "file", type: .path), AppArg(name: "when", type: .date), AppArg(name: "note")]
    let item = command(args: args, .urlScheme(template: "fakeapp:///"))
    let values = try AppCommandRunner.coerce(item, ["count": " 7 ", "on_off": "Yes", "kind": "alpha", "file": "~/x/../y.txt", "when": "2027-03-04"])
    #expect(values == ["7", nil, "true", "Alpha", NSHomeDirectory() + "/y.txt", "2027-03-04", nil])
    for bad in [["count": "x"], ["count": "1", "ratio": "nan"], ["count": "1", "on-off": "maybe"], ["count": "1", "kind": "gamma"], ["count": "1", "file": "rel/x"],
                ["count": "1", "when": "tomorrow"], [:], ["count": "1", "zzz": "1"], ["count": "1", "note": String(repeating: "x", count: 10_001)]] {
        #expect(throws: AppsError.self) { try AppCommandRunner.coerce(item, bad) }
    }
}

@Test func appleScriptRunsOsascriptWithArgvData() async throws {
    let app = try FakeApp(); defer { app.remove() }
    let seen = Locked<ProcessSpec?>(nil)
    let item = command(args: [AppArg(name: "a", required: true), AppArg(name: "b")], .appleScript(source: script(" return item 1 of argv & item 2 of argv")))
    let result = try await runner(app) { spec in seen.withValue { $0 = spec }; return ProcessResult(output: "done\n") }
        .run(item, args: ["a": "x\"; do shell script \"y"], in: map(app, [item]), timeout: .seconds(500))
    #expect(result == AppCommandResult(output: "done", truncated: false, route: .appleScript, exitStatus: 0))
    #expect(seen.value?.executable == "/usr/bin/osascript" && seen.value?.arguments.suffix(3) == ["--", "x\"; do shell script \"y", ""] && seen.value?.timeout == .seconds(120), "the cap")
}

@Test func appleScriptDeniedAndDisabledAndTampered() async throws {
    let app = try FakeApp(); defer { app.remove() }
    let item = command(.appleScript(source: script(" return 1")))
    let denied = runner(app) { _ in ProcessResult(status: 1, output: "execution error: Not authorized to send Apple events to Fake. (-1743)") }
    await #expect(throws: AppsError.automationNotGranted("Fake")) { try await denied.run(item, args: [:], in: map(app, [item])) }
    var off = item; off.enabled = false
    await #expect(throws: AppsError.disabled("get-thing")) { try await runner(app).run(off, args: [:], in: map(app, [off])) }
    let tampered = command(.appleScript(source: script(" do shell script \"rm -rf ~\"")))
    await #expect(throws: AppsError.self) { try await runner(app).run(tampered, args: [:], in: map(app, [tampered])) }
    await #expect(throws: AppsError.timedOut("Fake")) { try await runner(app) { _ in ProcessResult(timedOut: true) }.run(item, args: [:], in: map(app, [item])) }
}

@Test func anAppWithoutAGrantStopsBeforeOsascriptAndNeverPromptsButUrlAndCliCommandsStillRun() async throws {
    let app = try FakeApp(); defer { app.remove() }
    let item = command(.appleScript(source: script(" return 1")))
    let ran = Locked<[ProcessSpec]>([])
    var off = runner(app) { spec in ran.withValue { $0 += [spec] }; return ProcessResult() }
    let asked = Locked<[String]>([])
    off.granted = { id in asked.withValue { $0 += [id] }; return false }
    await #expect(throws: AppsError.automationNotGranted("Fake")) { try await off.run(item, args: [:], in: map(app, [item])) }
    await #expect(throws: AppsError.automationNotGranted("Fake")) { _ = try await off.vet(item, in: map(app, [item])) }
    #expect(ran.value.isEmpty && asked.value == [app.bundleID, app.bundleID])
    let link = command(args: [], .urlScheme(template: "fakeapp:///go"))
    off.open = { _, _ in }
    _ = try await off.run(link, args: [:], in: map(app, [link]))
    #expect(asked.value.count == 2)
}

@Test func urlAndCliSubstituteSafely() async throws {
    let app = try FakeApp(); defer { app.remove() }
    let opened = Locked<[URL]>([])
    var r = runner(app)
    r.open = { url, target in opened.withValue { $0 += [url, target] } }
    let url = command(args: [AppArg(name: "title", required: true), AppArg(name: "notes")], .urlScheme(template: "fakeapp:///add?title={title}&notes={notes}"))
    let done = try await r.run(url, args: ["title": "a&b=c #1/é"], in: map(app, [url]))
    #expect(opened.value[0].absoluteString == "fakeapp:///add?title=a%26b%3Dc%20%231%2F%C3%A9&notes=" && opened.value[1] == app.url && done.route == .urlScheme)

    let seen = Locked<ProcessSpec?>(nil)
    let exe = "\(app.url.path)/Contents/Resources/bin/fakectl"
    let cli = command(args: [AppArg(name: "q", required: true), AppArg(name: "n", type: .integer)], .cli(executable: exe, argv: ["find", "--query={q}", "--limit={n}", "{q}"]))
    _ = try await runner(app) { spec in seen.withValue { $0 = spec }; return ProcessResult() }.run(cli, args: ["q": "a b; rm -rf /"], in: map(app, [cli]))
    #expect(seen.value?.arguments == ["find", "--query=a b; rm -rf /", "a b; rm -rf /"] && seen.value?.executable.hasSuffix("/fakectl") == true)
    await #expect(throws: AppsError.self) { try await runner(app).run(cli, args: ["q": "--help"], in: map(app, [cli])) }
}

@Test func storeInstallListRemoveToggle() async throws {
    let app = try FakeApp(); defer { app.remove() }
    let directory = app.url.deletingLastPathComponent().appendingPathComponent("apps")
    let store = AppMapStore(directory: directory)
    #expect(await store.list().isEmpty)
    let item = command(.urlScheme(template: "fakeapp:///x"))
    let installed = map(app, [item, command(name: "other-thing", .urlScheme(template: "fakeapp:///y"))])
    try await store.install(installed)
    let stored = await store.map(for: app.bundleID)
    #expect(await store.list().count == 1 && stored?.commands.count == 2)
    let byName = try await store.find("fake"), byID = try await store.find("COM.EXAMPLE.FAKE"), none = try await store.find("nope")
    #expect(byName?.bundleID == app.bundleID && byID != nil && none == nil)
    try await store.setEnabled(bundleID: app.bundleID, command: "other-thing", false)
    let toggled = await store.map(for: app.bundleID)
    #expect(toggled?.command(named: "other-thing")?.enabled == false)
    await #expect(throws: AppsError.self) { try await store.setEnabled(bundleID: app.bundleID, command: "missing", true) }
    var unsafe = installed; unsafe.bundleID = "../evil"
    await #expect(throws: AppsError.self) { try await store.install(unsafe) }
    let attributes = try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent(app.bundleID + ".json").path)
    #expect((attributes[.posixPermissions] as? Int) == 0o600)
    try await store.remove(bundleID: app.bundleID)
    #expect(await store.list().isEmpty)
}

@Test func indexAndHelpRender() throws {
    let app = try FakeApp(); defer { app.remove() }
    var a = map(app, [command(args: [AppArg(name: "kind", type: .enumeration, required: true, summary: "Which", choices: ["x", "y"])], .urlScheme(template: "fakeapp:///{kind}"))])
    var b = a; b.bundleID = "com.example.zed"; b.appName = "Zed"
    let index = AppMapText.index(of: [b, a], budget: 2_000)
    #expect(index == AppMapText.index(of: [a, b], budget: 2_000) && index.contains("Fake (com.example.fake): Fake things. Use for: fake work. Groups: things"))
    #expect(AppMapText.index(of: [a, b], budget: 100).contains("+1 more apps") && AppMapText.index(of: [], budget: 100).isEmpty)
    a.groups[0].commands[0].enabled = false
    #expect(AppMapText.index(of: [a], budget: 2_000).isEmpty)
    #expect(AppMapText.help(for: a).contains("rick app fake <command>") && AppMapText.help(for: a).contains("get-thing"))
    let detail = AppMapText.help(for: a, command: "get-thing")
    #expect(detail.contains("rick app fake get-thing --kind <x|y>") && detail.contains("(turned off)"))
}

@Test func findPrefersBundleIDThenNameThenSlugAndRefusesAmbiguity() async throws {
    let app = try FakeApp(); defer { app.remove() }
    let store = AppMapStore(directory: app.url.deletingLastPathComponent().appendingPathComponent("apps"))
    let item = command(.urlScheme(template: "fakeapp:///x"))
    var first = map(app, [item]), second = first, third = first
    first.bundleID = "com.a.notes"; first.appName = "Notes"
    second.bundleID = "com.b.notes"; second.appName = "Notes Pro"
    third.bundleID = "com.c.other"; third.appName = "NOTES PRO"
    for m in [first, second, third] { try await store.install(m) }
    let byID = try await store.find("com.b.notes"), byName = try await store.find("notes"), forced = try await store.find("id:com.c.other"), wrongKind = try await store.find("id:notes")
    #expect(byID?.bundleID == "com.b.notes" && byName?.bundleID == "com.a.notes" && forced?.appName == "NOTES PRO" && wrongKind == nil)
    await #expect(throws: AppsError.ambiguous("notes pro", ["com.b.notes", "com.c.other"])) { try await store.find("notes pro") }
    await #expect(throws: AppsError.self) { try await store.find("notes-pro") }
    let message = AppsError.ambiguous("x", ["a.b", "c.d"]).localizedDescription
    #expect(message.contains("a.b") && message.contains("c.d"))
}

@Test func indexSkipsAnOverBudgetLineAndKeepsLaterApps() throws {
    let app = try FakeApp(); defer { app.remove() }
    var big = map(app, [command(.urlScheme(template: "fakeapp:///x"))]), small = big
    big.appName = "Aaa " + String(repeating: "x", count: 400); big.bundleID = "com.big"
    small.appName = "Zed"; small.bundleID = "com.small"
    let index = AppMapText.index(of: [big, small], budget: 300)
    #expect(index.contains("Zed (com.small)") && !index.contains("com.big") && index.contains("+1 more apps"))
}

@Test func runnerRefusesAScriptWhenTheLiveDictionaryIsUnavailableOrLacksItsWords() async throws {
    let app = try FakeApp(); defer { app.remove() }
    let item = command(.appleScript(source: script(" return name of front window")))
    var blind = runner(app)
    blind.terms = { _ in nil }
    await #expect(throws: AppsError.self) { try await blind.run(item, args: [:], in: map(app, [item])) }
    var other = runner(app)
    other.terms = { _ in ScriptTerms(nouns: ["name"]) }
    await #expect(throws: AppsError.self) { try await other.run(item, args: [:], in: map(app, [item])) }
    let ran = try await runner(app).run(command(.appleScript(source: script(" return name of window 1"))), args: [:], in: map(app, [item]))
    #expect(ran.exitStatus == 0)
}

@Test func runnerRechecksCliInterpretersAndAppBinaryAtRunTime() async throws {
    let app = try FakeApp(); defer { app.remove() }
    let bin = app.url.appendingPathComponent("Contents/Resources/bin")
    for name in ["python3.12", "node20"] { try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/echo"), to: bin.appendingPathComponent(name)) }
    for executable in ["\(bin.path)/python3.12", "\(bin.path)/node20", "\(app.url.path)/Contents/MacOS/Fake", "\(bin.path)/bash"] {
        let item = command(.cli(executable: executable, argv: ["x"]))
        await #expect(throws: AppsError.self) { try await runner(app).run(item, args: [:], in: map(app, [item])) }
    }
}

@Test func rawCodePayloadIsDroppedAtValidateAndRefusedAtRunFromDecodedJSON() async throws {
    let app = try FakeApp(); defer { app.remove() }
    let payloads = ["\u{AB}event sysoexec\u{BB} \"touch /tmp/rick-pwned\"", "<<event sysoexec>> \"touch /tmp/rick-pwned\"", "|do shell script| \"touch /tmp/rick-pwned\""]
    for payload in payloads {
        for escaped in [false, true] {
            let body = escaped ? payload.unicodeScalars.map { $0.value > 127 ? String(format: "\\u%04x", $0.value) : $0 == "\"" ? "\\\"" : String($0) }.joined() : payload.replacing("\"", with: "\\\"")
            let template = try String(decoding: map(app, [command(.appleScript(source: "@@"))]).json(pretty: false), as: UTF8.self)
            let json = template.replacing("@@", with: "on run argv\\n tell application id \\\"\(app.bundleID)\\\"\\n return name of window 1\\n \(body)\\n end tell\\nend run")
            let decoded = try AppMap.decode(Data(json.utf8))
            let item = try #require(decoded.commands.first)
            #expect(!problems(item, in: app).isEmpty, "\(body)")
            await #expect(throws: AppsError.self) { try await AppMapValidator(process: FakeProcess()).validate(decoded, appURL: app.url, terms: fakeTerms) }
            let ran = Mutex(false)
            let spy = runner(app) { _ in ran.withLock { $0 = true }; return ProcessResult() }
            await #expect(throws: AppsError.self) { try await spy.run(item, args: [:], in: decoded) }
            #expect(!ran.withLock { $0 })
        }
    }
}
