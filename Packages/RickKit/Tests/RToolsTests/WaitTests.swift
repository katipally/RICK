import Darwin
import Foundation
import FoundationModels
import os
import Testing
@testable import RChat
import RHome
@testable import RTools

private final class Registered: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: [(spec: WaitSpec, summary: String, deadline: Date)]())
    var all: [(spec: WaitSpec, summary: String, deadline: Date)] { state.withLock { $0 } }
    func add(_ spec: WaitSpec, _ summary: String, _ deadline: Date) -> String { state.withLock { $0.append((spec, summary, deadline)); return "w_test" } }
}

@MainActor private func tool(_ h: Harness, _ registered: Registered) -> WaitTool {
    WaitTool(system: h.system, approver: h.approver, trace: h.trace, taskID: "t1", caller: "cli") { registered.add($0, $1, $2) }
}

private func arguments(_ json: String) throws -> WaitArguments { try WaitArguments(GeneratedContent(json: json)) }

@MainActor @Test func aFileWaitIsStoredWithItsBaselineAndADefaultDeadline() async throws {
    let h = Harness(), registered = Registered()
    let file = h.home.appending(path: "report.pdf")
    try Data("v1".utf8).write(to: file)
    let result = try await tool(h, registered).call(arguments: arguments(#"{"kind": "file_changed", "path": "~/report.pdf"}"#))
    #expect(result.contains("w_test") && result.contains("24 hours"))
    let stored = try #require(registered.all.first)
    #expect(stored.spec.kind == .fileChanged && stored.spec.path == file.path && stored.spec.baseline == FileFingerprint.of(file.path))
    #expect(stored.deadline == h.system.now().addingTimeInterval(24 * 3600))
}

@MainActor @Test func hoursAreClampedAndOneWaitDoesNotNeedAnApproval() async throws {
    let h = Harness(), registered = Registered()
    _ = try await tool(h, registered).call(arguments: arguments(#"{"kind": "file_exists", "path": "~/later.txt", "hours": 100000}"#))
    _ = try await tool(h, registered).call(arguments: arguments(#"{"kind": "file_exists", "path": "~/later.txt", "hours": -3}"#))
    #expect(registered.all.map(\.deadline) == [h.system.now().addingTimeInterval(168 * 3600), h.system.now().addingTimeInterval(3600)])
    #expect(h.presenter.asked.isEmpty)
}

@MainActor @Test func credentialFoldersAndBadTargetsAreRefusedWithoutStoringAnything() async throws {
    let h = Harness(), registered = Registered()
    let cases = [#"{"kind": "file_exists", "path": "~/.ssh/id_ed25519"}"#, #"{"kind": "file_changed", "path": "~/.rick/settings.json"}"#, #"{"kind": "file_exists"}"#,
                 #"{"kind": "url_contains", "url": "http://localhost:8080/x", "text": "ok"}"#, #"{"kind": "url_contains", "url": "https://10.0.0.1/", "text": "ok"}"#,
                 #"{"kind": "url_contains", "url": "https://example.com/"}"#, #"{"kind": "process_exit", "pid": 1}"#, #"{"kind": "process_exit", "pid": 99999999}"#, #"{"kind": "process_exit"}"#]
    for json in cases {
        let said = try await tool(h, registered).call(arguments: arguments(json))
        #expect(!said.hasPrefix("Waiting"), "\(json) gave \(said)")
    }
    #expect(registered.all.isEmpty)
}

@MainActor @Test func aProcessWaitRecordsWhenTheProcessStartedAndEndsWhenItIsGone() async throws {
    let h = Harness(), registered = Registered()
    let sleeper = Process()
    sleeper.executableURL = URL(fileURLWithPath: "/bin/sleep"); sleeper.arguments = ["60"]
    try sleeper.run()
    defer { if sleeper.isRunning { sleeper.terminate() } }
    _ = try await tool(h, registered).call(arguments: arguments(#"{"kind": "process_exit", "pid": \#(sleeper.processIdentifier)}"#))
    let spec = try #require(registered.all.first?.spec)
    #expect(spec.pid == sleeper.processIdentifier && spec.started != nil)
    let probe = WaitProbe(fetcher: h.fetcher)
    #expect(await probe.check(spec) == .pending)
    sleeper.terminate(); sleeper.waitUntilExit()
    guard case .met = await probe.check(spec) else { Issue.record("the exited process was not noticed"); return }
    var reused = spec
    reused.started = (spec.started ?? 0) - 1000
    guard case .met = await probe.check(reused) else { Issue.record("a process that started at another time must not count as the old one"); return }
}

@MainActor @Test func fileProbesSeeAppearanceAndChange() async throws {
    let h = Harness()
    let file = h.home.appending(path: "later.txt")
    let probe = WaitProbe(fetcher: h.fetcher)
    let exists = WaitSpec(kind: .fileExists, path: file.path), changed = WaitSpec(kind: .fileChanged, path: file.path, baseline: FileFingerprint.of(file.path))
    #expect(await probe.check(exists) == .pending)
    #expect(await probe.check(changed) == .pending)
    try Data("hello".utf8).write(to: file)
    guard case .met(let text) = await probe.check(exists) else { Issue.record("appearance missed"); return }
    #expect(text.contains("later.txt"))
    guard case .met = await probe.check(changed) else { Issue.record("a file that appeared is a change from missing"); return }
}

@MainActor @Test func aPageProbeMatchesTextCaseInsensitivelyAndBacksOffOnFailure() async throws {
    let h = Harness()
    let probe = WaitProbe(fetcher: h.fetcher)
    let spec = WaitSpec(kind: .urlContains, url: "https://status.example.com/", text: "ALL SYSTEMS GO")
    h.fetcher.serve("<html><body><p>Checking</p><script>var x = 'all systems go'</script></body></html>")
    #expect(await probe.check(spec) == .pending, "text inside a script is not page text")
    h.fetcher.serve("<html><body><p>All systems go</p></body></html>")
    guard case .met = await probe.check(spec) else { Issue.record("page text missed"); return }
    h.fetcher.serve("nope", status: 503)
    guard case .unreachable(let why) = await probe.check(spec) else { Issue.record("an error status is unreachable, not pending"); return }
    #expect(why.contains("503"))
    h.fetcher.fail(HostUnreachableError("offline"), for: "status.example.com")
    guard case .unreachable = await probe.check(spec) else { Issue.record("a thrown error is unreachable"); return }
    guard case .unreachable = await probe.check(WaitSpec(kind: .urlContains, url: "http://127.0.0.1/", text: "x")) else { Issue.record("a private address is never fetched"); return }
}

@Test func checksAreSlowerForPagesThanForLocalThings() {
    #expect(WaitProbe.interval(.urlContains) == 60 && WaitProbe.interval(.fileExists) == 5 && WaitProbe.interval(.processExit) == 5)
}
