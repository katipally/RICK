import CoreGraphics
import Foundation
import os
import Testing
@testable import RChat
@testable import RComputer

/// Records every event instead of delivering it. The protocol has one method and it takes a pid, so an event can only be addressed to a process.
final class RecordingSink: PidEventSink, @unchecked Sendable {
    struct Posted: Equatable {
        var pid: pid_t
        var type: CGEventType
        var keyCode: Int64
        var flags: UInt64
        var authenticated: Bool
        var location: CGPoint
        var scrollY: Int64
    }

    private let lock = OSAllocatedUnfairLock(initialState: [Posted]())
    var posted: [Posted] { lock.withLock { $0 } }

    func post(_ event: CGEvent, to pid: pid_t, authenticated: Bool) -> EventRoute {
        let entry = Posted(pid: pid, type: event.type, keyCode: event.getIntegerValueField(.keyboardEventKeycode), flags: event.flags.rawValue, authenticated: authenticated, location: event.location, scrollY: event.getIntegerValueField(.scrollWheelEventDeltaAxis1))
        lock.withLock { $0.append(entry) }
        return .skyLight
    }
}

struct FakeWindows: ComputerWindows {
    var frames: [Int: ComputerWindowFrame] = [:]
    var dragging: @Sendable (Int) -> Set<Int> = { _ in [] }
    func frame(of window: Int) -> ComputerWindowFrame? { frames[window] }
    func draggingWindows(of pid: pid_t) -> Set<Int> { dragging(0) }
}

final class FakePriming: KeyWindowPriming, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [String]())
    var refuseKeys: ComputerRefusal?
    var calls: [String] { lock.withLock { $0 } }
    func primeForPointer(pid: pid_t, window: Int) async -> KeyPrimeResult { lock.withLock { $0.append("pointer \(window)") }; return .ready(.none) }
    func primeForKeys(pid: pid_t, window: Int) async -> KeyPrimeResult {
        lock.withLock { $0.append("keys \(window)") }
        return refuseKeys.map(KeyPrimeResult.refused) ?? .ready(.none)
    }
}

final class RecordingCursor: ComputerCursor, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [String]())
    var log: [String] { lock.withLock { $0 } }
    func glide(to point: CGPoint) async { lock.withLock { $0.append("glide \(Int(point.x)),\(Int(point.y))") } }
    func place(at point: CGPoint) async { lock.withLock { $0.append("place \(Int(point.x)),\(Int(point.y))") } }
    func pulse() async { lock.withLock { $0.append("pulse") } }
}

final class CountingGuard: KeyFocusGuarding, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: (armed: 0, ended: 0))
    var counts: (armed: Int, ended: Int) { lock.withLock { $0 } }
    func protect(_ target: pid_t) async -> KeyFocusLease? {
        lock.withLock { $0.armed += 1 }
        return KeyFocusLease { [lock] in lock.withLock { $0.ended += 1 } }
    }
}

private let pid: pid_t = 777
private let window = 42
private let windowBounds = CGRect(x: 100, y: 200, width: 400, height: 300)

private struct Rig {
    let sink = RecordingSink()
    let priming = FakePriming()
    let cursor = RecordingCursor()
    let guarding = CountingGuard()
    var windows = FakeWindows(frames: [window: ComputerWindowFrame(pid: pid, bounds: windowBounds, isOnScreen: true)])

    var input: NativeComputerInput {
        NativeComputerInput(sink: sink, windows: windows, priming: priming, focusGuard: guarding, cursor: cursor, pause: { _ in })
    }

    /// A screenshot twice the size of the window, as a Retina capture is.
    static let capture = ComputerCapture(id: "c1", pid: pid, windowID: window, bounds: windowBounds, pixelSize: CGSize(width: 800, height: 600))

    static func request(_ tool: String, _ arguments: [String: JSONValue], capture: ComputerCapture? = Rig.capture, windowID: Int? = window) -> ComputerInputRequest {
        ComputerInputRequest(tool: tool, arguments: ComputerArguments(arguments), session: "s",
                             target: ComputerInputTarget(pid: pid, windowID: windowID, resolved: nil, capture: capture))
    }
}

