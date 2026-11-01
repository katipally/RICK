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
            "computer_use": "Using your Mac", "screen_context": "Reviewing your screen", "delegate_task": "Delegating",
            "read_skill": "Reading a skill", "find_mcp_tools": "Calling a tool", "call_mcp_tool": "Calling a tool",
            "mcp_github_search": "Calling a tool", "calendar": "Checking your calendar", "mail": "Working with mail",
            "browser": "Using the browser", "something_new": "Working"
        ]
        for (name, title) in titles { XCTAssertEqual(WorkingStatus.tool(name, argument: "").title, title, name) }
    }

    func testWebLabelFollowsActionAndDropsTheActionWord() {
        XCTAssertEqual(WorkingStatus.tool("web", argument: "search swift testing").title, "Searching the web: swift testing")
        XCTAssertEqual(WorkingStatus.tool("web", argument: "fetch apple.com").title, "Reading a page: apple.com")
    }

    func testDetailIsTruncatedToThirtySixCharacters() {
        let long = String(repeating: "a", count: 80)
        let title = WorkingStatus.tool("computer_use", argument: long).title
        XCTAssertEqual(title, "Using your Mac: " + String(repeating: "a", count: 35) + "…")
        XCTAssertEqual(WorkingStatus.tool("computer_use", argument: String(repeating: "b", count: 36)).title.count, "Using your Mac: ".count + 36)
    }

    func testPrivateArgumentsAreNeverShown() {
        XCTAssertEqual(WorkingStatus.tool("clipboard", argument: "write hunter2").title, "Using the clipboard")
        XCTAssertEqual(WorkingStatus.tool("type_text", argument: "my password").title, "Using your Mac")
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
