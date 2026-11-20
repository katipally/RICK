import ApplicationServices
import CoreGraphics
import FoundationModels
import Foundation
import Testing
@testable import RChat
@testable import RComputer

private let pid: pid_t = 55

// MARK: Window math

private let main = DisplayInfo(frame: CGRect(x: 0, y: 0, width: 1440, height: 900), visible: CGRect(x: 0, y: 25, width: 1440, height: 800), scale: 2)
private let side = DisplayInfo(frame: CGRect(x: 1440, y: -180, width: 1920, height: 1080), visible: CGRect(x: 1440, y: -180, width: 1920, height: 1055), scale: 1)

@Test func cocoaFramesAreFlippedToTheTopLeftOriginOfTheMainDisplay() {
    #expect(WindowFrames.flipped(CGRect(x: 0, y: 0, width: 1440, height: 900), mainHeight: 900) == CGRect(x: 0, y: 0, width: 1440, height: 900))
    // The Dock takes 75 points at the bottom and the menu bar 25 at the top: Cocoa's visible frame starts at y 75.
    #expect(WindowFrames.flipped(CGRect(x: 0, y: 75, width: 1440, height: 800), mainHeight: 900) == CGRect(x: 0, y: 25, width: 1440, height: 800))
    // A display above the main one has a negative top.
    #expect(WindowFrames.flipped(CGRect(x: 100, y: 900, width: 1920, height: 1080), mainHeight: 900).minY == -1080)
}

@Test func aWindowBelongsToTheDisplayHoldingMostOfItOrTheNearestWhenOnNone() {
    let displays = [main, side]
    #expect(WindowFrames.index(of: CGRect(x: 100, y: 100, width: 600, height: 400), in: displays) == 0)
    #expect(WindowFrames.index(of: CGRect(x: 1300, y: 100, width: 600, height: 400), in: displays) == 1, "460 points on the second display, 140 on the first")
    #expect(WindowFrames.index(of: CGRect(x: 5000, y: 0, width: 100, height: 100), in: displays) == 1)
    #expect(WindowFrames.index(of: CGRect(x: -900, y: 0, width: 100, height: 100), in: displays) == 0)
    #expect(WindowFrames.index(of: .zero, in: []) == nil)
}

@Test func aFrameIsKeptInsideTheVisibleFrameAndShrunkWhenLargerThanIt() {
    let visible = main.visible
    #expect(WindowFrames.clamped(CGRect(x: 100, y: 100, width: 600, height: 400), in: visible) == CGRect(x: 100, y: 100, width: 600, height: 400))
    #expect(WindowFrames.clamped(CGRect(x: 1300, y: 700, width: 600, height: 400), in: visible) == CGRect(x: 840, y: 425, width: 600, height: 400))
    #expect(WindowFrames.clamped(CGRect(x: -50, y: 0, width: 600, height: 400), in: visible) == CGRect(x: 0, y: 25, width: 600, height: 400), "never under the menu bar")
    #expect(WindowFrames.clamped(CGRect(x: 0, y: 0, width: 3000, height: 2000), in: visible) == visible)
}

@Test func centeringUsesTheMiddleOfTheVisibleFrameNotOfTheDisplay() {
    #expect(WindowFrames.centered(CGSize(width: 800, height: 600), in: main.visible) == CGRect(x: 320, y: 125, width: 800, height: 600))
    #expect(WindowFrames.centered(CGSize(width: 801, height: 601), in: main.visible).origin == CGPoint(x: 320, y: 125))
    #expect(WindowFrames.centered(CGSize(width: 5000, height: 5000), in: main.visible) == main.visible)
}

