import AppKit
import Foundation
import Testing
import RTools
@testable import RApps

struct FakeProcess: ProcessRunning {
    var handler: @Sendable (ProcessSpec) -> ProcessResult = { _ in ProcessResult() }
    func run(_ spec: ProcessSpec) async throws -> ProcessResult { handler(spec) }
}

/// A bundle on disk with just enough for the checks: Info.plist, a bundled CLI, and links that leave the bundle.
struct FakeApp {
    let url: URL
    let bundleID = "com.example.fake"
    init() throws {
        url = FileManager.default.temporaryDirectory.appendingPathComponent("rapps-\(UUID().uuidString)/Fake.app", isDirectory: true)
        let bin = url.appendingPathComponent("Contents/Resources/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let plist: [String: Any] = ["CFBundleIdentifier": bundleID, "CFBundleName": "Fake", "CFBundleExecutable": "Fake", "CFBundleShortVersionString": "2.0", "NSAppleScriptEnabled": true,
                                    "CFBundleURLTypes": [["CFBundleURLSchemes": ["fakeapp"]]]]
        try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0).write(to: url.appendingPathComponent("Contents/Info.plist"))
        let macOS = url.appendingPathComponent("Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        for file in [bin.appendingPathComponent("fakectl"), macOS.appendingPathComponent("Fake")] { try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/echo"), to: file) }
        let shell = bin.appendingPathComponent("bash")
        try "#!/bin/sh\necho \"$@\"\n".write(to: shell, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shell.path)
        try FileManager.default.createSymbolicLink(at: bin.appendingPathComponent("evil"), withDestinationURL: URL(fileURLWithPath: "/bin/ls"))
    }
    func remove() { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
}

func script(_ body: String, id: String = "com.example.fake") -> String {
    "on run argv\n tell application id \"\(id)\"\n\(body)\n end tell\nend run"
}

func command(name: String = "get-thing", risk: AppRisk = .read, args: [AppArg] = [], _ backend: AppBackend) -> AppCommand {
    AppCommand(name: name, summary: "s", risk: risk, args: args, backend: backend)
}

/// What the fake app's dictionary offers: a few nouns, and `make` and `delete` as verbs.
let fakeTerms = ScriptTerms(nouns: ["name", "window", "document", "note", "item"], verbs: ["make", "delete", "close"])

func problems(_ command: AppCommand, in app: FakeApp, terms: ScriptTerms = fakeTerms) -> [String] {
    AppMapValidator.problems(in: command, bundleID: app.bundleID, appURL: app.url, terms: terms)
}

@Test func schemaRoundTripAndLenientDecode() throws {
    let map = AppMap(bundleID: "com.example.fake", appName: "Fake", appVersion: "2.0", generatedAt: Date(timeIntervalSince1970: 1_800_000_000), summary: "s", useWhen: ["a"], groups: [
        CommandGroup(name: "things", commands: [
            command(name: "a-b", args: [AppArg(name: "kind", type: .enumeration, required: true, choices: ["x", "y"])], .appleScript(source: "s")),
            command(name: "c", .urlScheme(template: "fakeapp:///x")), command(name: "d", .cli(executable: "/x", argv: ["--a={b}"]))])])
    #expect(try AppMap.decode(map.json()) == map)
    let loose = #"{"name":"n","risk":"read","backend":{"kind":"urlScheme","template":"fakeapp:///"},"args":[{"name":"q"}]}"#
    let decoded = try JSONDecoder().decode(AppCommand.self, from: Data(loose.utf8))
    #expect(decoded.enabled && decoded.args[0].type == .string && !decoded.args[0].required)
    #expect(throws: (any Error).self) { try JSONDecoder().decode(AppBackend.self, from: Data(#"{"kind":"shell"}"#.utf8)) }
}

