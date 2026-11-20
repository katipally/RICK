import ApplicationServices
import CoreGraphics
import Foundation
import Testing
@testable import RChat
@testable import RComputer

private let pid: pid_t = 77
private let rickPID: pid_t = 5

private func record(_ id: Int, _ owner: pid_t, layer: Int = 0, bounds: CGRect = CGRect(x: 0, y: 0, width: 400, height: 300), onScreen: Bool = true) -> WindowRecord {
    WindowRecord(windowID: id, pid: owner, appName: "Fake", title: "Main", bounds: bounds, layer: layer, zIndex: 0, isOnScreen: onScreen)
}

// MARK: Rick's own windows never occlude a click

@Test func ownWindowsAndTheAgentCursorAreNeverWhatAClickLandsOn() {
    let point = CGPoint(x: 50, y: 50)
    let stack = [record(9, rickPID), record(8, 31), record(7, pid)]
    #expect(SystemComputerWindows.topmost(at: point, in: stack, ignoring: rickPID)?.window == 8, "the cursor overlay above the target is skipped, the other app's window is not")
    #expect(SystemComputerWindows.topmost(at: point, in: [record(9, rickPID), record(7, pid)], ignoring: rickPID)?.window == 7)
    #expect(SystemComputerWindows.topmost(at: point, in: [record(9, rickPID)], ignoring: rickPID) == nil)
    #expect(SystemComputerWindows.topmost(at: point, in: [record(9, rickPID), record(7, pid)], ignoring: -1)?.window == 9)
}

@Test func theTopmostWindowStillSkipsInvisibleSlivers() {
    let stack = [record(9, 31, bounds: CGRect(x: 0, y: 0, width: 1, height: 300)), record(8, 31, layer: 24), record(7, pid)]
    #expect(SystemComputerWindows.topmost(at: CGPoint(x: 0.5, y: 50), in: stack, ignoring: rickPID)?.window == 7)
}

@Test func aNearlyTransparentWindowIsNotWhatAClickLandsOn() {
    var haze = record(9, 31)
    haze.alpha = 0.02
    var faint = record(8, 31)
    faint.alpha = SystemComputerWindows.minimumAlpha
    #expect(SystemComputerWindows.topmost(at: CGPoint(x: 50, y: 50), in: [haze, record(7, pid)], ignoring: rickPID)?.window == 7)
    #expect(SystemComputerWindows.topmost(at: CGPoint(x: 50, y: 50), in: [faint, record(7, pid)], ignoring: rickPID)?.window == 8)
}

@Test func aBackgroundHelpersWindowDoesNotOccludeTheTarget() {
    let helper: pid_t = 31
    let stack = [record(9, helper, bounds: CGRect(x: 0, y: 0, width: 3000, height: 2000)), record(7, pid)]
    #expect(SystemComputerWindows.topmost(at: CGPoint(x: 50, y: 50), in: stack, ignoring: rickPID, canOcclude: { $0 != helper })?.window == 7)
    #expect(SystemComputerWindows.topmost(at: CGPoint(x: 50, y: 50), in: stack, ignoring: rickPID, canOcclude: { _ in true })?.window == 9)
    #expect(SystemComputerWindows.topmost(at: CGPoint(x: 50, y: 50), in: [record(9, helper)], ignoring: rickPID, canOcclude: { _ in false }) == nil)
}

// MARK: Gestures that leave something to look at

private final class Scene: @unchecked Sendable {
    private let lock = NSLock()
    private var shown: [WindowRecord]
    init(_ windows: [WindowRecord]) { shown = windows }
    var windows: [WindowRecord] { lock.withLock { shown } }
    func show(_ window: WindowRecord) { lock.withLock { shown.append(window) } }
    func replace(_ windows: [WindowRecord]) { lock.withLock { shown = windows } }
}

private struct Posting: RickComputerInput {
    let after: @Sendable () -> Void
    func click(_ request: ComputerInputRequest) async throws -> JSONValue { send() }
    func pressKey(_ request: ComputerInputRequest) async throws -> JSONValue { send() }
    func hotkey(_ request: ComputerInputRequest) async throws -> JSONValue { send() }
    private func send() -> JSONValue {
        after()
        return ComputerReply.action("sent", effect: "unverifiable", route: "cgevent", ["event_route": .string("hid_tap")])
    }
}