private func code(_ reply: JSONValue) -> String? { reply["structuredContent"]?["code"]?.string }
private func isError(_ reply: JSONValue) -> Bool { reply["isError"] == .bool(true) }

@Test func pressKeyPostsAuthenticatedKeysToTheTargetPidOnly() async throws {
    let rig = Rig()
    let reply = try await rig.input.pressKey(Rig.request("press_key", ["key": .string("l"), "modifiers": .array([.string("cmd")])]))
    #expect(!isError(reply) && reply["structuredContent"]?["effect"]?.string == "unverifiable")
    let posted = rig.sink.posted
    #expect(posted.map(\.type) == [.keyDown, .keyUp])
    #expect(posted.allSatisfy { $0.pid == pid && $0.authenticated && $0.keyCode == 37 })
    #expect(posted.allSatisfy { $0.flags & CGEventFlags.maskCommand.rawValue != 0 })
    #expect(rig.priming.calls == ["keys 42"] && rig.guarding.counts == (1, 1))
}

@Test func hotkeyHoldsEveryModifierAndPressesTheLastKey() async throws {
    let rig = Rig()
    _ = try await rig.input.hotkey(Rig.request("hotkey", ["keys": .array([.string("cmd"), .string("shift"), .string("t")])]))
    let posted = rig.sink.posted
    #expect(posted.map(\.keyCode) == [17, 17])
    #expect(posted[0].flags & CGEventFlags.maskShift.rawValue != 0 && posted[0].flags & CGEventFlags.maskCommand.rawValue != 0)
}

@Test func anUnprovenKeyWindowSendsNoKeys() async throws {
    let rig = Rig()
    rig.priming.refuseKeys = ComputerRefusal("window_not_key", "not key")
    let reply = try await rig.input.pressKey(Rig.request("press_key", ["key": .string("return")]))
    #expect(code(reply) == "window_not_key" && reply["structuredContent"]?["effect"]?.string == "refused")
    #expect(rig.sink.posted.isEmpty && rig.guarding.counts == (1, 1))
}

@Test func anUnknownKeyAndAForegroundRequestAreRefusedBeforeAnythingIsPosted() async throws {
    let rig = Rig()
    let unknown = try await rig.input.pressKey(Rig.request("press_key", ["key": .string("cmd+shift+t")]))
    #expect(code(unknown) == "invalid_argument" && (unknown["structuredContent"]?["hint"]?.string ?? "").contains("hotkey"))
    let foreground = try await rig.input.pressKey(Rig.request("press_key", ["key": .string("a"), "delivery_mode": .string("foreground")]))
    #expect(code(foreground) == "foreground_unavailable")
    let click = try await rig.input.click(Rig.request("click", ["x": .number(1), "y": .number(1), "delivery_mode": .string("foreground")]))
    #expect(code(click) == "foreground_unavailable")
    #expect(rig.sink.posted.isEmpty && rig.cursor.log.isEmpty)
}

@Test func aPixelClickMapsScreenshotPixelsToTheWindowAndPrimesBeforeTheRealClick() async throws {
    let rig = Rig()
    let reply = try await rig.input.click(Rig.request("click", ["x": .number(200), "y": .number(100), "capture_id": .string("c1")]))
    #expect(!isError(reply) && reply["structuredContent"]?["route"]?.string == "cgevent")
    let posted = rig.sink.posted
    #expect(posted.map(\.type) == [.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseUp])
    #expect(posted.allSatisfy { $0.pid == pid && !$0.authenticated })
    let target = CGPoint(x: 200, y: 250)
    #expect(posted[0].location == target && posted[3].location == target && posted[4].location == target)
    #expect(posted[1].location == CGPoint(x: -1, y: -1))
    #expect(rig.cursor.log == ["glide 200,250", "pulse"])
    #expect(rig.priming.calls == ["pointer 42"] && rig.guarding.counts == (1, 1))
}