@Test func validatorRejectsInjection() throws {
    let app = try FakeApp(); defer { app.remove() }
    let bad: [AppCommand] = [
        command(.appleScript(source: script(" do shell script \"ls\""))),
        command(.appleScript(source: script(" tell application \"System Events\" to keystroke \"a\""))),
        command(.appleScript(source: script(" activate"))),
        command(.appleScript(source: script(" return 1", id: "com.apple.finder"))),
        command(.appleScript(source: "on run argv\n tell application \"Finder\" to return 1\nend run")),
        command(.appleScript(source: "on run argv\n return 1\nend run")),
        command(.appleScript(source: "return 1")),
        command(args: [AppArg(name: "q")], .appleScript(source: script(" return \"{q}\" & item 1 of argv"))),
        command(args: [AppArg(name: "q")], .appleScript(source: script(" return item 2 of argv"))),
        command(.urlScheme(template: "other:///x")),
        command(.urlScheme(template: "https://example.com")),
        command(.urlScheme(template: "fakeapp:///x?q={nope}")),
        command(.cli(executable: "/bin/ls", argv: [])),
        command(.cli(executable: "\(app.url.path)/Contents/Resources/bin/evil", argv: [])),
        command(.cli(executable: "\(app.url.path)/Contents/Resources/bin/bash", argv: ["-c", "ls"])),
        command(args: [AppArg(name: "a"), AppArg(name: "b")], .cli(executable: "\(app.url.path)/Contents/Resources/bin/fakectl", argv: ["{a}{b}"])),
        command(args: [AppArg(name: "a")], .cli(executable: "\(app.url.path)/Contents/Resources/bin/fakectl", argv: ["x{a}"])),
        command(name: "Bad_Name", .urlScheme(template: "fakeapp:///x")),
    ]
    for item in bad { #expect(!problems(item, in: app).isEmpty, "\(item.name) \(item.backend)") }
    let good: [AppCommand] = [
        command(args: [AppArg(name: "q", required: true)], .appleScript(source: script(" return item 1 of argv"))),
        command(args: [AppArg(name: "q")], .urlScheme(template: "fakeapp:///add?q={q}")),
        command(args: [AppArg(name: "q")], .cli(executable: "\(app.url.path)/Contents/Resources/bin/fakectl", argv: ["run", "--query={q}", "{q}"])),
    ]
    for item in good { #expect(problems(item, in: app) == [], "\(item.backend)") }
}

@Test func riskEscalation() {
    let read = { (name: String, body: String) in AppMapValidator.risk(of: command(name: name, .appleScript(source: script(body)))) }
    #expect(read("get-thing", " return name of front window") == .read)
    #expect(read("get-thing", " set x to name of front window\n return x") == .read)
    #expect(read("get-thing", " return (count of items) is not empty") == .read)
    #expect(read("get-thing", " set name of front window to \"x\"") == .write)
    #expect(read("get-thing", " make new document") == .write)
    #expect(read("get-thing", " delete every item") == .destructive)
    #expect(read("send-note", " return 1") == .read)
    #expect(AppMapValidator.risk(of: command(name: "send-note", .urlScheme(template: "fakeapp:///x"))) == .destructive)
    #expect(AppMapValidator.risk(of: command(name: "quit-app", risk: .write, .appleScript(source: script(" return 1")))) == .destructive)
    #expect(AppMapValidator.risk(of: command(name: "x", risk: .write, .urlScheme(template: "fakeapp:///a?b={c}"))) == .write)
    #expect(AppMapValidator.risk(of: command(name: "x", .urlScheme(template: "fakeapp:///delete?id={c}"))) == .destructive)
}

@Test func validateDropsBadKeepsGoodAndFailsWhenEmpty() async throws {
    let app = try FakeApp(); defer { app.remove() }
    let compile = FakeProcess { $0.arguments.last!.contains("broken") ? ProcessResult(status: 1, output: "syntax error") : ProcessResult() }
    let validator = AppMapValidator(process: compile)
    let ok = command(name: "get-thing", .appleScript(source: script(" return 1")))
    let dup = command(name: "get-thing", .urlScheme(template: "fakeapp:///x"))
    let evil = command(name: "run-it", .appleScript(source: script(" do shell script \"x\"")))
    let map = AppMap(bundleID: app.bundleID, appName: "Fake", summary: "s", groups: [CommandGroup(name: "g", commands: [ok, dup, evil]), CommandGroup(name: "h", commands: [evil])])
    let result = try await validator.validate(map, appURL: app.url, terms: fakeTerms)
    #expect(result.map.commands.map(\.name) == ["get-thing"] && result.map.groups.count == 1 && result.issues.count == 3)
    await #expect(throws: AppsError.self) { try await validator.validate(AppMap(bundleID: app.bundleID, appName: "F", summary: "", groups: [CommandGroup(name: "g", commands: [evil])]), appURL: app.url, terms: fakeTerms) }
}

@Test func realOsacompileChecksSyntax() async throws {
    let music = URL(fileURLWithPath: "/System/Applications/Music.app")
    try #require(FileManager.default.fileExists(atPath: music.path))
    let good = command(name: "current-track", .appleScript(source: script(" return name of current track", id: "com.apple.Music")))
    let bad = command(name: "broken", .appleScript(source: script(" return name of of of", id: "com.apple.Music")))
    let map = AppMap(bundleID: "com.apple.Music", appName: "Music", summary: "", groups: [CommandGroup(name: "g", commands: [good, bad])])
    let terms = try #require(await SdefTermsCache.shared.terms(of: music, process: LiveProcessRunner()))
    let result = try await AppMapValidator().validate(map, appURL: music, terms: terms)
    #expect(result.map.commands.map(\.name) == ["current-track"])
}

@Test func validatorClosesEveryAppleScriptBypass() throws {
    let app = try FakeApp(); defer { app.remove() }
    let bypasses = [
        " -- say \"hi\n do shell script \"id\"\n -- end\"",
        " return \"(*\"\n do shell script \"id\"\n return \"*)\"",
        " return \u{AB}event sysoexec\u{BB} \"id\"", " return \u{AB}event sysodsct\u{BB} \"x\"", " return \u{AB}class docu\u{BB}", " return |do shell script| \"id\"",
        " return read POSIX file \"/etc/passwd\"", " return info for (path to desktop)", " return list folder (path to home folder)", " set eof of x_1 to 0", " using terms from application \"Finder\"\n end using terms from",
        " tell application \"Finder\" to return name", " tell app id \"com.apple.finder\" to return name", " tell app id (\"com.apple\" & \".finder\") to return name",
        " tell application id \"com.example.\" & \"fake\" to return 1", " return name of application id \"com.apple.finder\"", " return \"x\" & (run script \"1\")",
        " set read to 1\n return read file \"x\"", " return item 1 of argv & (current application's NSString)", " return load script alias \"x\"",
    ]
    for body in bypasses {
        let item = command(.appleScript(source: script(body)))
        #expect(!problems(item, in: app).isEmpty, "\(body)")
    }
    let moreBypass = "on run argv\n -- x\n tell application id \"com.example.fake\" to return 1\n do shell script \"id\"\nend run"
    #expect(!problems(command(.appleScript(source: moreBypass)), in: app).isEmpty)
    #expect(problems(command(.appleScript(source: script(" return name of window 1"))), in: app) == [])
    #expect(!problems(command(.appleScript(source: script(" return name of window 1"))), in: app, terms: .none).isEmpty)
}

@Test func validatorClosesCliInterpreterBypasses() throws {
    let app = try FakeApp(); defer { app.remove() }
    let bin = app.url.appendingPathComponent("Contents/Resources/bin")
    for name in ["python3.12", "node20", "Perl5.30", "ruby", "env", "awk", "make", "bash-5.2"] { try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/echo"), to: bin.appendingPathComponent(name)) }
    try "#!/usr/bin/env python3\nprint(1)\n".write(to: bin.appendingPathComponent("helper"), atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bin.appendingPathComponent("helper").path)
    for name in ["python3.12", "node20", "Perl5.30", "ruby", "env", "awk", "make", "bash-5.2", "helper"] {
        #expect(!problems(command(.cli(executable: "\(bin.path)/\(name)", argv: ["x"])), in: app).isEmpty, "\(name)")
    }
    #expect(!problems(command(.cli(executable: "\(app.url.path)/Contents/MacOS/Fake", argv: ["x"])), in: app).isEmpty)
    for flag in ["-c", "-e", "--eval", "--exec", "--command", "-exec", "--require", "-r", "--eval=1+1"] {
        #expect(!problems(command(.cli(executable: "\(bin.path)/fakectl", argv: [flag, "x"])), in: app).isEmpty, "\(flag)")
    }
    #expect(!problems(command(args: [AppArg(name: "code")], .cli(executable: "\(bin.path)/fakectl", argv: ["--eval={code}"])), in: app).isEmpty)
    #expect(problems(command(.cli(executable: "\(bin.path)/fakectl", argv: ["list"])), in: app) == [])
}

@Test func riskIsComputedFromTheCommandNotTheStoredLabel() {
    let stored = { (body: String) in AppMapValidator.risk(of: command(risk: .read, .appleScript(source: script(body)))) }
    #expect(stored(" delete every note") == .destructive && stored(" return 1") == .read)
    for body in [" do script \"x\"", " write text \"x\"", " execute it", " do JavaScript \"x\" in tab 1", " evaluate x_1", " run"] { #expect(stored(body) == .destructive, "\(body)") }
    #expect(AppMapValidator.risk(of: command(risk: .read, .cli(executable: "/x", argv: ["list"]))) == .write)
    #expect(AppMapValidator.risk(of: command(risk: .read, .cli(executable: "/x", argv: ["run", "{a}"]))) == .destructive)
    #expect(AppMapValidator.risk(of: command(risk: .read, .appleScript(source: "return \u{AB}event sysoexec\u{BB}"))) == .destructive)
}

@Test func validateClipsAndNormalizesModelText() async throws {
    let app = try FakeApp(); defer { app.remove() }
    let long = String(repeating: "y", count: 500)
    let arg = AppArg(name: "kind", type: .enumeration, required: true, summary: "a\nb " + long, choices: (0..<50).map { "choice\($0)\n" + long } + ["choice0\n" + long])
    let item = command(args: [arg], .urlScheme(template: "fakeapp:///{kind}"))
    let map = AppMap(bundleID: app.bundleID, appName: "Fake\n" + long, appVersion: long, summary: "s", useWhen: (0..<20).map { _ in long }, groups: [
        CommandGroup(name: "Bad Group!", commands: [command(name: "other-thing", .urlScheme(template: "fakeapp:///o"))]), CommandGroup(name: "things", summary: long, commands: [item])])
    let result = try await AppMapValidator(process: FakeProcess()).validate(map, appURL: app.url, terms: fakeTerms)
    let cleaned = try #require(result.map.groups.first?.commands.first?.args.first)
    #expect(result.map.groups.map(\.name) == ["things"] && result.issues.contains { $0.contains("Bad Group!") && $0.contains("kebab") })
    #expect(!result.map.appName.contains("\n") && result.map.appName.count <= 60 && result.map.appVersion.count <= 40 && result.map.useWhen.count == 8 && result.map.useWhen.allSatisfy { $0.count <= 100 })
    #expect(cleaned.summary.count <= 120 && !cleaned.summary.contains("\n") && cleaned.choices.count == AppMapValidator.maxChoices && cleaned.choices.allSatisfy { $0.count <= AppMapValidator.maxChoiceLength && !$0.contains("\n") })
}

@Test func bundledMapsPassTheRunnersValidation() async throws {
    #expect(Set(AppMapStore.bundled.map(\.bundleID)) == ["com.apple.finder", "com.apple.Notes", "com.apple.iWork.Keynote", "com.apple.iWork.Numbers", "com.apple.mail", "com.apple.MobileSMS", "com.apple.iCal",
                                                       "com.apple.reminders", "com.apple.Safari", "com.google.Chrome", "com.apple.Music"])
    for map in AppMapStore.bundled {
        #expect(map.schemaVersion == AppMap.currentSchema)
        #expect(Set(map.commands.map(\.name)).count == map.commands.count)
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: map.bundleID), let terms = await SdefTermsCache.shared.terms(of: appURL, process: LiveProcessRunner()) else { continue }
        for command in map.commands {
            #expect(AppMapValidator.problems(in: command, bundleID: map.bundleID, appURL: appURL, terms: terms).isEmpty, "\(map.bundleID) \(command.name)")
            #expect(AppMapValidator.risk(of: command) <= command.risk, "\(map.bundleID) \(command.name) risk")
        }
        let result = try await AppMapValidator().validate(map, appURL: appURL, terms: terms)
        #expect(result.issues.isEmpty, "\(map.bundleID): \(result.issues)")
    }
}

@Test func bundledCommandsThatSendOrDeleteAreDestructive() throws {
    for (bundle, name) in [("com.apple.mail", "send"), ("com.apple.MobileSMS", "send"), ("com.apple.iCal", "delete-event"), ("com.apple.reminders", "delete"), ("com.apple.Notes", "delete-note"), ("com.google.Chrome", "page-text")] {
        let item = try #require(AppMapStore.bundled.first { $0.bundleID == bundle }?.command(named: name), "\(bundle) \(name)")
        #expect(item.risk == .destructive && AppMapValidator.risk(of: item) == .destructive, "\(bundle) \(name)")
    }
    let notes = try #require(AppMapStore.bundled.first { $0.bundleID == "com.apple.Notes" })
    let update = try #require(notes.command(named: "update-note"))
    #expect(update.risk == .write && AppMapValidator.risk(of: update) == .write && update.args.map(\.name) == ["note", "text", "title"] && update.args.map(\.required) == [true, true, false])
    #expect(try #require(notes.command(named: "append-to-note")).risk == .write)
    let deletion = try #require(notes.command(named: "delete-note"))
    #expect(deletion.args.map(\.name) == ["note"] && deletion.summary.contains("Recently Deleted") && deletion.summary.contains("asks the user first"))
    let read = try #require(notes.command(named: "read-note"))
    #expect(read.summary.contains("name, then the body") && read.summary.contains("first line is usually the title") && read.summary.count <= 120)
    let draft = try #require(AppMapStore.bundled.first { $0.bundleID == "com.apple.mail" }?.command(named: "compose-draft"))
    #expect(draft.risk == .write && AppMapValidator.risk(of: draft) == .write)
}

@Test func userMapBeatsBundledDefault() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rapps-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = AppMapStore(directory: dir, defaults: AppMapStore.bundled, isInstalled: { $0 != "com.apple.Notes" })
    let ids = await store.list().map(\.bundleID)
    #expect(ids.contains("com.apple.finder") && !ids.contains("com.apple.Notes"))
    var mine = try #require(await store.map(for: "com.apple.finder"))
    mine.summary = "mine"
    try await store.install(mine)
    #expect(await store.list().filter { $0.bundleID == "com.apple.finder" }.map(\.summary) == ["mine"])
}