private func rig(_ children: [FakeComputerElement], scene: Scene, after: @escaping @Sendable () -> Void = {}) -> (driver: RickComputerDriver, app: FakeComputerElement) {
    let app = FakeComputerElement("AXApplication", "", [FakeComputerElement("AXWindow", "Main", window: 3, children)])
    var host = ComputerHost()
    host.windows = { scene.windows }
    return (RickComputerDriver(ax: FakeComputerAX(apps: [pid: app]), input: Posting(after: after), host: host), app)
}

private func act(_ driver: RickComputerDriver, _ tool: String, _ extra: [String: JSONValue], row: Int? = nil) async throws -> ActionReport {
    var args: [String: JSONValue] = ["pid": .number(Double(pid)), "window_id": .number(3), "session": .string("a"), "include_screenshot": .bool(false)]
    if let row {
        let look = try await driver.call("get_window_state", args)
        args["element_token"] = .string("\(try #require(look["structuredContent"]?["snapshot_id"]?.string)):\(row)")
    }
    return ActionReport(try await driver.call(tool, args.merging(extra) { _, new in new }))
}

private let window = record(3, pid)
private let menu = record(40, pid, layer: 101, bounds: CGRect(x: 10, y: 10, width: 120, height: 200))

@Test func aRightClickThatOpenedNoMenuIsASuspectedNoOpAndOneThatDidIsConfirmed() async throws {
    let silent = rig([], scene: Scene([window]))
    let ignored = try await act(silent.driver, "click", ["button": .string("right"), "x": .number(5), "y": .number(5)])
    #expect(ignored.verdictEffect == "suspected_noop" && ignored.routeName == "global_input")

    let scene = Scene([window])
    let working = rig([], scene: scene, after: { scene.show(menu) })
    let shown = try await act(working.driver, "click", ["button": .string("right"), "x": .number(5), "y": .number(5)])
    #expect(shown.verdictEffect == "confirmed")
}

@Test func aMenuAlreadyOpenBeforeTheRightClickIsNotItsProof() async throws {
    let report = try await act(rig([], scene: Scene([window, menu])).driver, "click", ["button": .string("right"), "x": .number(5), "y": .number(5)])
    #expect(report.verdictEffect == "suspected_noop")
}

@Test func aMenuFocusedByTheClickIsProofOfARightClickButOneFocusedBeforeItIsNot() async throws {
    let item = FakeComputerElement("AXMenuItem", "Copy")
    let app = FakeComputerElement("AXApplication", "", [FakeComputerElement("AXWindow", "Main", window: 3)])
    var host = ComputerHost()
    host.windows = { [window] }
    let driver = RickComputerDriver(ax: FakeComputerAX(apps: [pid: app]), input: Posting(after: { app.setRelated(kAXFocusedUIElementAttribute, item) }), host: host)
    #expect(try await act(driver, "click", ["button": .string("right"), "x": .number(5), "y": .number(5)]).verdictEffect == "confirmed")
    #expect(try await act(driver, "click", ["button": .string("right"), "x": .number(5), "y": .number(5)]).verdictEffect == "suspected_noop", "the menu was already focused")
}

@Test func aWindowListThatCannotBeReadLeavesARightClickUnverifiable() async throws {
    let report = try await act(rig([], scene: Scene([])).driver, "click", ["button": .string("right"), "x": .number(5), "y": .number(5)])
    #expect(report.verdictEffect == "unverifiable")
}

private func text(_ selection: NSRange) -> FakeComputerElement {
    let area = FakeComputerElement("AXTextArea", "Body", value: "hello world")
    area.setSettable([kAXValueAttribute])
    area.setText(selection: selection, fonts: [FontRun(font: "Helvetica", size: 12, length: 11)])
    return area
}

