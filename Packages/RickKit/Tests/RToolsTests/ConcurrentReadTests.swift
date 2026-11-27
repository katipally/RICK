import Foundation
import Testing
@testable import RChat
import RHome
@testable import RTools
@testable import RToolsCore

/// `runsUnasked` is what lets a turn start reads together, so it must say no for anything that could show a card or change something.
@MainActor
struct ConcurrentReadTests {
    private func web(_ h: Harness, _ action: WebAction, _ url: String? = nil) async -> Bool {
        await h.webTool.runsUnasked(.init(action: action, url: url, query: action == .search ? "swift" : nil))
    }

    @Test func aFetchRunsBesideOthersOnlyWhenSentinelHasNoQuestionAboutItsDomain() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        try h.settings.update { $0.sentinelMode = .all; $0.sentinelAllow = ["example.com"]; $0.sentinelBlock = ["evil.test"] }
        #expect(await web(h, .fetch, "https://www.example.com/a"))
        #expect(await web(h, .fetch, "https://new.test/a") == false, "a new domain asks")
        #expect(await web(h, .fetch, "https://evil.test/a") == false, "a blocked domain is refused, which is not a read that runs")
        #expect(await web(h, .search), "a search has no destination of its own")
        #expect(h.presenter.asked.isEmpty, "the check shows nothing")
    }

    @Test func sentinelThatDoesNotCoverTheCallerLeavesEveryFetchFree() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        try h.settings.update { $0.sentinelMode = .background }
        #expect(await web(h, .fetch, "https://new.test/a"), "chat is not covered in background mode")
        let task = ToolGate(approver: h.approver, trace: h.trace, caller: "task")
        let tool = WebTool(gate: task, fetcher: h.fetcher, searcher: h.system.search, searchPath: h.system.searchPath)
        #expect(await tool.runsUnasked(.init(action: .fetch, url: "https://new.test/a")) == false, "a task is covered")
        try h.settings.update { $0.sentinelMode = .off }
        #expect(await tool.runsUnasked(.init(action: .fetch, url: "https://new.test/a")))
    }

    @Test func filesReadsRunBesideOthersAndEveryChangeRunsAlone() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let tool = h.filesTool
        for action in [FileAction.search, .list, .read] { #expect(await tool.runsUnasked(.init(action: action, path: "~/a.txt", query: "x")), Comment(rawValue: action.rawValue)) }
        for action in [FileAction.write, .patch, .move, .trash, .reveal] { #expect(await tool.runsUnasked(.init(action: action, path: "~/a.txt", dest: "~/b.txt", text: "x")) == false, Comment(rawValue: action.rawValue)) }
    }

    @Test func aReadOfFilesOutsideTheWorkspaceByAnExternalCallerAsksUnlessApprovalIsAuto() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let external = ToolGate(approver: h.approver, trace: h.trace, caller: "external", askReads: true)
        let tool = FilesTool(gate: external, paths: h.paths, process: h.process, workspace: h.workspace)
        #expect(await tool.runsUnasked(.init(action: .read, path: "/var/log/system.log")) == false)
        #expect(await tool.runsUnasked(.init(action: .read, path: "~/Rick/a.txt")), "inside the workspace nothing asks")
        try h.settings.update { $0.approvalMode = .auto }
        #expect(await tool.runsUnasked(.init(action: .read, path: "/var/log/system.log")), "auto mode lets a read through without a card")
        #expect(h.presenter.asked.isEmpty)
    }

    @Test func aRememberedAnswerLetsAnAskingReadRunBesideOthers() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let external = ToolGate(approver: h.approver, trace: h.trace, caller: "external", askReads: true)
        let tool = FilesTool(gate: external, paths: h.paths, process: h.process, workspace: h.workspace)
        let arguments = FilesArguments(action: .list, path: "/var/log")
        #expect(await tool.runsUnasked(arguments) == false)
        try h.settings.update { $0.alwaysAllow = ["files.list#read@/var/log"] }
        #expect(await tool.runsUnasked(arguments))
    }

    @Test func aGrantHeldReadByAnExternalCallerAsksBeforeItRuns() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        let chat = ContactsTool(gate: h.gate, store: h.contacts)
        let external = ContactsTool(gate: ToolGate(approver: h.approver, trace: h.trace, caller: "external", askReads: true), store: h.contacts)
        #expect(await chat.runsUnasked(.init(query: "ana")))
        #expect(await external.runsUnasked(.init(query: "ana")) == false)
    }

    @Test func calendarAndRemindersListAndSearchRunBesideOthersButNoEditDoes() async throws {
        let h = Harness()
        defer { h.cleanUp() }
        for action in [RecordAction.list, .search] {
            #expect(await h.calendarTool.runsUnasked(.init(action: CalendarAction(rawValue: action.rawValue)!, query: "x")), Comment(rawValue: action.rawValue))
            #expect(await h.remindersTool.runsUnasked(.init(action: action, query: "x")), Comment(rawValue: action.rawValue))
        }
        #expect(await h.calendarTool.runsUnasked(.init(action: .free)))
        for action in [RecordAction.create, .update, .delete] {
            #expect(await h.calendarTool.runsUnasked(.init(action: CalendarAction(rawValue: action.rawValue)!, start: "tomorrow 3pm", id: "1", title: "t")) == false, Comment(rawValue: action.rawValue))
            #expect(await h.remindersTool.runsUnasked(.init(action: action, id: "1", title: "t")) == false, Comment(rawValue: action.rawValue))
        }
    }
}
