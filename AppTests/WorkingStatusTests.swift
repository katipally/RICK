@testable import Rick
import Foundation
import RChat
import RHome
import RStore
import XCTest

@MainActor
final class WorkingStatusTests: XCTestCase {
    private func makeChat() throws -> (ChatStore, URL) {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("rick-working-test-\(UUID().uuidString)")
        let home = RickHome(root: root)
        try home.prepare()
        let database = try RickDatabase.inMemory()
        return (ChatStore(core: RickCore(database: database, home: home), sessions: SessionManager(database: database)), root)
    }

    private func started(_ name: String, _ argument: String = "") -> RickEvent {
        .toolStarted(name: name, id: "1", argument: argument)
    }

    func testEveryToolRickRegistersHasAFriendlyLabel() {
        let titles: [String: String] = [
            "shell": "Running a command", "files": "Working with files", "computer": "Using your Mac",
            "screen_context": "Reviewing your screen", "desktop_worker": "Delegating",
            "read_skill": "Reading a skill", "find_mcp_tools": "Calling a tool", "call_mcp_tool": "Calling a tool",
            "mcp_github_search": "Calling a tool", "calendar": "Checking your calendar", "mail": "Working with mail",
            "window_dom": "Using the browser", "update_plan": "Planning", "board_draw": "Marking your screen", "board_clear": "Clearing your screen", "something_new": "Working",
            "remember": "Remembering", "recall": "Recalling", "forget": "Forgetting", "find_tools": "Looking for a tool", "use_tool": "Working"
        ]
        for (name, title) in titles { XCTAssertEqual(WorkingStatus.tool(name, argument: "").title, title, name) }
    }

    func testWebLabelFollowsActionAndDropsTheActionWord() {
        XCTAssertEqual(WorkingStatus.tool("web", argument: "search swift testing").title, "Searching the web: swift testing")
        XCTAssertEqual(WorkingStatus.tool("web", argument: "fetch apple.com").title, "Reading a page: apple.com")
    }

    func testDetailIsTruncatedToThirtySixCharacters() {
        let title = WorkingStatus.tool("web", argument: "search " + String(repeating: "a", count: 80)).title
        XCTAssertEqual(title, "Searching the web: " + String(repeating: "a", count: 35) + "…")
        XCTAssertEqual(WorkingStatus.tool("web", argument: "search " + String(repeating: "b", count: 36)).title.count, "Searching the web: ".count + 36)
    }

    func testMacActionsShowTheOperationAndAppButNeverTheTarget() {
        XCTAssertEqual(WorkingStatus.tool("act", argument: "Type into textfield “hunter2 is my password” · Notes").title, "Typing in Notes")
        XCTAssertEqual(WorkingStatus.tool("act", argument: "Replace text in textarea “secret” · Mail").title, "Typing in Mail")
        XCTAssertEqual(WorkingStatus.tool("act", argument: "Press button “Send” · Mail").title, "Pressing a control in Mail")
        XCTAssertEqual(WorkingStatus.tool("act", argument: "Open Safari").title, "Opening an app")
        XCTAssertEqual(WorkingStatus.tool("computer", argument: #"{"op":"type","text":"hunter2"}"#).title, "Using your Mac")
        XCTAssertEqual(WorkingStatus.tool("act", argument: "Type into textfield · " + String(repeating: "a", count: 80)).title, "Typing in " + String(repeating: "a", count: 35) + "…")
    }

    func testAStepWithNoAppNeverTakesAnAppFromInsideTheTarget() {
        XCTAssertEqual(WorkingStatus.tool("act", argument: "Type into textfield “a · secret”").title, "Typing")
        XCTAssertEqual(WorkingStatus.tool("act", argument: "Type into textfield “a · secret").title, "Typing")
        XCTAssertEqual(WorkingStatus.tool("act", argument: "Type into textfield “a · b” · Notes").title, "Typing in Notes")
        XCTAssertEqual(WorkingStatus.tool("act", argument: "Press button · x · y").title, "Pressing a control")
    }

    func testMemoryAndToolSearchLabelsNeverShowTheirArgument() {
        XCTAssertEqual(WorkingStatus.tool("remember", argument: "my passport number is 123").title, "Remembering")
        XCTAssertEqual(WorkingStatus.tool("recall", argument: "passport").title, "Recalling")
        XCTAssertEqual(WorkingStatus.tool("use_tool", argument: "github_search").title, "Working")
    }

    func testPrivateArgumentsAreNeverShown() {
        XCTAssertEqual(WorkingStatus.tool("clipboard", argument: "write hunter2").title, "Using the clipboard")
    }

    func testEventMapping() {
        XCTAssertEqual(WorkingStatus(.turnStarted(attempt: 1)), .thinking)
        XCTAssertEqual(WorkingStatus(.thinkingSnapshot(text: "hm")), .thinking)
        XCTAssertEqual(WorkingStatus(.textSnapshot(text: "Hi")), .writing)
        XCTAssertNil(WorkingStatus(.textSnapshot(text: "")))
        XCTAssertEqual(WorkingStatus(started("shell", "run ls"))?.title, "Running a command: ls")
        XCTAssertNil(WorkingStatus(.toolFinished(name: "web", id: "1", status: .done, result: "", ms: 0)))
        XCTAssertNil(WorkingStatus(.turnEnded(status: .completed, outcome: .completed)))
    }

    func testStatusFollowsTheRunAndHoldsForTheMinimumBeforeClearing() async throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertNil(chat.foregroundStatus)
        chat.beginWorking()
        XCTAssertEqual(chat.foregroundStatus, .thinking)
        chat.track(started("web", "search foo"))
        XCTAssertEqual(chat.foregroundStatus?.title, "Searching the web: foo")
        chat.track(.textSnapshot(text: "Answer"))
        XCTAssertEqual(chat.foregroundStatus, .writing)
        chat.track(.turnEnded(status: .completed, outcome: .completed))
        XCTAssertEqual(chat.foregroundStatus, .writing, "a fast reply still shows the bar")
        chat.track(.thinkingSnapshot(text: "late"))
        XCTAssertEqual(chat.foregroundStatus, .writing, "events during the hold do not change it")
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertNil(chat.foregroundStatus)
    }

    func testStopIsOnlyOfferedWhileTheRunIsLive() async throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertFalse(chat.canStop)
        chat.beginWorking()
        XCTAssertTrue(chat.canStop)
        chat.track(.turnEnded(status: .completed, outcome: .completed))
        XCTAssertNotNil(chat.foregroundStatus, "the status is still held")
        XCTAssertFalse(chat.canStop)
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertFalse(chat.canStop)
    }

    func testClearsImmediatelyOnceTheMinimumHasPassedAndOnFailure() async throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        chat.beginWorking()
        try await Task.sleep(for: .milliseconds(600))
        chat.track(.failed(message: "boom"))
        XCTAssertNil(chat.foregroundStatus)
        chat.track(.turnStarted(attempt: 1))
        XCTAssertNil(chat.foregroundStatus, "events outside a run never revive the status")
    }

    func testNewRunCancelsTheHold() async throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        chat.beginWorking()
        chat.endWorking()
        chat.beginWorking()
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(chat.foregroundStatus, .thinking)
    }
}