@Test func aDoubleClickIsConfirmedBySelectingAWordAndSuspectedWhenTheCaretDidNotSelectAnything() async throws {
    let silent = text(NSRange(location: 3, length: 0))
    let ignored = try await act(rig([silent], scene: Scene([window])).driver, "click", ["count": .number(2)], row: 0)
    #expect(ignored.verdictEffect == "suspected_noop", "\(ignored.message)")

    let word = text(NSRange(location: 3, length: 0))
    let taken = try await act(rig([word], scene: Scene([window]), after: { _ = word.select(NSRange(location: 0, length: 5)) }).driver, "click", ["count": .number(2)], row: 0)
    #expect(taken.verdictEffect == "confirmed")

    let moved = text(NSRange(location: 3, length: 0))
    let caretOnly = try await act(rig([moved], scene: Scene([window]), after: { _ = moved.select(NSRange(location: 8, length: 0)) }).driver, "click", ["count": .number(3)], row: 0)
    #expect(caretOnly.verdictEffect == "suspected_noop", "a caret that only moved is a single click")
}

@Test func aSelectionThatWasAlreadyThereProvesNothingAndANonTextTargetIsNotJudged() async throws {
    let held = text(NSRange(location: 0, length: 5))
    #expect(try await act(rig([held], scene: Scene([window])).driver, "click", ["count": .number(2)], row: 0).verdictEffect == "unverifiable")

    let button = FakeComputerElement("AXButton", "Open", actions: ["AXPress"])
    #expect(try await act(rig([button], scene: Scene([window])).driver, "click", ["count": .number(2)], row: 0).verdictEffect == "unverifiable")
}

@Test func aWindowChordIsJudgedByTheAppsWindowsAndAnyOtherChordIsNot() async throws {
    let two = Scene([window, record(4, pid)])
    let silent = try await act(rig([], scene: two).driver, "hotkey", ["keys": .array([.string("cmd"), .string("w")])])
    #expect(silent.verdictEffect == "suspected_noop")

    let scene = Scene([window, record(4, pid)])
    let closed = try await act(rig([], scene: scene, after: { scene.replace([window]) }).driver, "hotkey", ["keys": .array([.string("command"), .string("w")])])
    #expect(closed.verdictEffect == "confirmed")

    let keyed = try await act(rig([], scene: two).driver, "press_key", ["key": .string("w"), "modifiers": .array([.string("cmd")])])
    #expect(keyed.verdictEffect == "suspected_noop")

    let other = try await act(rig([], scene: two).driver, "hotkey", ["keys": .array([.string("cmd"), .string("b")])])
    #expect(other.verdictEffect == "unverifiable")
}

@Test func aWindowChordThatRetitledTheFocusedWindowIsSeenToo() async throws {
    let focused = FakeComputerElement("AXWindow", "One", window: 3)
    focused.setAttribute(kAXTitleAttribute, "One")
    let tabbed = rig([], scene: Scene([window]), after: { focused.setAttribute(kAXTitleAttribute, "Two") })
    tabbed.app.setRelated(kAXFocusedWindowAttribute, focused)
    #expect(try await act(tabbed.driver, "hotkey", ["keys": .array([.string("cmd"), .string("w")])]).verdictEffect == "confirmed")
}

// MARK: The verdicts themselves

@Test func theSelectionVerdictNeedsAMovedNonEmptySelection() {
    #expect(GestureProbe.selection(before: NSRange(location: 2, length: 0), after: NSRange(location: 0, length: 5)) == .seen)
    #expect(GestureProbe.selection(before: NSRange(location: 2, length: 0), after: NSRange(location: 2, length: 0)) == .nothing)
    #expect(GestureProbe.selection(before: NSRange(location: 2, length: 0), after: NSRange(location: 6, length: 0)) == .nothing)
    #expect(GestureProbe.selection(before: NSRange(location: 0, length: 5), after: NSRange(location: 0, length: 5)) == .unknown)
    #expect(GestureProbe.selection(before: NSRange(location: 2, length: 0), after: nil) == .unknown)
}

@Test func onlyCommandWAndItsKinAreWindowChords() {
    #expect(GestureProbe.isWindowChord(["Command", "W"]) && GestureProbe.isWindowChord(["w", "cmd"]) && GestureProbe.isWindowChord(["cmd", "shift", "w"]) && GestureProbe.isWindowChord(["cmd", "m"]))
    #expect(!GestureProbe.isWindowChord(["cmd", "a"]) && !GestureProbe.isWindowChord(["w"]) && !GestureProbe.isWindowChord([]))
}
