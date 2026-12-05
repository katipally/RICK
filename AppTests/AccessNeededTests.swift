@testable import Rick
import RComputer
import RCore
import XCTest

final class AccessNeededTests: XCTestCase {
    private let screenStep = ReplyPart.tool(ToolStep(name: "get_window_state", argument: "Safari", status: .failed, result: "The window could not be captured."))
    private let clickStep = ReplyPart.tool(ToolStep(name: "click", argument: "Save", status: .failed, result: "Screen Recording"))

    func testAccessibilityNamedOnlyWhileTheTalkKeyIsOn() {
        let off = ComputerPermissions(accessibility: false, screenRecording: true)
        XCTAssertEqual(AccessNeeded.resolve(off, talkKey: true, latest: []), .accessibility)
        XCTAssertNil(AccessNeeded.resolve(off, talkKey: false, latest: []))
        XCTAssertNil(AccessNeeded.resolve(ComputerPermissions(accessibility: true, screenRecording: true), talkKey: true, latest: []), "the grant came back")
    }

    func testScreenRecordingNamedWhenTheReplyNeededItAndClearsWhenGranted() {
        XCTAssertEqual(AccessNeeded.resolve(ComputerPermissions(accessibility: true, screenRecording: false), talkKey: true, latest: [screenStep]), .screenRecording)
        XCTAssertNil(AccessNeeded.resolve(ComputerPermissions(accessibility: true, screenRecording: false), talkKey: true, latest: [.text("hi")]))
        XCTAssertNil(AccessNeeded.resolve(ComputerPermissions(accessibility: true, screenRecording: true), talkKey: true, latest: [screenStep]))
    }

    func testScreenRecordingKeysOnAFailedScreenReadNotOnTheStepsWords() {
        let off = ComputerPermissions(accessibility: true, screenRecording: false)
        XCTAssertNil(AccessNeeded.resolve(off, talkKey: false, latest: [clickStep]), "an action that names the pane is not a screen read")
        XCTAssertNil(AccessNeeded.resolve(off, talkKey: false, latest: [.tool(ToolStep(name: "get_window_state", status: .done))]), "the read worked")
    }

    func testClosedPillShowsTheGrantBelowWorkAndApprovals() {
        XCTAssertEqual(PillState.resolve(.init(access: .accessibility)), .access(.accessibility))
        XCTAssertEqual(PillState.resolve(.init(approval: true, access: .accessibility)), .approval)
        XCTAssertEqual(PillState.resolve(.init(responding: true, access: .screenRecording)), .thinking)
    }

    func testAnAppToAllowRaisesTheMacOSPromptFromThePill() {
        let need = AccessNeeded.automation(bundleID: "com.apple.Notes", name: "Notes")
        XCTAssertEqual(PillState.resolve(.init(access: need)), .access(need))
        XCTAssertEqual(need.action.grant, "com.apple.Notes")
        XCTAssertTrue(need.title.contains("Notes"))
        XCTAssertNil(AccessNeeded.screenRecording.action.grant)
    }
}