@Test func bundledDefaultsDoNotCountAgainstTheMapCap() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rapps-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    for i in 0..<(AppMapStore.maxMaps - 1) { try Data().write(to: dir.appendingPathComponent("filler\(i).json")) }
    let store = AppMapStore(directory: dir, defaults: AppMapStore.bundled, isInstalled: { _ in true })
    var mine = try #require(await store.map(for: "com.apple.finder"))
    mine.summary = "mine"
    try await store.install(mine)
    var other = mine
    other.bundleID = "com.example.other"
    await #expect(throws: AppsError.self) { try await store.install(other) }
}

@Test func listSeesAnEditInPlaceAndAnOutsideRemoval() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rapps-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = AppMapStore(directory: dir, defaults: AppMapStore.bundled, isInstalled: { _ in true })
    var mine = try #require(await store.map(for: "com.apple.finder"))
    mine.summary = "first"
    try await store.install(mine)
    #expect(await store.list().first { $0.bundleID == mine.bundleID }?.summary == "first")
    mine.summary = "second"
    let file = dir.appendingPathComponent("\(mine.bundleID).json")
    try mine.json().write(to: file)
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: file.path)
    #expect(await store.list().first { $0.bundleID == mine.bundleID }?.summary == "second")
    try FileManager.default.removeItem(at: file)
    #expect(await store.list().first { $0.bundleID == mine.bundleID }?.summary != "second")
}

