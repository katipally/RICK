import ApplicationServices
import CoreGraphics
import Foundation
import Testing
@testable import RChat
@testable import RComputer

// MARK: Leaked tool-call tags

@Test func trailingClosingTagsWithNoOpenerAreStrippedFromTypedText() {
    #expect(LeakedTags.stripped("hello</text>") == "hello")
    #expect(LeakedTags.stripped("hello \n</parameter></invoke></function_calls>") == "hello")
    #expect(LeakedTags.stripped("hello</tool_use>  ") == "hello")
    #expect(LeakedTags.stripped("hello</invoke>") == "hello" && LeakedTags.stripped("a</function_calls>") == "a")
}

@Test func aTagWithItsOpenerAnOtherTagOrATagInTheMiddleIsTyped() {
    #expect(LeakedTags.stripped("<text>hi</text>") == "<text>hi</text>")
    #expect(LeakedTags.stripped("<invoke name=\"x\">hi</invoke>") == "<invoke name=\"x\">hi</invoke>")
    #expect(LeakedTags.stripped("a</b>") == "a</b>" && LeakedTags.stripped("</text> then more") == "</text> then more")
    #expect(LeakedTags.stripped("  spaced  ") == "  spaced  " && LeakedTags.stripped("") == "" && LeakedTags.stripped("</text>") == "")
    #expect(LeakedTags.stripped("<textarea>x</text>") == "<textarea>x", "an opener must be the tag itself, and textarea is not text")
}

// MARK: Display assertion

@Test func theDisplayAssertionIsTakenOnceAndReleasedOnEveryExit() {
    let awake = DisplayAwake()
    #expect(!awake.isHeld)
    awake.on(); awake.on()
    #expect(awake.isHeld)
    awake.off(); awake.off()
    #expect(!awake.isHeld, "released, and releasing again is harmless")
    func failing() throws { let held = DisplayAwake(); held.on(); defer { held.off() }; #expect(held.isHeld); throw CancellationError() }
    #expect(throws: CancellationError.self) { try failing() }
    awake.on()
    #expect(awake.isHeld, "it can be taken again after a release")
}

// MARK: Document edit mark

@Test func onlyAMultiLineFieldInADocumentWindowIsMarkedEdited() {
    #expect(RickComputerDriver.needsEditMark(role: "AXTextArea", secure: false, document: "file:///tmp/a.txt"))
    #expect(!RickComputerDriver.needsEditMark(role: "AXTextField", secure: false, document: "file:///tmp/a.txt"), "a single-line field")
    #expect(!RickComputerDriver.needsEditMark(role: "AXTextArea", secure: true, document: "file:///tmp/a.txt"), "a secure field")
    #expect(!RickComputerDriver.needsEditMark(role: "AXTextArea", secure: false, document: nil), "not a document")
    #expect(!RickComputerDriver.needsEditMark(role: "AXTextArea", secure: false, document: ""))
}

// MARK: Spaces

@Test func aWindowRecordSaysWhichSpacesItIsOnAndWhetherThatIsTheCurrentOne() {
    var record = WindowRecord(windowID: 9, pid: 1, appName: "A", title: "t", bounds: .zero, layer: 0, zIndex: 1, isOnScreen: false)
    #expect(record.json["space_ids"] == .null && record.json["on_current_space"] == .null && record.json["current_space_id"] == .null && record.onCurrentSpace == nil)
    record.spaceIDs = [4]; record.currentSpaceID = 2
    #expect(record.onCurrentSpace == false && record.json["on_current_space"] == .bool(false) && record.json["space_ids"] == .array([.int(4)]) && record.json["current_space_id"] == .int(2))
    record.currentSpaceID = 4
    #expect(record.onCurrentSpace == true)
}

#if false // Chunk D: DemoReplay now plays through driver tools
// MARK: Replay waits for a control to appear

@MainActor @Test func aReplayReadsAgainEveryPollUntilTheControlAppearsAndStopsAtTheLimit() async throws {
    let reads = Counter()
    let rows = "s00000001:3 | AXButton | Save"
    let replay = DemoReplay(run: { action in
        guard action.action == .get_window_state else { return "Done" }
        return reads.next() >= 3 ? rows : "Alpha window 1"
    }, appearWait: .seconds(3), appearPoll: .milliseconds(250), pause: { _ in })
    let reply = try await replay.play(DemoProcedure(steps: [.click(app: "Alpha", role: "button", title: "Save")]), named: "demo")
    #expect(reads.value == 3 && ActionVerdict.parse(reply)?["effect"]?.string != "refused", "found on the third read: \(reply)")

    let never = Counter()
    let waited = Counter()
    let giveUp = DemoReplay(run: { _ in _ = never.next(); return "Alpha window 1" }, appearWait: .seconds(3), appearPoll: .milliseconds(250), pause: { _ in _ = waited.next() })
    let failed = try await giveUp.play(DemoProcedure(steps: [.click(app: "Alpha", role: "button", title: "Save")]), named: "demo")
    #expect(ActionVerdict.parse(failed)?["effect"]?.string == "refused" && waited.value == 12 && never.value == 13, "3 s at 250 ms: 12 pauses, 13 reads")
}

#endif

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func next() -> Int { lock.withLock { count += 1; return count } }
    var value: Int { lock.withLock { count } }
}
