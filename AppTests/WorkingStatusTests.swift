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
            "window_dom": "Using the browser", "update_plan": "Planning", "board": "Marking your screen", "something_new": "Working",
            "memory": "Recalling", "timeline": "Searching your timeline", "find_tools": "Looking for a tool", "use_tool": "Working",
            "browse": "Using Chrome", "schedule": "Scheduling", "task": "Working with a task", "card": "Making a card"
        ]
        for (name, title) in titles { XCTAssertEqual(WorkingStatus.tool(name, argument: "").title, title, name) }
    }

    func testStartingATaskIsToldApartFromManagingOne() {
        XCTAssertEqual(WorkingStatus.tool("task", argument: "start Check the build").title, "Handing off a task")
        XCTAssertEqual(WorkingStatus.tool("task", argument: "steer t_1").title, "Working with a task")
    }

    func testOnlyToolsThatWorkInAnAppAskForTheComputerUseLine() {
        for name in ["act", "observe", "window_dom"] { XCTAssertTrue(WorkingStatus.tool(name, argument: #"click "Send" in Mail"#).onMac, name) }
        for name in ["shell", "web", "board", "something_new"] { XCTAssertFalse(WorkingStatus.tool(name, argument: "").onMac, name) }
        XCTAssertFalse(WorkingStatus.thinking.onMac)
        XCTAssertFalse(WorkingStatus.writing.onMac)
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
        XCTAssertEqual(WorkingStatus.tool("act", argument: #"type "hunter2 is in my password" into element s0000002a:11 in Notes"#).title, "Typing in Notes")
        XCTAssertEqual(WorkingStatus.tool("act", argument: #"set element s0000002a:4 to "secret" in Mail"#).title, "Setting a value in Mail")
        XCTAssertEqual(WorkingStatus.tool("act", argument: "press CMD+S in Mail").title, "Pressing a key in Mail")
        XCTAssertEqual(WorkingStatus.tool("act", argument: "choose menu Edit > Select All in Pages").title, "Choosing a menu item in Pages")
        XCTAssertEqual(WorkingStatus.tool("act", argument: "scroll down in Safari").title, "Scrolling in Safari")
        XCTAssertEqual(WorkingStatus.tool("act", argument: "drag from 1,2 to 3,4 in Finder").title, "Dragging in Finder")
        XCTAssertEqual(WorkingStatus.tool("act", argument: "launch Safari").title, "Opening an app")
        XCTAssertEqual(WorkingStatus.tool("computer", argument: #"{"op":"type","text":"hunter2"}"#).title, "Using your Mac")
        XCTAssertEqual(WorkingStatus.tool("act", argument: "type \"x\" into the focused field in " + String(repeating: "a", count: 80)).title, "Typing in " + String(repeating: "a", count: 35) + "…")
    }

    func testAClickNamesTheControlAndTheApp() {
        XCTAssertEqual(WorkingStatus.tool("act", argument: #"click "Save" in Notes"#).title, "Clicking Save in Notes")
        XCTAssertEqual(WorkingStatus.tool("act", argument: #"click "Sign in" in Notes"#).title, "Clicking Sign in in Notes")
        XCTAssertEqual(WorkingStatus.tool("act", argument: "click element s0000002a:11 in Notes").title, "Clicking a control in Notes")
        XCTAssertEqual(WorkingStatus.tool("act", argument: "click at 10,20 in Notes").title, "Clicking a control in Notes")
        XCTAssertEqual(WorkingStatus.tool("act", argument: #"click "Save" in"#).title, "Clicking Save")
    }

    func testABundleIdShowsAsTheAppsName() {
        XCTAssertEqual(WorkingStatus.tool("act", argument: "click element s0000000f:19 in com.apple.TextEdit").title, "Clicking a control in TextEdit")
        XCTAssertEqual(WorkingStatus.tool("act", argument: #"click "Save" in com.apple.TextEdit"#).title, "Clicking Save in TextEdit")
        XCTAssertEqual(WorkingStatus.tool("act", argument: #"click "Learn 'more'" in com.apple.TextEdit"#).title, "Clicking Learn 'more' in TextEdit")
        XCTAssertEqual(WorkingStatus.tool("act", argument: "type \"x\" into the focused field in com.apple.TextEdit").title, "Typing in TextEdit")
        XCTAssertEqual(WorkingStatus.tool("act", argument: "click element s1:2 in com.example.NotInstalled").title, "Clicking a control in com.example.NotInstalled")
        XCTAssertEqual(WorkingStatus.displayName(ofApp: "Google Chrome"), "Google Chrome")
        XCTAssertEqual(WorkingStatus.displayName(ofApp: "com.apple.TextEdit"), "TextEdit")
    }

    func testAnApprovalNamesAnInstalledAppByItsNameAndLeavesEverythingElseAlone() {
        XCTAssertEqual(WorkingStatus.namingApps(in: #"First action: click "Send" in com.apple.TextEdit."#), #"First action: click "Send" in TextEdit."#)
        XCTAssertEqual(WorkingStatus.namingApps(in: "Use com.apple.TextEdit? Then com.apple.TextEdit again"), "Use TextEdit? Then TextEdit again")
        XCTAssertEqual(WorkingStatus.namingApps(in: "open com.example.NotInstalled and docs.example.org/page, e.g. Notes."), "open com.example.NotInstalled and docs.example.org/page, e.g. Notes.")
        XCTAssertEqual(WorkingStatus.namingApps(in: ""), "")
    }

    func testAStepWithNoAppNeverTakesAnAppFromInsideTheTarget() {
        XCTAssertEqual(WorkingStatus.tool("act", argument: #"type "a in secret" into the focused field in"#).title, "Typing")
        XCTAssertEqual(WorkingStatus.tool("act", argument: #"type "a in secret into the focused field in"#).title, "Typing")
        XCTAssertEqual(WorkingStatus.tool("act", argument: #"type "a in b" into the focused field in Notes"#).title, "Typing in Notes")
        XCTAssertEqual(WorkingStatus.tool("act", argument: "press ESC in").title, "Pressing a key")
    }

    func testTypedTextThatHadQuotesAndAnInStaysHiddenOnceTheIntentStripsTheQuotes() {
        XCTAssertEqual(WorkingStatus.tool("act", argument: #"type "she said 'pay in cash' ok" into "Memo 'in' red" in Notes"#).title, "Typing in Notes")
        XCTAssertEqual(WorkingStatus.tool("act", argument: #"type "she said 'pay in cash' ok" into the focused field in Notes"#).title, "Typing in Notes")
    }

    func testMemoryAndToolSearchLabelsNeverShowTheirArgument() {
        XCTAssertEqual(WorkingStatus.tool("memory", argument: "save my passport number is 123").title, "Remembering")
        XCTAssertEqual(WorkingStatus.tool("memory", argument: "search passport").title, "Recalling")
        XCTAssertEqual(WorkingStatus.tool("memory", argument: "delete passport").title, "Forgetting")
        XCTAssertEqual(WorkingStatus.tool("board", argument: "clear all").title, "Clearing your screen")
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