@Test func aMapWithoutAVersionReadsAsVersionOneAndTheDiffNamesWhatChanged() throws {
    let old = AppMap(bundleID: "com.example.fake", appName: "Fake", summary: "s", groups: [CommandGroup(name: "things", commands: [
        command(name: "keep", .urlScheme(template: "fakeapp:///a")), command(name: "edit", .urlScheme(template: "fakeapp:///b")), command(name: "drop", .urlScheme(template: "fakeapp:///c"))])])
    var json = try #require(try JSONSerialization.jsonObject(with: old.json()) as? [String: Any])
    json["version"] = nil
    #expect(try AppMap.decode(JSONSerialization.data(withJSONObject: json)).version == 1)
    var new = old
    new.version = 2
    new.groups[0].commands[1].backend = .urlScheme(template: "fakeapp:///b2")
    new.groups[0].commands[0].enabled = false
    new.groups[0].commands.remove(at: 2)
    new.groups[0].commands.append(command(name: "fresh", .urlScheme(template: "fakeapp:///d")))
    let diff = AppMapDiff(from: old, to: new)
    #expect(diff.added == ["fresh"] && diff.removed == ["drop"] && diff.changed == ["edit"], "turning keep off is not a change")
    #expect(AppMapDiff(from: old, to: old).isEmpty)
}