@Test func aWindowCentersOnItsOwnDisplayAndAMoveLandsOnTheDisplayItAimsAt() throws {
    let displays = [main, side]
    let onSide = CGRect(x: 1600, y: 0, width: 800, height: 600)
    let centered = try #require(WindowFrames.target(.center, current: onSide, requested: onSide, displays: displays))
    #expect(centered.display == 1 && centered.frame == CGRect(x: 2000, y: 47.5.rounded(), width: 800, height: 600))
    let moved = try #require(WindowFrames.requested(.move, current: onSide, x: 100, y: 40, width: nil, height: nil))
    let placed = try #require(WindowFrames.target(.move, current: onSide, requested: moved, displays: displays))
    #expect(placed.display == 0 && placed.frame == CGRect(x: 100, y: 40, width: 800, height: 600))
    let past = try #require(WindowFrames.target(.move, current: onSide, requested: CGRect(x: 9000, y: 9000, width: 800, height: 600), displays: displays))
    #expect(past.display == 1 && past.frame.maxX == side.visible.maxX && past.frame.maxY == side.visible.maxY)
    #expect(WindowFrames.target(.frame, current: onSide, requested: CGRect(x: 0, y: 0, width: 0, height: 10), displays: displays) == nil)
    #expect(WindowFrames.target(.center, current: onSide, requested: onSide, displays: []) == nil)
}

@Test func zoomFillsTheVisibleFrameOfTheDisplayHoldingTheWindow() throws {
    let onSide = CGRect(x: 1600, y: 0, width: 800, height: 600)
    let asked = try #require(WindowFrames.requested(.zoom, current: onSide, x: nil, y: nil, width: nil, height: nil))
    let placed = try #require(WindowFrames.target(.zoom, current: onSide, requested: asked, displays: [main, side]))
    #expect(placed.frame == side.visible && placed.display == 1)
    let near = CGRect(x: 10, y: 50, width: 300, height: 200)
    #expect(WindowFrames.target(.zoom, current: near, requested: near, displays: [main, side])?.frame == main.visible)
    #expect(WindowFrames.target(.zoom, current: onSide, requested: asked, displays: []) == nil)
}

@Test func eachFrameOperationNeedsItsOwnFieldsAndKeepsTheRest() {
    let current = CGRect(x: 10, y: 20, width: 300, height: 200)
    #expect(WindowFrames.requested(.move, current: current, x: 5, y: 6, width: nil, height: nil) == CGRect(x: 5, y: 6, width: 300, height: 200))
    #expect(WindowFrames.requested(.move, current: current, x: 5, y: nil, width: nil, height: nil) == nil)
    #expect(WindowFrames.requested(.resize, current: current, x: nil, y: nil, width: 400, height: 500) == CGRect(x: 10, y: 20, width: 400, height: 500))
    #expect(WindowFrames.requested(.frame, current: current, x: 1, y: 2, width: 3, height: 4) == CGRect(x: 1, y: 2, width: 3, height: 4))
    #expect(WindowFrames.requested(.frame, current: current, x: 1, y: 2, width: 3, height: nil) == nil)
    #expect(WindowFrames.requested(.center, current: current, x: nil, y: nil, width: nil, height: nil) == current)
    #expect(WindowFrames.requested(.minimize, current: current, x: 1, y: 2, width: 3, height: 4) == nil)
}

@Test func theGeometryLineNamesTheWindowItsDisplayAndTheOthersAndIsStable() {
    let one = WindowFrames.geometryLine(window: CGRect(x: 220, y: 96, width: 1280, height: 820), displays: [main])
    #expect(one == "Window frame 220,96 1280x820 in screen points, origin at the top left of the main display. On display 1 0,0 1440x900, usable 0,25 1440x800 (clear of the menu bar and Dock), scale 2x.")
    let two = WindowFrames.geometryLine(window: CGRect(x: 1500, y: 0, width: 800, height: 600), displays: [main, side])
    #expect(two.contains("On display 2 1440,-180 1920x1080, usable 1440,-180 1920x1055") && two.contains("Other displays: display 1 0,0 1440x900"), "\(two)")
    #expect(two == WindowFrames.geometryLine(window: CGRect(x: 1500, y: 0, width: 800, height: 600), displays: [main, side]))
    #expect(WindowFrames.geometryLine(window: CGRect(x: 1, y: 2, width: 3, height: 4), displays: []) == "Window frame 1,2 3x4 in screen points, origin at the top left of the main display.")
}

// MARK: Keys

