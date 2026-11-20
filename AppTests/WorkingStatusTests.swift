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
            "read_skill": "Reading a skill",
            "mcp_github_search": "Calling a tool", "calendar": "Checking your calendar", "mail": "Working with mail",
            "window_dom": "Using the browser", "update_plan": "Planning", "board": "Marking your screen", "something_new": "Working", "generate_image": "Making a picture",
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
        XCTAssertEqual(WorkingStatus.tool("act", argument: "launch Safari").title, "Opening Safari")
        XCTAssertEqual(WorkingStatus.tool("act", argument: "launch").title, "Opening an app")
        XCTAssertEqual(WorkingStatus.tool("act", argument: "hover at 10,20 in Safari").title, "Pointing in Safari")
        XCTAssertEqual(WorkingStatus.tool("act", argument: "minimize the window of Safari").title, "Adjusting a window in Safari")
        XCTAssertEqual(WorkingStatus.tool("act", argument: #"type "open the window of a vault" into the focused field in Notes"#).title, "Typing in Notes")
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
    }

    func testReadingAnAppNamesTheAppAndNotTheSearchAfterIt() {
        XCTAssertEqual(WorkingStatus.tool("observe", argument: "get_window_state com.apple.TextEdit").title, "Reading TextEdit")
        XCTAssertEqual(WorkingStatus.tool("observe", argument: "get_window_state com.apple.TextEdit sign in|password").title, "Reading TextEdit")
        XCTAssertEqual(WorkingStatus.tool("observe", argument: "windows Safari").title, "Reading Safari")
        XCTAssertEqual(WorkingStatus.tool("observe", argument: "get_window_state").title, "Reading a window")
        XCTAssertEqual(WorkingStatus.tool("observe", argument: "apps").title, "Checking your apps")
        XCTAssertEqual(WorkingStatus.tool("act", argument: "quit Safari").title, "Quitting Safari")
        XCTAssertTrue(WorkingStatus.tool("observe", argument: "windows Safari").onMac)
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

    func testNarrationBeforeAToolNeverShowsWriting() {
        let start = ContinuousClock.now
        var feed = makeFeed(at: start)
        let narration = "Let me look that up for you, one moment."
        _ = feed.apply(.textSnapshot(text: narration), at: start)
        XCTAssertEqual(feed.shown, .thinking)
        _ = feed.apply(started("web", "search foo"), at: start)
        XCTAssertEqual(feed.shown?.title, "Searching the web: foo")
        _ = feed.apply(.toolFinished(name: "web", id: "1", status: .done, result: "", ms: 0), at: start)
        XCTAssertEqual(feed.shown, .thinking, "between tools Rick is thinking, not writing")
        _ = feed.apply(.textSnapshot(text: narration + " Now the page itself."), at: start)
        XCTAssertNotEqual(feed.shown, .writing)
    }

    func testOnlyTextPastNarrationLengthInTheLastRoundShowsWriting() {
        let start = ContinuousClock.now
        var feed = makeFeed(at: start)
        let earlier = String(repeating: "a", count: StatusFeed.replyLength - 20)
        _ = feed.apply(.textSnapshot(text: earlier), at: start)
        _ = feed.apply(started("files", "read a.md"), at: start)
        _ = feed.apply(.toolFinished(name: "files", id: "1", status: .done, result: "", ms: 0), at: start)
        _ = feed.apply(.textSnapshot(text: earlier + String(repeating: "b", count: StatusFeed.replyLength - 20)), at: start)
        XCTAssertNotEqual(feed.shown, .writing, "text from the round before does not count toward this one")
        _ = feed.apply(.textSnapshot(text: earlier + String(repeating: "b", count: StatusFeed.replyLength)), at: start)
        XCTAssertEqual(feed.shown, .writing, "the final stream is the reply")
        _ = feed.apply(.thinkingSnapshot(text: "hm"), at: start)
        XCTAssertEqual(feed.shown, .writing, "a reply that is streaming does not fall back to thinking")
    }

    func testATextOnlyReplyShowsWritingOnceItIsLongEnough() {
        let start = ContinuousClock.now
        var feed = makeFeed(at: start)
        _ = feed.apply(.thinkingSnapshot(text: "hm"), at: start)
        XCTAssertEqual(feed.shown, .thinking)
        _ = feed.apply(.textSnapshot(text: String(repeating: "word ", count: 40)), at: start)
        XCTAssertEqual(feed.shown, .writing)
    }

    func testTheSameStatusIsNeverShownTwiceAndEachHoldsForTheMinimum() {
        let start = ContinuousClock.now
        var feed = makeFeed(hold: .milliseconds(700), at: start)
        XCTAssertNil(feed.apply(started("act", #"click "Save" in Notes"#), at: start), "the first real status replaces the opening Thinking at once")
        XCTAssertEqual(feed.shown?.title, "Clicking Save in Notes")
        XCTAssertNil(feed.apply(started("act", #"click "Save" in Notes"#), at: start + .milliseconds(100)), "the same line again is not a change")
        XCTAssertEqual(feed.apply(.toolFinished(name: "act", id: "1", status: .done, result: "", ms: 0), at: start + .milliseconds(150)) ?? .zero, .milliseconds(550), "a different status waits out what is left of the minimum")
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
        _ = feed.apply(.toolFinished(name: "files", id: "b", status: .done, result: "", ms: 0), at: start)
        XCTAssertEqual(feed.shown, .thinking)
    }
}
