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
            "shell": "Running a command", "files": "Working with files", "click": "Clicking",
            "get_window_state": "Reading window", "desktop_worker": "Delegating",
            "read_skill": "Reading a skill",
            "mcp_github_search": "Calling a tool", "calendar": "Checking your calendar", "mail": "Working with mail",
            "update_plan": "Planning", "board": "Marking your screen", "something_new": "Working", "generate_image": "Making a picture",
            "memory": "Recalling",
            "browse": "Using Chrome", "schedule": "Scheduling", "task": "Working with a task", "card": "Making a card", "system": "Changing a Mac setting"
        ]
        for (name, title) in titles { XCTAssertEqual(WorkingStatus.tool(name, argument: "").title, title, name) }
    }

    func testAnAppCommandNamesTheAppAndNeverItsArguments() {
        XCTAssertEqual(WorkingStatus.tool("app", argument: "run Notes create-note").title, "Running a Notes command")
        XCTAssertEqual(WorkingStatus.tool("app", argument: "run Visual Studio Code open-file").title, "Running a Visual Studio Code command")
        XCTAssertEqual(WorkingStatus.tool("app", argument: "run Finder reveal").title, "Running a Finder command")
        XCTAssertEqual(WorkingStatus.tool("app", argument: "help Notes").title, "Using Notes")
        XCTAssertEqual(WorkingStatus.tool("app", argument: "connect Notes").title, "Using Notes")
        XCTAssertEqual(WorkingStatus.tool("app", argument: "list").title, "Checking your apps")
        XCTAssertEqual(WorkingStatus.tool("app", argument: "discover presentation slides").title, "Finding apps")
        XCTAssertEqual(WorkingStatus.tool("app", argument: "run").title, "Using an app")
        XCTAssertEqual(WorkingStatus.tool("app", argument: "").title, "Using an app")
        XCTAssertFalse(WorkingStatus.tool("app", argument: "run Notes create-note").onMac)
    }

    func testADriverToolShowsTheLineItReportsAndAnyEmptyOneItsOwnWords() {
        XCTAssertEqual(WorkingStatus.tool("click", argument: "Clicking New page in Notion").title, "Clicking New page in Notion")
        XCTAssertEqual(WorkingStatus.tool("hotkey", argument: "Pressing ⌘N").title, "Pressing ⌘N")
        XCTAssertEqual(WorkingStatus.tool("launch_app", argument: "Opening com.apple.TextEdit").title, "Opening TextEdit", "a bundle id is shown as the app's name")
        XCTAssertEqual(WorkingStatus.tool("run_steps", argument: "Clicking New page in Notion +2\nsecond line").title, "Clicking New page in Notion +2")
        XCTAssertEqual(WorkingStatus.tool("invoke_menu", argument: "").title, "Choosing a menu item")
        XCTAssertEqual(WorkingStatus.tool("run_steps", argument: "").title, "Running steps")
        for name in DriverToolNames.all {
            let status = WorkingStatus.tool(name, argument: "")
            XCTAssertTrue(status.onMac, name)
            XCTAssertFalse(status.title.isEmpty || status.title == "Working", name)
        }
    }

    func testADriverToolStartReachesTheFeedAndTheNarrationAfterItNeverShowsWriting() {
        let start = ContinuousClock.now
        var feed = makeFeed(at: start)
        _ = feed.apply(.textSnapshot(text: String(repeating: "word ", count: 40)), at: start)
        _ = feed.apply(started("type_text", "Typing in Notion"), at: start)
        XCTAssertEqual(feed.shown?.title, "Typing in Notion")
        XCTAssertTrue(feed.shown?.onMac == true)
        _ = feed.apply(.textSnapshot(text: String(repeating: "word ", count: 80)), at: start)
        XCTAssertEqual(feed.shown?.title, "Typing in Notion", "text while a driver call runs is not the reply")
    }

    func testOnlyARunThatUsedTheComputerReportsHowItEndedToThePill() throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        func reply(using tool: String?) -> [DisplayMessage] {
            [DisplayMessage(id: "a", role: .assistant, reply: Reply(blocks: (tool.map { [.tool(ToolStep(name: $0, status: .done))] } ?? []) + [.text("All set.")], end: .complete))]
        }
        chat.outcome = (.couldNot, "Notion never opened")
        chat.messages = reply(using: nil)
        XCTAssertNil(chat.computerOutcome, "a plain reply keeps the pill it always had")
        chat.messages = reply(using: "shell")
        XCTAssertNil(chat.computerOutcome)
        for tool in ["click", "get_window_state", "run_steps", "desktop_worker"] {
            chat.messages = reply(using: tool)
            XCTAssertEqual(chat.computerOutcome?.kind, .couldNot, tool)
            XCTAssertEqual(chat.computerOutcome?.detail, "Notion never opened", tool)
        }
        chat.outcome = nil
        XCTAssertNil(chat.computerOutcome, "a run with no stated outcome says nothing")
        chat.outcome = (.done, nil)
        XCTAssertEqual(chat.computerOutcome?.kind, .done)
        chat.beginWorking()
        XCTAssertNil(chat.computerOutcome, "a new run starts without the last one's outcome")
    }

    func testStartingATaskIsToldApartFromManagingOne() {
        XCTAssertEqual(WorkingStatus.tool("task", argument: "start Check the build").title, "Handing off a task")
        XCTAssertEqual(WorkingStatus.tool("task", argument: "steer t_1").title, "Working with a task")
    }

    func testOnlyToolsThatWorkInAnAppAskForTheComputerUseLine() {
        for name in ["click", "get_window_state"] { XCTAssertTrue(WorkingStatus.tool(name, argument: #"click "Send" in Mail"#).onMac, name) }
        for name in ["shell", "web", "board", "something_new"] { XCTAssertFalse(WorkingStatus.tool(name, argument: "").onMac, name) }
        XCTAssertFalse(WorkingStatus.thinking.onMac)
        XCTAssertFalse(WorkingStatus.replying.onMac)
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

    func testABundleIdShowsAsTheAppsName() {
        XCTAssertEqual(WorkingStatus.displayName(ofApp: "Google Chrome"), "Google Chrome")
        XCTAssertEqual(WorkingStatus.displayName(ofApp: "com.apple.TextEdit"), "TextEdit")
    }

    func testAnApprovalNamesAnInstalledAppByItsNameAndLeavesEverythingElseAlone() {
        XCTAssertEqual(WorkingStatus.namingApps(in: #"First action: click "Send" in com.apple.TextEdit."#), #"First action: click "Send" in TextEdit."#)
        XCTAssertEqual(WorkingStatus.namingApps(in: "Use com.apple.TextEdit? Then com.apple.TextEdit again"), "Use TextEdit? Then TextEdit again")
        XCTAssertEqual(WorkingStatus.namingApps(in: "open com.example.NotInstalled and docs.example.org/page, e.g. Notes."), "open com.example.NotInstalled and docs.example.org/page, e.g. Notes.")
        XCTAssertEqual(WorkingStatus.namingApps(in: ""), "")
    }

    func testMemoryAndToolSearchLabelsNeverShowTheirArgument() {
        XCTAssertEqual(WorkingStatus.tool("memory", argument: "save my passport number is 123").title, "Remembering")
        XCTAssertEqual(WorkingStatus.tool("memory", argument: "search passport").title, "Recalling")
        XCTAssertEqual(WorkingStatus.tool("memory", argument: "delete passport").title, "Forgetting")
        XCTAssertEqual(WorkingStatus.tool("board", argument: "clear all").title, "Clearing your screen")
    }

    func testToolsSayWhatTheyDoByAction() {
        let lines: [(String, String, String)] = [
            ("calendar", "list", "Checking your calendar"), ("calendar", "create Standup", "Adding an event: Standup"), ("calendar", "delete Standup", "Removing an event: Standup"),
            ("reminders", "list", "Checking reminders"), ("reminders", "create Groceries", "Adding reminders: Groceries"),
            ("files", "read notes.md", "Reading a file: notes.md"), ("files", "write notes.md", "Editing a file: notes.md"), ("files", "search invoice", "Looking for files: invoice"),
            ("mail", "inbox", "Reading mail"), ("mail", "send bob@example.com", "Sending mail"), ("mail", "draft", "Writing mail"),
            ("web", "search swift testing", "Searching the web: swift testing"), ("web", "fetch apple.com", "Reading a page: apple.com")
        ]
        for (name, argument, title) in lines { XCTAssertEqual(WorkingStatus.tool(name, argument: argument).title, title, "\(name) \(argument)") }
    }

    func testPrivateArgumentsAreNeverShown() {
        XCTAssertEqual(WorkingStatus.tool("clipboard", argument: "write hunter2").title, "Using the clipboard")
    }

    func testEventMapping() {
        XCTAssertEqual(WorkingStatus(.turnStarted(attempt: 1)), .thinking)
        XCTAssertEqual(WorkingStatus(.thinkingSnapshot(text: "hm")), .thinking)
        XCTAssertNil(WorkingStatus(.textSnapshot(text: "Hi")), "whether text is the reply is the feed's call, not the event's")
        XCTAssertEqual(WorkingStatus(started("shell", "run ls"))?.title, "Running a command: ls")
        XCTAssertNil(WorkingStatus(.toolFinished(name: "web", id: "1", status: .done, result: "", ms: 0)))
        XCTAssertNil(WorkingStatus(.turnEnded(status: .completed, outcome: .completed)))
    }

    func testStatusFollowsTheRunAndHoldsForTheMinimumBeforeClearing() async throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertNil(chat.foregroundStatus)
        chat.beginWorking()
        chat.feed.hold = .zero
        XCTAssertEqual(chat.foregroundStatus, .thinking)
        chat.track(started("web", "search foo"))
        XCTAssertEqual(chat.foregroundStatus?.title, "Searching the web: foo")
        chat.track(.toolFinished(name: "web", id: "1", status: .done, result: "", ms: 0))
        chat.track(.textSnapshot(text: String(repeating: "Answer ", count: 30)))
        XCTAssertEqual(chat.foregroundStatus, .replying)
        chat.track(.turnEnded(status: .completed, outcome: .completed))
        XCTAssertEqual(chat.foregroundStatus, .replying, "a fast reply still shows the bar")
        chat.track(.thinkingSnapshot(text: "late"))
        XCTAssertEqual(chat.foregroundStatus, .replying, "events during the hold do not change it")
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

    func testAStatusThatArrivesBeforeTheMinimumWaitsAndShowsOnlyTheNewestOne() async throws {
        let (chat, root) = try makeChat()
        defer { try? FileManager.default.removeItem(at: root) }
        chat.beginWorking()
        chat.track(started("web", "search foo"))
        chat.track(started("files", "read a.md"))
        chat.track(started("calendar", "list"))
        XCTAssertEqual(chat.foregroundStatus?.title, "Searching the web: foo", "later statuses wait out the minimum")
        try await Task.sleep(for: StatusFeed.minimumShown + .milliseconds(300))
        XCTAssertEqual(chat.foregroundStatus?.title, "Checking your calendar", "the one that was skipped never flashes")
    }

    // MARK: - StatusFeed

    private func makeFeed(hold: Duration = .zero, at start: ContinuousClock.Instant) -> StatusFeed {
        var feed = StatusFeed()
        feed.hold = hold
        feed.begin(at: start)
        return feed
    }

    private func finished(_ id: String = "1", _ name: String = "web") -> RickEvent {
        .toolFinished(name: name, id: id, status: .done, result: "", ms: 0)
    }

    func testNarrationNeverReplacesTheStepOnScreen() {
        let start = ContinuousClock.now
        var feed = makeFeed(at: start)
        let narration = "Let me look that up for you, one moment."
        _ = feed.apply(.textSnapshot(text: narration), at: start)
        XCTAssertEqual(feed.shown, .thinking, "nothing specific is known yet")
        _ = feed.apply(started("click", "Typing in Notion"), at: start)
        XCTAssertEqual(feed.shown?.title, "Typing in Notion")
        _ = feed.apply(.textSnapshot(text: narration + String(repeating: " Now the page itself.", count: 10)), at: start)
        XCTAssertEqual(feed.shown?.title, "Typing in Notion", "long narration beside a running step does not replace it")
        _ = feed.apply(finished("1", "click"), at: start)
        _ = feed.apply(.thinkingSnapshot(text: "hm"), at: start)
        XCTAssertEqual(feed.shown?.title, "Typing in Notion", "the line stays until a new step starts")
        XCTAssertEqual(feed.shown?.finished, true)
        XCTAssertNotEqual(feed.shown, .replying)
        _ = feed.apply(started("click", "Clicking Save in Notion"), at: start)
        XCTAssertEqual(feed.shown, WorkingStatus.tool("click", argument: "Clicking Save in Notion"))
    }

    func testOnlyTextPastNarrationLengthInTheLastRoundShowsReplying() {
        let start = ContinuousClock.now
        var feed = makeFeed(at: start)
        let earlier = String(repeating: "a", count: StatusFeed.replyLength - 20)
        _ = feed.apply(.textSnapshot(text: earlier), at: start)
        _ = feed.apply(started("files", "read a.md"), at: start)
        _ = feed.apply(finished("1", "files"), at: start)
        _ = feed.apply(.textSnapshot(text: earlier + String(repeating: "b", count: StatusFeed.replyLength - 20)), at: start)
        XCTAssertNotEqual(feed.shown, .replying, "text from the round before does not count toward this one")
        _ = feed.apply(.textSnapshot(text: earlier + String(repeating: "b", count: StatusFeed.replyLength)), at: start)
        XCTAssertEqual(feed.shown, .replying, "the final stream is the reply")
        _ = feed.apply(.thinkingSnapshot(text: "hm"), at: start)
        XCTAssertEqual(feed.shown, .replying, "a reply that is streaming does not fall back to thinking")
    }

    func testATextOnlyReplyShowsReplyingOnceItIsLongEnoughAndThinkingUntilThen() {
        let start = ContinuousClock.now
        var feed = makeFeed(at: start)
        _ = feed.apply(.thinkingSnapshot(text: "hm"), at: start)
        XCTAssertEqual(feed.shown, .thinking)
        _ = feed.apply(.textSnapshot(text: "Short start"), at: start)
        XCTAssertEqual(feed.shown, .thinking)
        _ = feed.apply(.textSnapshot(text: String(repeating: "word ", count: 40)), at: start)
        XCTAssertEqual(feed.shown, .replying)
    }

    func testNoEventSequenceEverTitlesTheStatusWritingAnswer() {
        let start = ContinuousClock.now
        var feed = makeFeed(at: start)
        let events: [RickEvent] = [.turnStarted(attempt: 1), .thinkingSnapshot(text: "hm"), .textSnapshot(text: String(repeating: "word ", count: 80)), started("web", "search foo"), finished(), .textSnapshot(text: String(repeating: "word ", count: 200)), .turnEnded(status: .completed, outcome: .completed)]
        for event in events {
            _ = feed.apply(event, at: start)
            XCTAssertNotEqual(feed.shown?.title, "Writing answer")
        }
    }

    func testTheSameStatusIsNeverShownTwiceAndEachHoldsForTheMinimum() {
        let start = ContinuousClock.now
        var feed = makeFeed(hold: .milliseconds(700), at: start)
        XCTAssertNil(feed.apply(started("click", "Clicking Save in Notes"), at: start), "the first real status replaces the opening Thinking at once")
        XCTAssertEqual(feed.shown?.title, "Clicking Save in Notes")
        XCTAssertNil(feed.apply(started("click", "Clicking Save in Notes"), at: start + .milliseconds(100)), "the same line again is not a change")
        XCTAssertEqual(feed.apply(.toolFinished(name: "click", id: "1", status: .done, result: "", ms: 0), at: start + .milliseconds(150)) ?? .zero, .milliseconds(550), "a different status waits out what is left of the minimum")
        XCTAssertEqual(feed.shown?.title, "Clicking Save in Notes")
    }

    func testANewStatusWaitsOutTheMinimumThenTheNewestOfThoseWaitingShows() throws {
        let start = ContinuousClock.now
        var feed = makeFeed(hold: .milliseconds(700), at: start)
        _ = feed.apply(started("web", "search foo"), at: start)
        let wait = try XCTUnwrap(feed.apply(started("files", "read a.md"), at: start + .milliseconds(100)))
        XCTAssertEqual(wait, .milliseconds(600))
        _ = feed.apply(started("calendar", "list"), at: start + .milliseconds(200))
        XCTAssertEqual(feed.shown?.title, "Searching the web: foo")
        XCTAssertNil(feed.settle(at: start + .milliseconds(700)))
        XCTAssertEqual(feed.shown?.title, "Checking your calendar")
    }

    func testAWaitingStatusThatCameBackToTheShownOneIsDropped() {
        let start = ContinuousClock.now
        var feed = makeFeed(hold: .milliseconds(700), at: start)
        _ = feed.apply(started("web", "search foo"), at: start)
        _ = feed.apply(.toolFinished(name: "web", id: "1", status: .done, result: "", ms: 0), at: start + .milliseconds(100))
        _ = feed.apply(started("web", "search foo"), at: start + .milliseconds(200))
        XCTAssertNil(feed.settle(at: start + .milliseconds(800)))
        XCTAssertEqual(feed.shown?.title, "Searching the web: foo")
    }

    func testParallelToolsStayOnTheLatestUntilTheLastOneFinishes() {
        let start = ContinuousClock.now
        var feed = makeFeed(at: start)
        _ = feed.apply(.toolStarted(name: "web", id: "a", argument: "search foo"), at: start)
        _ = feed.apply(.toolStarted(name: "files", id: "b", argument: "read a.md"), at: start)
        _ = feed.apply(.toolFinished(name: "web", id: "a", status: .done, result: "", ms: 0), at: start)
        XCTAssertEqual(feed.shown?.title, "Reading a file: a.md")
        XCTAssertEqual(feed.shown?.finished, false)
        _ = feed.apply(.toolFinished(name: "files", id: "b", status: .done, result: "", ms: 0), at: start)
        XCTAssertEqual(feed.shown?.title, "Reading a file: a.md", "the last step's line stays once every step has ended")
        XCTAssertEqual(feed.shown?.finished, true)
    }
}
