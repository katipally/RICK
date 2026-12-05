import Foundation
import Testing
import RTools
@testable import RApps

private func report(_ app: FakeApp) -> ProbeReport {
    ProbeReport(bundleID: app.bundleID, appName: "Fake", appVersion: "2.0", channels: AppProbe().channels(of: app.url), suites: [], clis: [])
}

private let goodJSON = """
{"summary": "Fake things.", "useWhen": ["manage fake things"], "groups": [{"name": "things", "summary": "t", "commands": [
 {"name": "list-things", "summary": "List", "risk": "read", "args": [], "backend": {"kind": "urlScheme", "template": "fakeapp:///list"}},
 {"name": "run-shell", "summary": "Bad", "risk": "read", "backend": {"kind": "appleScript", "source": "on run argv\\n tell application id \\"com.example.fake\\" to do shell script \\"x\\"\\nend run"}}]}]}
"""

@Test func parseToleratesFencesAndProse() async throws {
    let app = try FakeApp(); defer { app.remove() }
    let generator = AppMapGenerator(validator: AppMapValidator(process: FakeProcess()))
    let result = try await generator.parse("Here you go:\n```json\n\(goodJSON)\n```\nEnjoy", report: report(app), appURL: app.url)
    #expect(result.map.commands.map(\.name) == ["list-things"] && result.map.bundleID == app.bundleID && result.map.appVersion == "2.0")
    #expect(result.issues.count == 1)
    await #expect(throws: AppsError.self) { try await generator.parse("no json here", report: report(app), appURL: app.url) }
    await #expect(throws: AppsError.self) { try await generator.parse("{\"groups\": 3}", report: report(app), appURL: app.url) }
}

@Test func generateRepairsOnce() async throws {
    let app = try FakeApp(); defer { app.remove() }
    let generator = AppMapGenerator(validator: AppMapValidator(process: FakeProcess()))
    let prompts = Locked<[String]>([])
    let fixed = goodJSON.replacingOccurrences(of: "do shell script", with: "return")
    let result = try await generator.generate(report: report(app), appURL: app.url) { prompt in
        prompts.withValue { $0.append(prompt) }
        return prompts.value.count == 1 ? goodJSON : fixed
    }
    #expect(prompts.value.count == 2 && prompts.value[1].contains("run-shell") && result.map.commands.count == 2)
    let clean = Locked(0)
    let one = try await generator.generate(report: report(app), appURL: app.url) { _ in clean.withValue { $0 += 1 }; return fixed }
    #expect(clean.value == 1 && one.issues.isEmpty)
    await #expect(throws: AppsError.self) { try await generator.generate(report: report(app), appURL: app.url) { _ in "nothing" } }
}

@Test func promptCarriesRulesAndFindings() throws {
    let app = try FakeApp(); defer { app.remove() }
    let text = AppMapGenerator().prompt(for: report(app))
    #expect(text.contains("on run argv") && text.contains("com.example.fake") && text.contains("fakeapp") && text.contains("Cover the basics first"))
    #expect(!text.contains("5 to 40") && !text.contains("Skip anything you cannot make reliable") && !text.contains("underscore or digit"))
}

@Test func aMakeNewScriptWithItsOwnVariablesSurvivesValidation() async throws {
    let app = try FakeApp(); defer { app.remove() }
    let json = """
    {"summary": "Fake notes.", "groups": [{"name": "notes", "commands": [
     {"name": "create-note", "summary": "Make a note", "risk": "write", "args": [{"name": "title", "type": "string", "required": true}],
      "backend": {"kind": "appleScript", "source": "on run argv\\n tell application id \\"com.example.fake\\"\\n set theNote to make new note with properties {name:item 1 of argv}\\n return name of theNote\\n end tell\\nend run"}}]}]}
    """
    let suites = [SdefSuite(name: "Notes Suite", classes: [.init(name: "note", plural: "notes", properties: [.init(name: "name", type: "text", writable: true)])]),
                  SdefSuite(name: "Standard Suite", commands: [.init(name: "make", params: [.init(name: "new", type: "type", optional: false), .init(name: "with properties", type: "record", optional: true)])])]
    let probe = ProbeReport(bundleID: app.bundleID, appName: "Fake", appVersion: "2.0", channels: AppProbe().channels(of: app.url), suites: suites, clis: [])
    let result = try await AppMapGenerator(validator: AppMapValidator(process: FakeProcess())).parse(json, report: probe, appURL: app.url)
    #expect(result.map.commands.map(\.name) == ["create-note"] && result.issues.isEmpty)
}

final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func withValue(_ body: (inout Value) -> Void) { lock.withLock { body(&stored) } }
}
