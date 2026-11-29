import Foundation
import Testing
@testable import RBrowser
@testable import RChat
import RHome
@testable import RTools

struct SentinelPolicyTests {
    @Test func theMostSpecificEntryWinsAndABlockBeatsAnEqualAllow() {
        let policy = SentinelPolicy(allow: ["example.com", "docs.example.org"], block: ["example.org", "docs.example.com"])
        #expect(policy.verdict(for: "example.com") == .allow && policy.verdict(for: "www.example.com") == .allow)
        #expect(policy.verdict(for: "docs.example.com") == .block)
        #expect(policy.verdict(for: "example.org") == .block && policy.verdict(for: "docs.example.org") == .allow)
        #expect(policy.verdict(for: "notexample.com") == .ask && policy.verdict(for: "iana.org") == .ask)
        #expect(SentinelPolicy(allow: ["a.com"], block: ["a.com"]).verdict(for: "a.com") == .block)
    }

    @Test func backgroundModeCoversTasksRoutinesSubAgentsMCPAndUnattendedRunsOnly() {
        let background = SentinelPolicy(mode: .background)
        #expect(["task", "routine", "subagent", "external"].allSatisfy { background.applies(caller: $0, unattended: false) })
        #expect(!background.applies(caller: "chat", unattended: false) && background.applies(caller: "chat", unattended: true))
        #expect(SentinelPolicy(mode: .all).applies(caller: "chat", unattended: false) && !SentinelPolicy(mode: .off).applies(caller: "task", unattended: true))
    }

    @Test func hostsComeOutLowercasedAndThisMacAndItsNetworkAreNotJudged() {
        #expect(Sentinel.host(of: "HTTPS://Www.Example.COM:8443/path?q=1") == "www.example.com")
        #expect(Sentinel.host(of: "example.com.") == "example.com")
        for local in ["http://localhost:3000", "127.0.0.1", "http://192.168.1.5/admin", "http://[::1]/", "printer.local", "http://10.0.0.1"] { #expect(Sentinel.host(of: local) == nil, Comment(rawValue: local)) }
        #expect(Sentinel.host(of: "http://127.attacker.com/") == "127.attacker.com")
    }
}

@MainActor
struct SentinelRefusalTests {
    @Test func aPageThatNavigatesOnItsOwnIsRefusedAtANewOrBlockedDomainInABackgroundRunButNotInChat() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        try h.settings.update { $0.sentinelMode = .background; $0.sentinelAllow = ["example.com"]; $0.sentinelBlock = ["evil.test"] }
        #expect(await h.approver.refusal(forNewHost: "www.example.com", taskID: nil, caller: "task") == nil)
        #expect(await h.approver.refusal(forNewHost: "example.org", taskID: nil, caller: "task")?.contains("new domain") == true)
        #expect(await h.approver.refusal(forNewHost: "evil.test", taskID: nil, caller: "routine")?.contains("blocked list") == true)
        #expect(await h.approver.refusal(forNewHost: "example.org", taskID: nil, caller: "chat") == nil)
        h.approver.setUnattended("run", true)
        #expect(await h.approver.refusal(forNewHost: "example.org", taskID: "run", caller: "chat") != nil)
        #expect(await h.approver.refusal(forNewHost: "localhost", taskID: "run", caller: "task") == nil)
        try h.settings.update { $0.sentinelMode = .off }
        #expect(await h.approver.refusal(forNewHost: "evil.test", taskID: "run", caller: "task") == nil)
    }

    @Test func aDirectRequestToANewDomainInAnUnattendedRunIsDeclinedWithoutACard() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        try h.settings.update { $0.sentinelMode = .background; $0.sentinelAllow = ["example.com"] }
        h.approver.setUnattended("run", true)
        try await h.approver.guardOutbound("https://example.com/", via: "web", taskID: "run", caller: "task")
        await #expect(throws: ChatError.self) { try await h.approver.guardOutbound("https://example.org/", via: "web", taskID: "run", caller: "task") }
        #expect(h.presenter.asked.isEmpty)
    }
}

@MainActor
struct SentinelBeforeReadOnlyTests {
    @Test func aReadOnlyTurnRefusesAShellOrBrowserChangeBeforeSentinelRaisesACard() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        try h.settings.update { $0.sentinelMode = .all }
        let quiet = ToolGate(approver: h.approver, trace: h.trace, readOnly: true)
        let fake = FakeBrowser()
        let said = [
            try await ShellTool(gate: quiet, paths: h.paths, process: h.process).call(arguments: .init(command: "curl https://new-domain.example/")),
            try await BrowseTool(gate: quiet, browser: fake, paths: h.paths).call(arguments: .init(action: .open, url: "https://new-domain.example/")).text,
        ]
        for reply in said { #expect(reply.contains("nothing was changed"), Comment(rawValue: reply)) }
        let opened = await fake.calls
        #expect(h.presenter.asked.isEmpty && h.process.specs.isEmpty && opened.isEmpty)
    }

    @Test func aTurnThatMayChangeThingsAsksSentinelAboutANewDomainFirst() async throws {
        let h = Harness([.allowOnce, .allowOnce])
        defer { h.cleanUp() }
        try h.settings.update { $0.sentinelMode = .all }
        _ = try await h.shellTool.call(arguments: .init(command: "curl https://new-domain.example/"))
        #expect(h.presenter.asked.map(\.tool) == ["sentinel", "shell"])
    }
}