@Test func aPixelCallIsRefusedWhenItsFrameCannotBeProven() async throws {
    var rig = Rig()
    let noCapture = try await rig.input.click(Rig.request("click", ["x": .number(5), "y": .number(5)], capture: nil))
    #expect(code(noCapture) == "px_capture_unavailable")
    let outside = try await rig.input.click(Rig.request("click", ["x": .number(5000), "y": .number(5)]))
    #expect(code(outside) == "point_outside_window")
    rig.windows.frames[window] = ComputerWindowFrame(pid: pid, bounds: CGRect(x: 100, y: 200, width: 700, height: 300), isOnScreen: true)
    let resized = try await rig.input.click(Rig.request("click", ["x": .number(5), "y": .number(5)]))
    #expect(code(resized) == "px_frame_mismatch")
    rig.windows.frames[window] = ComputerWindowFrame(pid: 1, bounds: windowBounds, isOnScreen: true)
    let foreign = try await rig.input.click(Rig.request("click", ["x": .number(5), "y": .number(5)]))
    #expect(code(foreign) == "window_target_not_found")
    rig.windows.frames[window] = nil
    let gone = try await rig.input.click(Rig.request("click", ["x": .number(5), "y": .number(5)]))
    #expect(code(gone) == "px_window_not_found")
    #expect(rig.sink.posted.isEmpty)
}

@Test func typeTextSendsOneUnprefixedKeyPairPerCharacterAndRealKeysForReturn() async throws {
    let rig = Rig()
    let reply = try await rig.input.typeText(Rig.request("type_text", ["text": .string("aB\n")]))
    #expect(!isError(reply) && reply["structuredContent"]?["delivered_chars"] == .number(3))
    let posted = rig.sink.posted
    #expect(posted.count == 6 && posted.allSatisfy { $0.pid == pid && $0.authenticated && $0.flags & CGEventFlags.maskShift.rawValue == 0 })
    #expect(posted.map(\.keyCode) == [0, 0, 0, 0, 36, 36])
}

@Test func typeTextRefusesATextTooLongForItsBudgetAndNamesTheChunkSize() async throws {
    let rig = Rig()
    let reply = try await rig.input.typeText(Rig.request("type_text", ["text": .string(String(repeating: "x", count: 4000)), "delay_ms": .number(200)]))
    #expect(code(reply) == "invalid_argument")
    #expect(reply["structuredContent"]?["max_chunk_chars"] == .int(277) && rig.sink.posted.isEmpty)
}

@Test func aDragInterpolatesItsPathAndMovesTheOverlayCursorAlongIt() async throws {
    let rig = Rig()
    let reply = try await rig.input.drag(Rig.request("drag", ["from_x": .number(0), "from_y": .number(0), "to_x": .number(400), "to_y": .number(0), "steps": .number(4)]))
    #expect(!isError(reply))
    let posted = rig.sink.posted
    #expect(posted.map(\.type) == [.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseDragged, .leftMouseDragged, .leftMouseDragged, .leftMouseDragged, .leftMouseUp])
    #expect(posted.allSatisfy { $0.pid == pid })
    #expect(posted[3].location == CGPoint(x: 100, y: 200) && posted[7].location == CGPoint(x: 300, y: 200) && posted[8].location == CGPoint(x: 300, y: 200))
    #expect(rig.cursor.log.first == "glide 100,200" && rig.cursor.log.filter { $0.hasPrefix("place") }.count == 5)
}

@Test func aDragThatStartsADragAndDropSessionIsReleasedAtOnceAndReported() async throws {
    var rig = Rig()
    let seen = OSAllocatedUnfairLock(initialState: 0)
    rig.windows.dragging = { _ in seen.withLock { $0 += 1; return $0 > 2 ? [900] : [] } }
    let reply = try await rig.input.drag(Rig.request("drag", ["from_x": .number(0), "from_y": .number(0), "to_x": .number(400), "to_y": .number(0), "steps": .number(4)]))
    #expect(isError(reply) && reply["structuredContent"]?["reason"]?.string == "drag_and_drop_session" && reply["structuredContent"]?["effect"]?.string == "no_drop")
    let posted = rig.sink.posted
    #expect(posted.last?.type == .leftMouseUp && posted.filter { $0.type == .leftMouseDragged }.count < 4)
}

