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
    #expect(text.contains("on run argv") && text.contains("com.example.fake") && text.contains("fakeapp") && text.contains("5 to 40"))
}

final class Locked<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value { lock.withLock { stored } }
    func withValue(_ body: (inout Value) -> Void) { lock.withLock { body(&stored) } }
}