@Test @MainActor func punctuationChordsAndFnAreKeysLikeTheDriverSendsThem() throws {
    for (chord, code) in [("cmd+,", 43), ("cmd+[", 33), ("cmd+]", 30), ("cmd+-", 27), ("cmd+`", 50), ("cmd+/", 44), ("cmd+.", 47), ("cmd+;", 41), ("cmd+=", 24), ("cmd+\\", 42)] {
        let key = try DesktopKey.parse(chord)
        #expect(key.code == CGKeyCode(code) && key.flags == .maskCommand, "\(chord)")
    }
    #expect(try DesktopKey.parse("fn+f").flags == .maskSecondaryFn)
    #expect(try DesktopKey.parse("CMD+Shift+L").flags == [.maskCommand, .maskShift])
    #expect(try DesktopKey.parse("cmd + l").code == 37, "spaces around a plus are ignored")
    #expect(try DesktopKey.parse("cmd+plus").flags.contains(.maskShift), "a literal plus is typed with shift")
    #expect(AppControl.shortcut("cmd+,") == "cmd+," && AppControl.shortcut(",") == nil)
    #expect(throws: ChatError.self) { try DesktopKey.parse("cmd+") }
    #expect(throws: ChatError.self) { try DesktopKey.parse("cmd+nope") }
    #expect(throws: ChatError.self) { try DesktopKey.parse("super+made+up") }
}

// MARK: Schema