@Test func aPixelScrollPostsWheelEventsToThePidAndAKeyScrollPostsKeys() async throws {
    let rig = Rig()
    let wheel = try await rig.input.scroll(Rig.request("scroll", ["direction": .string("down"), "amount": .number(2), "x": .number(200), "y": .number(100)]))
    #expect(!isError(wheel))
    let posted = rig.sink.posted
    #expect(posted.map(\.type) == [.mouseMoved, .scrollWheel, .scrollWheel])
    #expect(posted.dropFirst().allSatisfy { $0.pid == pid && $0.scrollY < 0 })
    let keys = try await rig.input.scroll(Rig.request("scroll", ["direction": .string("up"), "by": .string("page")], capture: nil))
    #expect(keys["structuredContent"]?["path"]?.string == "key_events")
    #expect(rig.sink.posted.suffix(2).map(\.keyCode) == [116, 116])
}

@Test func moveCursorMovesOnlyTheOverlayWithoutATargetAndRefusesTheRealPointer() async throws {
    let rig = Rig()
    let free = ComputerInputRequest(tool: "move_cursor", arguments: ComputerArguments(["x": .number(50), "y": .number(60)]), session: "s", target: nil)
    let moved = try await rig.input.moveCursor(free)
    #expect(!isError(moved))
    #expect(rig.cursor.log == ["glide 50,60"] && rig.sink.posted.isEmpty)
    let desktop = try await rig.input.moveCursor(Rig.request("move_cursor", ["x": .number(1), "y": .number(1), "scope": .string("desktop")]))
    #expect(code(desktop) == "background_unavailable")
    let hover = try await rig.input.moveCursor(Rig.request("move_cursor", ["x": .number(200), "y": .number(100)]))
    #expect(!isError(hover) && rig.sink.posted.map(\.type) == [.mouseMoved] && rig.sink.posted[0].pid == pid)
}

@Test func nothingInTheComputerSourcesReachesTheGlobalEventQueue() throws {
    let folder = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/RComputer/Computer")
    let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
    #expect(!files.isEmpty)
    for file in files {
        let text = try String(contentsOf: file, encoding: .utf8)
        #expect(!text.contains(".post(tap:") && !text.contains("hidEventTap") && !text.contains("CGWarpMouseCursorPosition") && !text.contains("CGDisplayMoveCursorToPoint"), "\(file.lastPathComponent)")
    }
}

@Test func pointerPlansPrimeBeforeTheRealPressAndAlwaysReleaseWhatTheyPress() {
    let click = PointerPlans.click(at: CGPoint(x: 5, y: 6), count: 9)
    #expect(click.map(\.kind) == [.move, .down, .up, .down, .up, .down, .up])
    #expect(click.filter(\.primer).allSatisfy { $0.point == PointerPlans.primerPoint })
    #expect(click.filter { $0.kind == .down && !$0.primer }.map(\.clickState) == [1, 2])
    let drag = PointerPlans.drag(from: .zero, to: CGPoint(x: 10, y: 0), steps: 500, duration: .seconds(1))
    #expect(drag.filter { $0.kind == .drag }.count == PointerPlans.maxDragSteps)
    #expect(drag.last?.kind == .up && drag.last?.point == CGPoint(x: 10, y: 0))
    #expect(PointerPlans.wheel(direction: "down", page: false)?.vertical == -1 && PointerPlans.wheel(direction: "left", page: true)?.horizontal == PointerPlans.pageLines)
    #expect(PointerPlans.wheel(direction: "sideways", page: false) == nil)
}

@Test func aPixelFrameScalesByTheCaptureAndRefusesAResizedWindow() throws {
    let frame = try PixelFrame(live: windowBounds, capture: CGSize(width: 800, height: 600), captured: windowBounds)
    #expect(frame.screenPoint(x: 800, y: 600) == CGPoint(x: 500, y: 500))
    let moved = try PixelFrame(live: windowBounds.offsetBy(dx: 30, dy: 0), capture: CGSize(width: 800, height: 600), captured: windowBounds)
    #expect(moved.screenPoint(x: 0, y: 0) == CGPoint(x: 130, y: 200))
    #expect(throws: PixelFrame.Failure.self) { try PixelFrame(live: CGRect(x: 0, y: 0, width: 500, height: 300), capture: CGSize(width: 800, height: 600), captured: windowBounds) }
    #expect(throws: PixelFrame.Failure.self) { try PixelFrame(live: .zero, capture: CGSize(width: 800, height: 600), captured: windowBounds) }
}