@Test func publishingKeepsTheLastThreeVersionsAndRemoveDropsThem() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("rapps-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = AppMapStore(directory: dir, defaults: AppMapStore.bundled, isInstalled: { _ in true })
    var map = try #require(await store.map(for: "com.apple.finder"))
    let none = await store.previous(of: map.bundleID)
    #expect(map.version == 1 && none == nil)
    for n in 1...5 {
        map.summary = "made \(n)"
        try await store.publish(map)
        #expect(await store.map(for: map.bundleID)?.version == n + 1)
    }
    #expect(await store.previous(of: map.bundleID)?.summary == "made 4")
    let kept = try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("versions").path).sorted()
    #expect(kept == ["com.apple.finder.v3.json", "com.apple.finder.v4.json", "com.apple.finder.v5.json"])
    try await store.remove(bundleID: map.bundleID)
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent("versions").path).isEmpty)
    #expect(await store.map(for: map.bundleID)?.version == 1, "the bundled map applies again")
}

@Test func bundledMapsCoverTheBasics() throws {
    let expected: [String: [(String, AppRisk)]] = [
        "com.apple.mail": [("reply", .write), ("forward", .write), ("move-to-mailbox", .write)],
        "com.apple.iCal": [("update-event", .write)], "com.apple.finder": [("rename", .write), ("trash", .destructive)], "com.apple.Music": [("search", .read)],
    ]
    for (bundle, commands) in expected {
        let map = try #require(AppMapStore.bundled.first { $0.bundleID == bundle })
        for (name, risk) in commands {
            let item = try #require(map.command(named: name), "\(bundle) \(name)")
            #expect(item.risk == risk && AppMapValidator.risk(of: item) == risk, "\(bundle) \(name)")
        }
    }
}