@Test func theSchemaTakesTheWindowHoverAndClickVariantFields() throws {
    let schema = String(describing: ComputerAction.generationSchema)
    for name in ["window", "hover", "end_element_token", "width", "height", "button", "count", "modifiers"] { #expect(schema.contains(name), "\(name)") }
    let click = ComputerAction(action: .click, app: "Safari", element_token: "s00000001:3", end_element_token: "s00000001:4", width: 10, height: 20, button: .right, count: 2, modifiers: "cmd+shift")
    let back = try ComputerAction(click.generatedContent)
    #expect(back.action == .click && back.button == .right && back.count == 2 && back.modifiers == "cmd+shift" && back.end_element_token == "s00000001:4" && back.width == 10 && back.height == 20)
    let step = try ComputerStep(ComputerStep(action: .drag, element_token: "s00000001:3", end_x: 5, end_y: 6, end_element_token: "s00000001:4", button: .right, count: 3, modifiers: "option").generatedContent)
    #expect(step.action == .drag && step.end_element_token == "s00000001:4" && step.end_x == 5 && step.count == 3 && step.modifiers == "option")
}

@Test func placeholdersInTheNewFieldsAreTakenAsAbsentAndAWindowMayBeMovedToTheCorner() {
    let filled = ComputerAction(action: .click, element_token: "s00000001:3", end_element_token: "none", width: 0, height: 0, count: 0, modifiers: "none").normalized
    #expect(filled.endToken.isEmpty && filled.width == nil && filled.height == nil && filled.count == nil && filled.held.isEmpty)
    #expect(ComputerAction(action: .window, text: "move", x: 0, y: 0).normalized.x == 0, "0,0 is the corner of the screen for a window")
    #expect(ComputerAction(action: .click, x: 0, y: 0).normalized.x == nil)
}

// MARK: The driver

/// An app with one window the fake lets be moved and resized, and the window list WindowServer would give.
private struct WindowRig {
    let driver: RickComputerDriver
    let window: FakeComputerElement
    let records = LockedBox<[WindowRecord]>([])

    init(frame: CGRect = CGRect(x: 100, y: 100, width: 600, height: 400), settable: Set<String> = [kAXPositionAttribute, kAXSizeAttribute], input: any RickComputerInput = UnavailableComputerInput()) {
        window = FakeComputerElement("AXWindow", "Doc", frame: frame, window: 9)
        window.setSettable(settable)
        let app = FakeComputerElement("AXApplication")
        app.setList(kAXWindowsAttribute, [window])
        var host = ComputerHost()
        let records = records
        host.windows = { records.value }
        driver = RickComputerDriver(ax: FakeComputerAX(apps: [pid: app]), input: input, host: host)
    }

    func call(_ operation: String, _ extra: [String: JSONValue] = [:], window id: Int = 9) async throws -> ActionReport {
        let args: [String: JSONValue] = ["pid": .number(Double(pid)), "window_id": .number(Double(id)), "session": .string("s"), "operation": .string(operation)]
        return ActionReport(try await driver.call("set_window", args.merging(extra) { _, new in new }))
    }

    static func frame(_ x: Double, _ y: Double, _ width: Double, _ height: Double) -> [String: JSONValue] {
        ["x": .number(x), "y": .number(y), "width": .number(width), "height": .number(height)]
    }
}

@Test func aFrameIsWrittenAsSizeThenPositionAndConfirmedFromTheReadBack() async throws {
    let rig = WindowRig()
    let report = try await rig.call("frame", WindowRig.frame(50, 60, 800, 500))
    #expect(report.outcome == .sent && report.effect == "confirmed" && report.route == "accessibility")
    #expect(report.frame == CGRect(x: 50, y: 60, width: 800, height: 500))
    #expect(rig.window.writes[kAXPositionAttribute] == "50,60" && rig.window.writes[kAXSizeAttribute] == "800x500")
    #expect(rig.window.frameWrites == ["800x500", "50,60"], "each part once, the size first, nothing back to back that the app could lose")
}

@Test func aSizeTheAppAppliesLateIsWaitedForBeforeThePositionIsWrittenSoItIsNotLost() async throws {
    let rig = WindowRig()
    rig.window.setSizeLag(reads: 6)
    let report = try await rig.call("frame", WindowRig.frame(50, 60, 800, 500))
    #expect(report.effect == "confirmed" && report.frame == CGRect(x: 50, y: 60, width: 800, height: 500), "\(report.message)")
    #expect(rig.window.frameWrites == ["800x500", "50,60"], "no retry when the first write stuck")
}

@Test func aSizeTheAppDroppedIsWrittenOnceMoreAndAWindowAtItsLimitsIsNotRetried() async throws {
    let dropped = WindowRig()
    dropped.window.setSizeLag(reads: 0, dropped: 1)
    let report = try await dropped.call("frame", WindowRig.frame(50, 60, 800, 500))
    #expect(report.effect == "confirmed" && report.frame == CGRect(x: 50, y: 60, width: 800, height: 500), "\(report.message)")
    #expect(dropped.window.frameWrites == ["800x500", "800x500", "50,60"])

    let capped = WindowRig()
    capped.window.setFrameLimits(sizeCap: CGSize(width: 700, height: 450))
    _ = try await capped.call("frame", WindowRig.frame(50, 60, 800, 500))
    #expect(capped.window.frameWrites == ["800x500", "50,60", "800x500"], "a frame that is neither the old nor the asked one is asked for once more, and only the part that is off")
}

@Test func aSizeTheAppCutShortIsWrittenOnceMoreBeforeTheFrameIsJudged() async throws {
    let rig = WindowRig()
    rig.window.setSizeLag(reads: 0, short: 1)
    let report = try await rig.call("frame", WindowRig.frame(50, 60, 800, 500))
    #expect(report.effect == "confirmed" && report.frame == CGRect(x: 50, y: 60, width: 800, height: 500), "\(report.message)")
    #expect(rig.window.frameWrites == ["800x500", "50,60", "800x500"])

    let always = WindowRig()
    always.window.setSizeLag(reads: 0, short: 5)
    let held = try await always.call("frame", WindowRig.frame(50, 60, 800, 500))
    #expect(held.verdictEffect == "partial" && held.frame == CGRect(x: 50, y: 60, width: 800, height: 282) && always.window.frameWrites.count == 3, "one retry, then the frame as it is: \(held.message)")
}

@Test func aWindowInFullScreenIsNotMovedOrResizedAndTheReplySaysHowToLeaveIt() async throws {
    for operation in ["frame", "center", "zoom"] {
        let rig = WindowRig()
        rig.window.setAttribute("AXFullScreen", "1")
        let report = try await rig.call(operation, WindowRig.frame(50, 60, 800, 500))
        #expect(report.outcome == .refused && report.code == "window_op_unavailable" && report.message.contains("full screen") && report.message.contains("full_screen"), "\(operation): \(report.message)")
        #expect(rig.window.frameWrites.isEmpty && rig.window.writes["AXFullScreen"] == nil)
    }
}

@Test func aWindowThatKeepsItsOwnLimitsIsPartialWithTheFrameItHas() async throws {
    let rig = WindowRig()
    rig.window.setFrameLimits(sizeCap: CGSize(width: 700, height: 450))
    let report = try await rig.call("frame", WindowRig.frame(50, 60, 800, 500))
    #expect(report.verdictEffect == "partial" && report.frame == CGRect(x: 50, y: 60, width: 700, height: 450) && report.hint?.contains("limits") == true)
}

@Test func aWindowThatIgnoresTheWritesIsASuspectedNoopAndOneThatCannotBeSetIsRefused() async throws {
    let stuck = WindowRig()
    stuck.window.setFrameLimits(ignoresFrame: true)
    let report = try await stuck.call("frame", WindowRig.frame(50, 60, 800, 500))
    #expect(report.verdictEffect == "suspected_noop" && report.frame == CGRect(x: 100, y: 100, width: 600, height: 400))
    let fixed = try await WindowRig(settable: []).call("frame", WindowRig.frame(50, 60, 800, 500))
    #expect(fixed.outcome == .refused && fixed.code == "window_op_unavailable" && fixed.nextStep.contains("menu"))
    let partial = WindowRig(settable: [kAXPositionAttribute])
    let moved = try await partial.call("frame", WindowRig.frame(50, 60, 800, 500))
    #expect(moved.verdictEffect == "partial" && moved.frame == CGRect(x: 50, y: 60, width: 600, height: 400), "a window that cannot be resized is moved and reported as it is")
}

@Test func anUnknownWindowAndAMissingFrameAreRefusedBeforeAnythingIsWritten() async throws {
    let rig = WindowRig()
    let unknown = try await rig.call("frame", WindowRig.frame(1, 2, 3, 4), window: 99)
    #expect(unknown.outcome == .refused && unknown.code == "window_target_not_found")
    let short = try await rig.call("frame", ["x": .number(1), "y": .number(2)])
    #expect(short.outcome == .refused && short.code == "invalid_arguments" && rig.window.writes.isEmpty)
    let bad = try await rig.call("juggle")
    #expect(bad.outcome == .refused && bad.code == "invalid_arguments")
}

@Test func minimizeAndRestoreWriteAXMinimizedAndReadItBack() async throws {
    let rig = WindowRig()
    let down = try await rig.call("minimize")
    #expect(down.effect == "confirmed" && rig.window.writes[kAXMinimizedAttribute] == "1")
    let up = try await rig.call("restore")
    #expect(up.effect == "confirmed" && rig.window.writes[kAXMinimizedAttribute] == "0")
    let refused = WindowRig()
    refused.window.setWriteResult(.unsupported)
    #expect(try await refused.call("minimize").code == "window_op_unavailable")
}

@Test func restoringAWindowThatIsNotMinimizedWritesNothingAndIsNotConfirmed() async throws {
    let shown = WindowRig()
    shown.window.setAttribute(kAXMinimizedAttribute, "0")
    let report = try await shown.call("restore")
    #expect(report.verdictEffect == "suspected_noop" && report.message.contains("not minimized") && shown.window.writes[kAXMinimizedAttribute] == nil, "\(report.message)")
    let away = WindowRig()
    away.window.setAttribute(kAXMinimizedAttribute, "1")
    let restored = try await away.call("restore")
    #expect(restored.effect == "confirmed" && away.window.writes[kAXMinimizedAttribute] == "0")
}

@Test func zoomIsAFrameWriteThatNeverPressesTheZoomButtonBecauseThatEntersFullScreen() async throws {
    let rig = WindowRig()
    let button = FakeComputerElement("AXButton", "Zoom", actions: ["AXPress"])
    rig.window.setRelated(kAXZoomButtonAttribute, button)
    let bare = try await rig.call("zoom")
    #expect(bare.outcome == .refused && bare.code == "window_op_unavailable" && bare.message.contains("frame"), "a zoom with no frame to fill has nothing to write: \(bare.message)")
    let filled = try await rig.call("zoom", WindowRig.frame(0, 25, 1440, 875))
    #expect(filled.effect == "confirmed" && filled.frame == CGRect(x: 0, y: 25, width: 1440, height: 875))
    #expect(button.performed.isEmpty && rig.window.writes["AXFullScreen"] == nil && rig.window.text("AXFullScreen") != "1")
}

@Test func fullScreenTogglesAXFullScreenAndFallsBackToItsButton() async throws {
    let rig = WindowRig()
    let entered = try await rig.call("full_screen")
    #expect(entered.effect == "confirmed" && rig.window.writes["AXFullScreen"] == "1")
    let left = try await rig.call("full_screen")
    #expect(left.effect == "confirmed" && rig.window.writes["AXFullScreen"] == "0")
}

@Test func raiseIsConfirmedByTheWindowBeingAboveItsSiblingsAndCloseByItBeingGone() async throws {
    let rig = WindowRig()
    @Sendable func record(_ id: Int, z: Int) -> WindowRecord { WindowRecord(windowID: id, pid: pid, appName: "Fake", title: "", bounds: CGRect(x: 0, y: 0, width: 100, height: 100), layer: 0, zIndex: z, isOnScreen: true) }
    rig.records.set([record(9, z: 5), record(8, z: 3)])
    let raised = try await rig.call("raise")
    #expect(rig.window.performed == ["AXRaise"] && raised.effect == "confirmed")
    rig.records.set([record(9, z: 2), record(8, z: 3)])
    #expect(try await rig.call("raise").verdictEffect == "unverifiable")

    let button = FakeComputerElement("AXButton", "Close", actions: ["AXPress"])
    rig.window.setRelated(kAXCloseButtonAttribute, button)
    let records = rig.records
    let stays = try await rig.call("close")
    #expect(button.performed == ["AXPress"] && stays.verdictEffect == "unverifiable" && stays.hint?.contains("save") == true)
    button.onPerform { _ in records.set([record(8, z: 3)]) }
    let closed = try await rig.call("close")
    #expect(closed.effect == "confirmed")
}

// MARK: Rows

@Test func aControlRowGivesItsCenterAndSizeInTheShownImageAndTextRowsGiveNone() {
    let window = CGRect(x: 100, y: 50, width: 800, height: 600)
    let view = ModelView(capture: CGSize(width: 1600, height: 1200), region: CGRect(x: 0, y: 0, width: 1600, height: 1200), size: CGSize(width: 800, height: 600))
    func row(_ role: String, _ frame: CGRect?) -> SnapshotRow { SnapshotRow(token: "s00000001:1", role: role, label: "Go", frame: frame) }
    #expect(AppControl.box(of: row("AXButton", CGRect(x: 120, y: 70, width: 100, height: 30)), window: window, view: view) == "@70,35 100x30")
    #expect(AppControl.box(of: row("AXStaticText", CGRect(x: 120, y: 70, width: 100, height: 30)), window: window, view: view) == nil)
    #expect(AppControl.box(of: row("AXButton", nil), window: window, view: view) == nil)
    #expect(AppControl.box(of: row("AXButton", CGRect(x: 120, y: 900, width: 100, height: 30)), window: window, view: view) == "offscreen")
    #expect(AppControl.box(of: row("AXButton", CGRect(x: 850, y: 70, width: 100, height: 30)), window: window, view: view) == "@775,35 50x30", "the part in view")
    let cropped = ModelView(capture: CGSize(width: 1600, height: 1200), region: CGRect(x: 400, y: 0, width: 800, height: 1200), size: CGSize(width: 400, height: 600))
    #expect(AppControl.box(of: row("AXButton", CGRect(x: 420, y: 70, width: 100, height: 30)), window: window, view: cropped) == "@170,35 100x30", "a crop moves the origin")
    #expect(row("AXButton", nil).line(box: "@70,35 100x30") == "s00000001:1 | button | @70,35 100x30 | Go")
    #expect(row("AXButton", nil).line == "s00000001:1 | button | Go")
}

private struct ShowLog: RickComputerInput {
    let shown: LockedBox<[CursorAction]>
    func show(_ action: CursorAction, at point: CGPoint?) async { shown.set(shown.value + [action]) }
}

@Test func aWindowActionDrawsTheAgentCursorOnTheTitleBarWithoutAnyGesture() async throws {
    let shown = LockedBox<[CursorAction]>([])
    let rig = WindowRig(input: ShowLog(shown: shown))
    _ = try await rig.call("raise")
    #expect(shown.value == [.window])
}