@Test func keyNamesFoldSpellingsAndModifiersAreHeldOnceEach() throws {
    #expect(ComputerKeys.code(for: "Page_Down") == 121 && ComputerKeys.code(for: "ArrowLeft") == 123 && ComputerKeys.code(for: "ESC") == 53)
    let plus = try ComputerKeys.chord(key: "+", modifiers: ["cmd"])
    #expect(plus.code == 24 && plus.flags.contains(.maskShift) && plus.flags.contains(.maskCommand))
    let twice = try ComputerKeys.chord(key: "a", modifiers: ["cmd", "command"])
    #expect(twice.modifiers.count == 1)
    #expect(throws: ComputerKeyError.self) { try ComputerKeys.chord(keys: ["cmd"]) }
    #expect(throws: ComputerKeyError.self) { try ComputerKeys.chord(key: "a", modifiers: ["hyper"]) }
}

@Test func cursorGlidesEndExactlyOnTheTargetWithinABoundedNumberOfFrames() {
    let near = CursorMotion.path(from: .zero, to: CGPoint(x: 3, y: 0))
    let far = CursorMotion.path(from: .zero, to: CGPoint(x: 90_000, y: 40_000))
    #expect(near.count == CursorMotion.minFrames && far.count == CursorMotion.maxFrames)
    #expect(near.last == CGPoint(x: 3, y: 0) && far.last == CGPoint(x: 90_000, y: 40_000))
    #expect(zip(far, far.dropFirst()).allSatisfy { $0.0.x <= $0.1.x })
}

@Test func keyWindowRecordsCarryTheWindowIdAndDirection() {
    let focus = WindowServerRecord.focus(window: 0x0102_0304, gaining: true)
    #expect(focus.count == WindowServerRecord.size && focus[4] == 0xF8 && focus[8] == 0x0D && focus[0x8A] == 1)
    #expect(Array(focus[0x3C..<0x40]) == [0x04, 0x03, 0x02, 0x01])
    #expect(WindowServerRecord.focus(window: 1, gaining: false)[0x8A] == 2)
    let key = WindowServerRecord.makeKey(window: 9, kind: 2)
    #expect(key[8] == 2 && key[0x3A] == 0x10 && key[0x20..<0x30].allSatisfy { $0 == 0xFF })
}

@Test func keyFocusNoticesAreClassifiedAndTheNewestLiveTheftIsReleased() {
    let lost = KeyFocusNotice.lostKeyFocus
    #expect(KeyFocusNotice.classify(type: 21, subtype: lost, thief: 500, ownPID: 1, isGuarded: { $0 == 500 }) == .releaseAndDrop)
    #expect(KeyFocusNotice.classify(type: 21, subtype: lost, thief: 1, ownPID: 1, isGuarded: { _ in true }) == .dropOwn)
    #expect(KeyFocusNotice.classify(type: 21, subtype: lost, thief: 501, ownPID: 1, isGuarded: { $0 == 500 }) == .pass)
    #expect(KeyFocusNotice.classify(type: 5, subtype: lost, thief: 500, ownPID: 1, isGuarded: { _ in true }) == .pass)
    #expect(KeyFocusNotice.classify(type: 21, subtype: 0x1, thief: 500, ownPID: 1, isGuarded: { _ in true }) == .pass)
    var tried: [Int32] = []
    let released = KeyFocusNotice.releaseNewest(below: 10) { id in tried.append(id); return id == 8 ? 0 : 1010 }
    #expect(released == 8 && tried == [9, 8])
    #expect(KeyFocusNotice.releaseNewest(below: 10, release: { _ in 1010 }) == nil)
}

@Test func aKeyFocusLeaseEndsOnceEvenWhenEndedAndDropped() {
    let ends = OSAllocatedUnfairLock(initialState: 0)
    do {
        let lease = KeyFocusLease { ends.withLock { $0 += 1 } }
        lease.end(); lease.end()
    }
    #expect(ends.withLock { $0 } == 1)
}
