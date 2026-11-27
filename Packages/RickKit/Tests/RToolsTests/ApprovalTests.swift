import Foundation
import Testing
@testable import RChat
import RHome
@testable import RTools
@testable import RToolsCore

@MainActor
struct ApprovalTests {
    @Test func readsSkipApproval() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        await h.events.seed(events: [EventItem(id: "e1", title: "Standup", start: testNow(), end: testNow().addingTimeInterval(1800))])
        let result = try await h.calendarTool.call(arguments: .init(action: .list, start: "today"))
        #expect(result.contains("Standup"))
        #expect(h.presenter.asked.isEmpty)
        #expect(h.log.statuses == [.done])
    }

    @Test func readOnlyTurnKeepsReadToolsAndRefusesChanges() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        let tools = Dictionary(uniqueKeysWithValues: RickTools.make(h.system, approver: h.approver, trace: h.trace, readOnly: true).map { ($0.name, $0) })
        #expect(tools["web"] != nil && tools["files"] != nil && tools["calendar"] != nil)
        #expect(tools["shell"] != nil && tools["notify"] != nil, "listed like any turn, so the list does not change with the message; ReadOnlyTests holds the refusals")

        let gate = ToolGate(approver: h.approver, trace: h.trace, readOnly: true)
        let calendar = CalendarTool(gate: gate, store: h.events, calendar: h.system.calendar, now: h.system.now)
        await h.events.seed(events: [EventItem(id: "e1", title: "Standup", start: testNow(), end: testNow().addingTimeInterval(1800))])
        #expect(try await calendar.call(arguments: .init(action: .list, start: "today")).contains("Standup"))
        let refused = try await calendar.call(arguments: .init(action: .create, start: "tomorrow 3pm", title: "Dentist"))
        #expect(refused.contains("nothing was changed"))
        #expect(!(await h.events.calls.contains("addEvent")) && h.presenter.asked.isEmpty)

        h.fetcher.serve("<html><head><title>Forecast</title></head><body><p>Sunny all day</p></body></html>")
        let web = WebTool(gate: gate, fetcher: h.fetcher, searcher: h.system.search, searchPath: h.system.searchPath)
        #expect(try await web.call(arguments: .init(action: .fetch, url: "https://example.com/post")).contains("Sunny"))
    }

    @Test func aCallFromAScriptAsksBeforeReadingDataRickHoldsGrantsFor() async throws {
        let h = Harness([.deny, .deny, .deny, .allowOnce])
        defer { h.cleanUp() }
        await h.events.seed(events: [EventItem(id: "e1", title: "Standup", start: testNow(), end: testNow().addingTimeInterval(1800))])
        try FileManager.default.createDirectory(at: h.home.appending(path: "Rick"), withIntermediateDirectories: true)
        try "inside".write(to: h.home.appending(path: "Rick/in.txt"), atomically: true, encoding: .utf8)
        try "outside".write(to: h.home.appending(path: "private.txt"), atomically: true, encoding: .utf8)
        let tools = Dictionary(uniqueKeysWithValues: RickTools.make(h.system, approver: h.approver, trace: h.trace, caller: "cli", askReads: true).map { ($0.name, $0) })
        let calendar = try #require(tools["calendar"] as? CalendarTool), files = try #require(tools["files"] as? FilesTool), contacts = try #require(tools["contacts"] as? ContactsTool)
        #expect(try await calendar.call(arguments: .init(action: .list, start: "today")).contains("Declined"))
        #expect(try await contacts.call(arguments: .init(query: "Ana")).contains("Declined"))
        #expect(try await files.call(arguments: .init(action: .read, path: "private.txt")).contains("Declined"))
        #expect(h.presenter.asked.map(\.tool) == ["calendar", "contacts", "files"] && h.presenter.asked.allSatisfy { $0.risk == .read && $0.caller == "cli" })
        #expect(try await files.call(arguments: .init(action: .read, path: "Rick/in.txt")).contains("inside"))
        #expect(h.presenter.asked.count == 3)
        #expect(try await files.call(arguments: .init(action: .read, path: "private.txt")).contains("outside"))
        let chat = try #require(RickTools.make(h.system, approver: h.approver, trace: h.trace).first { $0.name == "calendar" } as? CalendarTool)
        #expect(try await chat.call(arguments: .init(action: .list, start: "today")).contains("Standup") && h.presenter.asked.count == 4)
    }

    @Test func toolsMadeForATaskTagTheirApprovalsWithTheTaskAndCaller() async throws {
        let h = Harness([.allowOnce, .allowOnce])
        defer { h.cleanUp() }
        let plain = try #require(RickTools.make(h.system, approver: h.approver, trace: h.trace).first { $0.name == "clipboard" } as? ClipboardTool)
        let tagged = try #require(RickTools.make(h.system, approver: h.approver, trace: h.trace, taskID: "task-7", caller: "chat:notch").first { $0.name == "clipboard" } as? ClipboardTool)
        _ = try await plain.call(arguments: .init(action: .write, text: "a"))
        _ = try await tagged.call(arguments: .init(action: .write, text: "b"))
        #expect(h.presenter.asked.map(\.taskID) == [nil, "task-7"] && h.presenter.asked.map(\.caller) == ["chat", "chat:notch"])
    }

    @Test func writesAskWithToolActionSummaryAndRisk() async throws {
        let h = Harness([.allowOnce])
        defer { h.cleanUp() }
        let result = try await h.calendarTool.call(arguments: .init(action: .create, start: "tomorrow 3pm", title: "Dentist"))
        #expect(result.hasPrefix("Created:"))
        let request = try #require(h.presenter.asked.first)
        #expect(request.key == "calendar.create")
        #expect(request.risk == .reversibleWrite)
        #expect(request.summary.contains("Dentist") && request.summary.contains("2026-10-29 15:00"))
        #expect(await h.events.calls.contains("addEvent"))
    }

    @Test func alwaysAllowPersistsAndSkipsNextTime() async throws {
        let h = Harness([.alwaysAllow])
        defer { h.cleanUp() }
        let args = CalendarArguments(action: .create, start: "tomorrow 3pm", title: "Dentist")
        _ = try await h.calendarTool.call(arguments: args)
        _ = try await h.calendarTool.call(arguments: args)
        #expect(h.presenter.asked.count == 1)
        let saved = try RickSettings.decode(Data(contentsOf: h.settings.url))
        #expect(saved.alwaysAllow == ["calendar.create"])
        let json = try #require(String(data: Data(contentsOf: h.settings.url), encoding: .utf8))
        #expect(json.contains("\"always_allow\""))
        // A fresh approver reading the same file also skips the prompt.
        let fresh = ScriptedPresenter()
        try await Approver(settings: h.settings, presenter: fresh, sessionPass: .declined).authorize(.init(tool: "calendar", action: "create", summary: "x", risk: .reversibleWrite))
        #expect(fresh.asked.isEmpty)
    }

    @Test func alwaysAllowIsPerAction() async throws {
        let h = Harness([.alwaysAllow, .allowOnce])
        defer { h.cleanUp() }
        _ = try await h.calendarTool.call(arguments: .init(action: .create, start: "tomorrow 3pm", title: "A"))
        await h.events.seed(events: [EventItem(id: "e9", title: "B", start: testNow(), end: testNow().addingTimeInterval(60))])
        _ = try await h.calendarTool.call(arguments: .init(action: .delete, id: "e9"))
        #expect(h.presenter.asked.map(\.key) == ["calendar.create", "calendar.delete#destructive"])
    }

    @Test func shellAndMessagesAreRememberedLikeAnythingElse() async throws {
        let h = Harness([.alwaysAllow, .alwaysAllow, .alwaysAllow, .alwaysAllow])
        defer { h.cleanUp() }
        h.process.reply { _ in ProcessResult(output: "ok") }
        _ = try await h.shellTool.call(arguments: .init(command: "touch notes.txt"))
        _ = try await h.shellTool.call(arguments: .init(command: "touch notes.txt"))
        let messages = MessagesTool(gate: h.gate, script: AppleScript(process: h.process, granted: { _ in true }))
        _ = try await messages.call(arguments: .init(to: "+15551234567", text: "hi"))
        let mail = MailTool(gate: h.gate, script: AppleScript(process: h.process, granted: { _ in true }))
        _ = try await mail.call(arguments: .init(action: .send, to: "a@b.co", subject: "s", body: "b"))
        #expect(h.presenter.asked.map(\.key) == ["shell.run#system", "messages.send#externalEffect", "mail.send#externalEffect"])
        #expect(h.presenter.asked.allSatisfy { $0.risk.isHighStakes })
        #expect(h.settings.value.alwaysAllow == ["shell.run#system", "messages.send#externalEffect", "mail.send#externalEffect"])
    }

    @Test func shellReadsRunWithoutACardWhileEverythingElseStillAsks() async throws {
        let h = Harness([.deny, .deny, .deny, .deny])
        defer { h.cleanUp() }
        h.process.reply { _ in ProcessResult(output: "ok") }
        for line in ["ls -la | sort | head", "cat notes.txt"] { #expect(try await h.shellTool.call(arguments: .init(command: line)).hasPrefix("exit 0")) }
        #expect(h.presenter.asked.isEmpty)
        for line in ["touch x", "curl https://example.com", "somethingunknown", "python3 x.py"] { #expect(try await h.shellTool.call(arguments: .init(command: line)).contains("Declined"), "\(line)") }
        #expect(h.presenter.asked.map(\.risk) == [.system, .externalEffect, .system, .destructive])
        #expect(h.process.specs.count == 2)
    }

    @Test func handEditedKeysWithoutTheRiskCannotUnlockHighRisk() async throws {
        let h = Harness([.deny])
        defer { h.cleanUp() }
        try h.settings.update { $0.alwaysAllow = ["shell.run", "messages.send"] }
        let result = try await h.shellTool.call(arguments: .init(command: "rm -rf x"))
        #expect(h.presenter.asked.count == 1)
        #expect(result.contains("Declined"))
        #expect(h.process.specs.isEmpty)
    }

    @Test func denialGivesDeniedStepAndChangesNothing() async throws {
        let h = Harness([.deny])
        defer { h.cleanUp() }
        let result = try await h.calendarTool.call(arguments: .init(action: .create, start: "tomorrow 3pm", title: "Dentist"))
        #expect(result.contains("Declined"))
        #expect(h.log.statuses == [.denied])
        #expect(await h.events.items.isEmpty)
    }

    @Test func legacyApprovalAdapterRoutesThroughApprover() async throws {
        let h = Harness([.deny, .alwaysAllow])
        defer { h.cleanUp() }
        let approve = h.approver.approval(tool: "mcp", action: "call", risk: .system)
        #expect(await approve("Server: x") == false)
        #expect(await approve("Server: x") == true)
        #expect(h.presenter.asked.map(\.key) == ["mcp.call#system", "mcp.call#system"])
        #expect(h.settings.value.alwaysAllow == ["mcp.call#system"])
    }

    @Test func invalidArgumentsFailBeforeAnyPrompt() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let result = try await h.calendarTool.call(arguments: .init(action: .create, start: "tomorrow 3pm"))
        #expect(result.contains("title"))
        #expect(h.presenter.asked.isEmpty)
        #expect(h.log.statuses == [.failed])
    }

    @Test func turnCallLimitStopsRunaways() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let gate = h.gate
        var last = ""
        for _ in 0...ToolGate.callLimit { last = try await gate.run("t", "a") { "ok" } }
        #expect(last.contains("limit"))
    }

    @Test func insideATurnTheGateCountsAgainstTheTurnsOwnBudget() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        #expect(ToolGate.callLimit == TurnBudget.standard.toolCalls)
        let tight = h.gate, wide = h.gate
        var results: [String] = []
        try await TurnClock.$current.withValue(TurnClock(toolCalls: 3)) {
            for _ in 0..<4 { results.append(try await tight.run("t", "a") { "ok" }) }
        }
        #expect(results == ["ok", "ok", "ok", results[3]] && results[3].contains("limit"))
        var last = ""
        try await TurnClock.$current.withValue(TurnClock(toolCalls: ToolGate.callLimit * 2)) {
            for _ in 0...ToolGate.callLimit { last = try await wide.run("t", "a") { "ok" } }
        }
        #expect(last == "ok", "a budget above the default is not cut short by the gate")
    }
}
