import CoreGraphics
import Foundation
import os
import Testing
@testable import RChat
@testable import RComputer
@testable import RHome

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
    var top: (window: Int, pid: pid_t)?
    func frame(of window: Int) -> ComputerWindowFrame? { frames[window] }
    func draggingWindows(of pid: pid_t) -> Set<Int> { dragging(0) }
    func topmost(at point: CGPoint) -> (window: Int, pid: pid_t)? { top }
}

/// The user's pointer and front app, recorded instead of touched. A gesture's events land here, not in the sink that is addressed to one pid.
final class FakeRealHost: RealPointerHost, @unchecked Sendable {
    struct Posted: Equatable { var type: CGEventType; var location: CGPoint; var clickState: Int64; var keyCode: Int64 = 0; var flags: UInt64 = 0; var tag: Int64 = 0 }
    private let lock = OSAllocatedUnfairLock(initialState: (posted: [Posted](), forwarded: [pid_t](), at: CGPoint(x: 900, y: 900), frontChecks: 0))
    var refuseFront = false
    var losesFront = false
    /// The front is lost once this many key-downs have been posted, whatever the pace.
    var losesFrontAfterKeyDowns: Int?
    /// The displays, when set: the pointer stops at their edge, as the system's does, and the poster is told where that is.
    var screen: CGRect?
    var posted: [Posted] { lock.withLock { $0.posted } }
    func onScreen(_ point: CGPoint) -> CGPoint {
        guard let screen else { return point }
        return CGPoint(x: min(max(point.x, screen.minX), screen.maxX - 1), y: min(max(point.y, screen.minY), screen.maxY - 1))
    }
    var forwarded: [pid_t] { lock.withLock { $0.forwarded } }
    /// A real pointer follows the events it is sent.
    func post(_ event: CGEvent) {
        let entry = Posted(type: event.type, location: event.location, clickState: event.getIntegerValueField(.mouseEventClickState),
                           keyCode: event.getIntegerValueField(.keyboardEventKeycode), flags: event.flags.rawValue, tag: event.getIntegerValueField(.eventSourceUserData))
        lock.withLock {
            $0.posted.append(entry)
            if entry.type != .keyDown && entry.type != .keyUp && entry.type != .flagsChanged { $0.at = onScreen(entry.location) }
        }
    }
    var location: CGPoint { lock.withLock { $0.at } }
    func setLocation(_ point: CGPoint) { lock.withLock { $0.at = point } }
    func bringForward(pid: pid_t, window: Int?) async -> Bool {
        lock.withLock { $0.forwarded.append(pid) }
        return !refuseFront
    }
    func isFrontmost(pid: pid_t) async -> Bool {
        lock.withLock { $0.frontChecks += 1 }
        return !losesFront && !(losesFrontAfterKeyDowns.map { limit in posted.filter { $0.type == .keyDown }.count >= limit } ?? false)
    }
    var frontChecks: Int { lock.withLock { $0.frontChecks } }
}

/// Stands in for the user's keyboard and mouse: `trips` is asked at every check and says whether the user has just taken over.
final class FakeMonitor: UserInputMonitor, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: (started: 0, stopped: 0))
    var trips: @Sendable () -> Bool = { false }
    var counts: (started: Int, stopped: Int) { lock.withLock { $0 } }

    private struct Watch: UserInputWatch {
        let monitor: FakeMonitor
        var tookOver: Bool { monitor.trips() }
        func stop() { monitor.lock.withLock { $0.stopped += 1 } }
    }

    func start() -> any UserInputWatch {
        lock.withLock { $0.started += 1 }
        return Watch(monitor: self)
    }
}

struct FixedLayouts: KeyboardLayoutProvider {
    var map: KeyboardKeymap? = USLayout.keymap
    func keymap(ascii: Bool) async -> KeyboardKeymap? { map }
}

/// A US keyboard as a layout translation, from the fixed key codes, so tests never depend on the layout of the machine running them.
enum USLayout {
    static let base = Array("abcdefghijklmnopqrstuvwxyz0123456789=-][';\\,./`")
    static let shifted: [Character: Character] = ["1": "!", "2": "@", "3": "#", "4": "$", "5": "%", "6": "^", "7": "&", "8": "*", "9": "(", "0": ")", "=": "+", "-": "_",
                                                  "]": "}", "[": "{", "'": "\"", ";": ":", "\\": "|", ",": "<", ".": ">", "/": "?", "`": "~"]
    static let codes: [CGKeyCode: Character] = {
        var codes: [CGKeyCode: Character] = [49: " "]
        for character in base { if let code = ComputerKeys.code(for: String(character)) { codes[code] = character } }
        return codes
    }()
    static func translate(_ code: CGKeyCode, _ shift: Bool, _ option: Bool) -> String? {
        guard !option, let character = codes[code] else { return nil }
        guard shift else { return String(character) }
        return String(shifted[character] ?? Character(character.uppercased()))
    }
    static let keymap = KeyboardKeymap(translate: translate)
    /// What a key code types with or without Shift, for replaying a typing plan into text.
    static func character(_ code: CGKeyCode, shift: Bool) -> Character? { translate(code, shift, false)?.first }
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
    private let shown = OSAllocatedUnfairLock(initialState: [String]())
    var activities: [String] { shown.withLock { $0 } }
    func begin(_ activity: CursorActivity) async { shown.withLock { $0.append("begin \(activity)") } }
    func end(_ activity: CursorActivity) async { shown.withLock { $0.append("end \(activity)") } }
}

final class RecordingMotion: ComputerMotion, @unchecked Sendable {
    struct Played: Equatable { var arrival: TimeInterval; var window: Int?; var start: CGPoint; var end: CGPoint }
    private let lock = OSAllocatedUnfairLock(initialState: [Played]())
    var played: [Played] { lock.withLock { $0 } }
    func play(_ plan: MotionPlan, window: Int?) async {
        lock.withLock { $0.append(Played(arrival: plan.arrival, window: window, start: plan.start, end: plan.end)) }
    }
}

/// A pasteboard held in memory, with the change count the real one keeps.
final class FakeClipboard: ClipboardHost, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: (items: [[String: Data]](), count: 0, writes: 0))
    init(_ items: [[String: Data]] = []) { lock.withLock { $0.items = items } }
    var changeCount: Int { lock.withLock { $0.count } }
    var items: [[String: Data]] { lock.withLock { $0.items } }
    /// Writes since the start, which a paste makes two of: the text and the restore.
    var writes: Int { lock.withLock { $0.writes } }
    /// Set to make the pasteboard unreadable in whole, as one holding a file promise is.
    var unreadable = false
    func contents() -> [[String: Data]]? { unreadable ? nil : items }
    func write(_ items: [[String: Data]]) -> Int {
        lock.withLock { $0.items = items; $0.count += 1; $0.writes += 1; return $0.count }
    }
}

final class CountingGuard: KeyFocusGuarding, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: (armed: 0, ended: 0))
    var counts: (armed: Int, ended: Int) { lock.withLock { $0 } }
    func protect(_ target: pid_t) async -> KeyFocusLease? {
        lock.withLock { $0.armed += 1 }
        return KeyFocusLease { [lock] in lock.withLock { $0.ended += 1 } }
    }
}

/// Stands in for the menu bar: records the equivalents asked for and says whether an item took the press.
final class RecordingMenus: MenuKeyPressing, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock(initialState: [MenuKeyEquivalent]())
    let pressing: Bool
    init(pressing: Bool) { self.pressing = pressing }
    var asked: [MenuKeyEquivalent] { lock.withLock { $0 } }
    func press(_ equivalent: MenuKeyEquivalent, pid: pid_t) async -> Bool { lock.withLock { $0.append(equivalent) }; return pressing }
}

private let pid: pid_t = 777
private let window = 42
private let windowBounds = CGRect(x: 100, y: 200, width: 400, height: 300)

private struct Rig {
    let sink = RecordingSink()
    let priming = FakePriming()
    let cursor = RecordingCursor()
    let guarding = CountingGuard()
    let host = FakeRealHost()
    let monitor = FakeMonitor()
    let clipboard: FakeClipboard
    let pasteboard: BorrowedPaste
    var windows = FakeWindows(frames: [window: ComputerWindowFrame(pid: pid, bounds: windowBounds, isOnScreen: true)])
    var realPointer = false
    var motion: RecordingMotion?
    var menus: any MenuKeyPressing = RecordingMenus(pressing: false)

    init() {
        let board = FakeClipboard()
        clipboard = board
        pasteboard = BorrowedPaste(clipboard: board, settle: .zero)
    }

    var input: NativeComputerInput {
        let allowed = realPointer
        return NativeComputerInput(sink: sink, windows: windows, priming: priming, focusGuard: guarding, cursor: cursor, real: host, realPointer: { allowed },
                                   layouts: FixedLayouts(), takeover: monitor, pasteboard: pasteboard, menus: menus, motion: motion, pause: { _ in })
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

@Test func aCommandChordGoesToTheTargetPidAloneWithoutTheAuthenticationEnvelope() async throws {
    let rig = Rig()
    let reply = try await rig.input.pressKey(Rig.request("press_key", ["key": .string("l"), "modifiers": .array([.string("cmd")])]))
    #expect(!isError(reply) && reply["structuredContent"]?["effect"]?.string == "unverifiable")
    let posted = rig.sink.posted
    #expect(posted.map(\.type) == [.keyDown, .keyUp])
    #expect(posted.allSatisfy { $0.pid == pid && !$0.authenticated && $0.keyCode == 37 })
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

@Test func anUnknownKeyAndAForegroundRequestWithTheSettingOffAreRefusedBeforeAnythingIsPosted() async throws {
    let rig = Rig()
    let unknown = try await rig.input.pressKey(Rig.request("press_key", ["key": .string("cmd+shift+t")]))
    #expect(code(unknown) == "invalid_argument" && (unknown["structuredContent"]?["hint"]?.string ?? "").contains("hotkey"))
    let foreground = try await rig.input.pressKey(Rig.request("press_key", ["key": .string("a"), "delivery_mode": .string("foreground")]))
    #expect(code(foreground) == "foreground_unavailable")
    let click = try await rig.input.click(Rig.request("click", ["x": .number(1), "y": .number(1), "delivery_mode": .string("foreground")]))
    #expect(code(click) == "foreground_unavailable")
    #expect(rig.sink.posted.isEmpty && rig.cursor.log.isEmpty && rig.host.posted.isEmpty && rig.host.forwarded.isEmpty)
}

@Test func aForegroundClickBringsTheAppForwardMovesTheRealPointerAndLeavesItWhereItEnded() async throws {
    var rig = Rig()
    rig.realPointer = true
    let input = rig.input
    let reply = try await input.click(Rig.request("click", ["x": .number(200), "y": .number(100), "capture_id": .string("c1"), "delivery_mode": .string("foreground")]))
    #expect(!isError(reply) && reply["structuredContent"]?["delivery"]?["mode"]?.string == "foreground")
    #expect(rig.host.forwarded == [pid] && rig.sink.posted.isEmpty && rig.priming.calls.isEmpty)
    let target = CGPoint(x: 200, y: 250)
    let posted = rig.host.posted
    let press = try #require(posted.firstIndex { $0.type == .leftMouseDown })
    #expect(posted[press + 1].type == .leftMouseUp && posted[press].location == target && posted[press].clickState == 1)
    #expect(posted[..<press].allSatisfy { $0.type == .mouseMoved } && posted[..<press].count > 10, "the pointer travels there in steps, with no off-screen primer")
    #expect(posted[press - 1].location == target, "and arrives exactly on the aim")
    #expect(posted.last?.type == .leftMouseUp && rig.host.location == target, "nothing moves the pointer back: it stays where Rick left it")
    #expect(posted.allSatisfy { $0.tag == RickInputTag.value }, "every real event is tagged as Rick's own")
    #expect(rig.cursor.log.allSatisfy { $0 == "pulse" } && rig.cursor.log.contains("pulse"), "the agent cursor plays no path while the real pointer moves")
    #expect(rig.monitor.counts.started == 1 && rig.monitor.counts.stopped == 0, "the watch outlives the gesture")
    await input.finish()
    #expect(rig.monitor.counts.stopped == 1, "and ends with the session")
}

@Test func theRealPointerStaysWhereTheUserMovedItAndNeverClicksThroughAnotherWindow() async throws {
    var rig = Rig()
    rig.realPointer = true
    let args: [String: JSONValue] = ["x": .number(200), "y": .number(100), "capture_id": .string("c1"), "delivery_mode": .string("foreground")]
    rig.windows.top = (window: 9, pid: 5)
    let covered = try await rig.input.click(Rig.request("click", args))
    #expect(code(covered) == "target_occluded" && rig.host.posted.isEmpty)
    rig.windows.top = (window: 43, pid: pid)
    let sibling = try await rig.input.click(Rig.request("click", args))
    #expect(code(sibling) == "target_occluded" && rig.host.posted.isEmpty, "another window of the same app can cover the point too")
    var matching = Rig()
    matching.realPointer = true
    matching.windows.top = (window: window, pid: pid)
    let uncovered = try await matching.input.click(Rig.request("click", args))
    #expect(!isError(uncovered) && !matching.host.posted.isEmpty)
    var losing = Rig()
    losing.realPointer = true
    losing.host.losesFront = true
    let slipped = try await losing.input.click(Rig.request("click", args))
    #expect(code(slipped) == "foreground_unavailable" && losing.host.posted.isEmpty, "the app was no longer in front when the events were due")
    rig.windows.top = nil
    let hostile = rig.host
    let grabbed = NativeComputerInput(sink: rig.sink, windows: rig.windows, priming: rig.priming, focusGuard: rig.guarding, cursor: rig.cursor, real: hostile, realPointer: { true },
                                      layouts: FixedLayouts(), takeover: rig.monitor, pause: { _ in
                                          if hostile.posted.contains(where: { $0.type == .leftMouseUp }) { hostile.setLocation(CGPoint(x: 5, y: 5)) }
                                      })
    _ = try await grabbed.click(Rig.request("click", args))
    #expect(hostile.posted.last?.type == .leftMouseUp, "the user took the pointer after the click, so it is not pulled back")
    var stuck = Rig()
    stuck.realPointer = true
    stuck.host.refuseFront = true
    let refused = try await stuck.input.click(Rig.request("click", args))
    #expect(code(refused) == "foreground_unavailable" && stuck.host.posted.isEmpty)
}

@Test func aCancelledForegroundClickStillReleasesTheButtonAndStopsWhereItWas() async throws {
    let rig = Rig()
    let host = rig.host
    let cancelled = OSAllocatedUnfairLock(initialState: false)
    let input = NativeComputerInput(sink: rig.sink, windows: rig.windows, priming: rig.priming, focusGuard: rig.guarding, cursor: rig.cursor, real: host, realPointer: { true },
                                    layouts: FixedLayouts(), takeover: rig.monitor, pause: { _ in
                                        if host.posted.contains(where: { $0.type == .leftMouseDown }), !cancelled.withLock({ let was = $0; $0 = true; return was }) {
                                            withUnsafeCurrentTask { $0?.cancel() }
                                        }
                                        try Task.checkCancellation()
                                    })
    let args: [String: JSONValue] = ["x": .number(200), "y": .number(100), "capture_id": .string("c1"), "delivery_mode": .string("foreground")]
    let click = Task { try await input.click(Rig.request("click", args)) }
    _ = await click.result
    let posted = host.posted
    #expect(posted.contains { $0.type == .leftMouseDown } && posted.last?.type == .leftMouseUp, "the release goes out even when the gesture is cut short")
    #expect(host.location == CGPoint(x: 200, y: 250), "and the pointer is not sent anywhere afterwards")
}

@Test func aForegroundDragReachesTheDropWithoutGivingUpOnADragSession() async throws {
    var rig = Rig()
    rig.realPointer = true
    rig.windows.dragging = { _ in [1] }
    let reply = try await rig.input.drag(Rig.request("drag", ["from_x": .number(0), "from_y": .number(0), "to_x": .number(100), "to_y": .number(0), "steps": .number(4), "delivery_mode": .string("foreground")]))
    #expect(!isError(reply))
    let posted = rig.host.posted
    let kinds = posted.map(\.type)
    let press = try #require(kinds.firstIndex(of: .leftMouseDown))
    #expect(kinds.first == .mouseMoved && kinds.filter { $0 == .leftMouseDragged }.count > 4 && rig.sink.posted.isEmpty)
    #expect(posted[press].location == CGPoint(x: 100, y: 200) && kinds[(press + 1)..<(kinds.lastIndex(of: .leftMouseUp) ?? press)].allSatisfy { $0 == .leftMouseDragged })
    #expect(posted.contains { $0.type == .leftMouseDragged && $0.location == CGPoint(x: 150, y: 200) })
    #expect(posted.contains { $0.type == .leftMouseUp && $0.location == CGPoint(x: 150, y: 200) })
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
    #expect(rig.cursor.log == ["place 200,250", "pulse"])
    #expect(rig.monitor.counts.started == 0, "a background click never watches the user's input")
    #expect(rig.priming.calls == ["pointer 42"] && rig.guarding.counts == (1, 1))
}

@Test func refusalsSpeakInTheComputerToolsWordsAndRuleOutAnotherApp() async throws {
    var rig = Rig()
    let noCapture = try await rig.input.click(Rig.request("click", ["x": .number(5), "y": .number(5)], capture: nil))
    let wrongWindow = try await rig.input.click(Rig.request("click", ["x": .number(5), "y": .number(5)], capture: ComputerCapture(id: "c2", pid: pid, windowID: window + 1, bounds: windowBounds, pixelSize: CGSize(width: 800, height: 600))))
    let noWindow = try await rig.input.click(Rig.request("click", ["x": .number(5), "y": .number(5)], windowID: nil))
    rig.windows.frames[window] = ComputerWindowFrame(pid: pid, bounds: windowBounds, isOnScreen: false)
    let away = try await rig.input.pressKey(Rig.request("press_key", ["key": .string("a")]))
    for reply in [noCapture, wrongWindow, noWindow, away] {
        let words = ActionReport(reply).message
        for internalName in ["get_window_state", "list_windows", "capture_id", "window_id", "element_token"] { #expect(!words.contains(internalName), "\(internalName) in: \(words)") }
    }
    let report = ActionReport(away)
    #expect(report.message.contains("never acts on a different app") && report.next == "run computer launch with the app's name, then look again")
    #expect(ActionReport(noCapture).message.contains("look with pixels=true"))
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
    #expect(reply["structuredContent"]?["max_chunk_chars"] == .int(384) && rig.sink.posted.isEmpty)
}

@Test func aDragInterpolatesItsPathAndMovesTheOverlayCursorAlongIt() async throws {
    let rig = Rig()
    let reply = try await rig.input.drag(Rig.request("drag", ["from_x": .number(0), "from_y": .number(0), "to_x": .number(400), "to_y": .number(0), "steps": .number(4)]))
    #expect(!isError(reply))
    let posted = rig.sink.posted
    #expect(posted.map(\.type) == [.mouseMoved, .leftMouseDown, .leftMouseUp, .leftMouseDown, .leftMouseDragged, .leftMouseDragged, .leftMouseDragged, .leftMouseDragged, .leftMouseUp])
    #expect(posted.allSatisfy { $0.pid == pid })
    #expect(posted[3].location == CGPoint(x: 100, y: 200) && posted[7].location == CGPoint(x: 300, y: 200) && posted[8].location == CGPoint(x: 300, y: 200))
    #expect(rig.cursor.log.first == "place 100,200" && rig.cursor.log.filter { $0.hasPrefix("place") }.count == 6)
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
    #expect(rig.cursor.log == ["place 50,60"] && rig.sink.posted.isEmpty)
    let desktop = try await rig.input.moveCursor(Rig.request("move_cursor", ["x": .number(1), "y": .number(1), "scope": .string("desktop")]))
    #expect(code(desktop) == "background_unavailable")
    let hover = try await rig.input.moveCursor(Rig.request("move_cursor", ["x": .number(200), "y": .number(100)]))
    #expect(!isError(hover) && rig.sink.posted.map(\.type) == [.mouseMoved] && rig.sink.posted[0].pid == pid)
}

@Test func nothingInTheComputerSourcesReachesTheGlobalEventQueue() throws {
    let folder = Bundle.module.resourceURL!.appendingPathComponent("Sources/RComputer/Computer")
    let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "swift" }
    #expect(!files.isEmpty)
    for file in files {
        let text = try String(contentsOf: file, encoding: .utf8)
        // Only the real-pointer host may post to the HID tap; every other path is addressed to one process.
        let hid = !text.contains(".post(tap:") && !text.contains("hidEventTap")
        #expect(hid || file.lastPathComponent == "RealPointer.swift", "\(file.lastPathComponent)")
        #expect(!text.contains("CGWarpMouseCursorPosition") && !text.contains("CGDisplayMoveCursorToPoint"), "\(file.lastPathComponent)")
    }
}

@Test func pointerPlansPrimeBeforeTheRealPressAndAlwaysReleaseWhatTheyPress() {
    let click = PointerPlans.click(at: CGPoint(x: 5, y: 6), count: 9)
    #expect(click.map(\.kind) == [.move, .down, .up, .down, .up, .down, .up])
    #expect(click.filter(\.primer).allSatisfy { $0.point == PointerPlans.primerPoint })
    #expect(click.filter { $0.kind == .down && !$0.primer }.map(\.clickState) == [1, 2])
    #expect(PointerPlans.click(at: CGPoint(x: 5, y: 6), count: 1, primed: false).map(\.kind) == [.move, .down, .up], "the real pointer is never sent off-screen")
    #expect(PointerPlans.drag(from: .zero, to: CGPoint(x: 10, y: 0), steps: 3, duration: .zero, primed: false).filter(\.primer).isEmpty)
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

@Test func theSettingsFileGateIsOnUnlessAppControlIsOff() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("pointer-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let home = RickHome(root: root)
    #expect(ComputerPointerSetting.enabled(home: home), "no file")
    for (text, expected) in [("{}", true), (#"{"app_control": true}"#, true), (#"{"app_control": false}"#, false), (#"{"computer_real_pointer": false}"#, true), ("{ not json", true), ("", true)] {
        try Data(text.utf8).write(to: home.settings)
        #expect(ComputerPointerSetting.enabled(home: home) == expected, "\(text)")
    }
}

// MARK: Real delivery

private struct Real {
    var rig = Rig()
    init() { rig.realPointer = true }
    func type(_ text: String, extra: [String: JSONValue] = [:]) async throws -> JSONValue {
        try await rig.input.typeText(Rig.request("type_text", ["text": .string(text), "delivery_mode": .string("foreground")].merging(extra) { $1 }))
    }
}

private func reason(_ reply: JSONValue) -> String? { reply["structuredContent"]?["reason"]?.string }

@Test func foregroundTypingPressesRealShiftAndLayoutKeysThroughTheHIDTapOnly() async throws {
    let real = Real()
    let reply = try await real.type("Ab!")
    #expect(reply["isError"] != .bool(true) && real.rig.sink.posted.isEmpty && real.rig.priming.calls == ["keys 42"])
    let posted = real.rig.host.posted
    #expect(posted.allSatisfy { $0.tag == RickInputTag.value })
    let keyed = posted.filter { $0.type == .keyDown }
    #expect(keyed.map(\.keyCode) == [0, 11, 18])
    #expect(keyed[0].flags & CGEventFlags.maskShift.rawValue != 0 && keyed[1].flags & CGEventFlags.maskShift.rawValue == 0 && keyed[2].flags & CGEventFlags.maskShift.rawValue != 0)
    let shifts = posted.filter { $0.type == .flagsChanged }
    #expect(shifts.allSatisfy { $0.keyCode == 56 } && shifts.count == 4, "Shift goes down and up as a real key, twice")
    #expect(posted.filter { $0.type == .keyUp }.count == 3)
    #expect(real.rig.monitor.counts.started == 1)
    #expect(real.rig.host.forwarded == [pid])
}

@Test func aCharacterTheLayoutLacksIsTypedAsAPayloadAndTheTextCountIsReported() async throws {
    let real = Real()
    let reply = try await real.type("é\n")
    #expect(reply["structuredContent"]?["delivered_chars"] == .number(2))
    let downs = real.rig.host.posted.filter { $0.type == .keyDown }
    #expect(downs.map(\.keyCode) == [0, 36])
}

@Test func foregroundTypingChecksTheAppIsStillInFrontBeforeEachChunkAndRefusesWhenItIsNot() async throws {
    let real = Real()
    _ = try await real.type(String(repeating: "a", count: NativeComputerInput.pasteThreshold - 1))
    #expect(real.rig.host.frontChecks >= 3)
    let losing = Real()
    losing.rig.host.losesFront = true
    let reply = try await losing.type("hello")
    #expect(reply["structuredContent"]?["code"]?.string == "foreground_unavailable" && reason(reply) == "activation_lost" && losing.rig.host.posted.isEmpty)
}

@Test func aForegroundChordPressesRealModifiersAroundItsKey() async throws {
    let real = Real()
    _ = try await real.rig.input.hotkey(Rig.request("hotkey", ["keys": .array([.string("cmd"), .string("l")]), "delivery_mode": .string("foreground")]))
    let posted = real.rig.host.posted
    #expect(posted.map(\.type) == [.flagsChanged, .keyDown, .keyUp, .flagsChanged] && posted.map(\.keyCode) == [55, 37, 37, 55])
    #expect(posted[1].flags & CGEventFlags.maskCommand.rawValue != 0 && posted[3].flags & CGEventFlags.maskCommand.rawValue == 0)
    #expect(real.rig.sink.posted.isEmpty)
}

@Test func backgroundTypingStaysOnThePerPidRouteAndNeverWatchesTheUser() async throws {
    let rig = Rig()
    let reply = try await rig.input.typeText(Rig.request("type_text", ["text": .string("Hi")]))
    #expect(reply["structuredContent"]?["event_route"]?.string == "skylight_per_pid")
    #expect(rig.sink.posted.count == 4 && rig.host.posted.isEmpty && rig.monitor.counts.started == 0)
}

@Test func aDeadKeyIsNeverTypedAsItsKeyAndItsCharacterGoesOutAsAPayload() async throws {
    // US-International: the apostrophe, quote, grave, tilde and caret keys start an accent that would fuse with the next letter.
    let international = KeyboardKeymap { code, shift, option in
        let dead: Set<CGKeyCode> = [39, 50]
        return dead.contains(code) || (shift && code == 22) ? nil : USLayout.translate(code, shift, option)
    }
    #expect(international.stroke(for: "'") == nil && international.stroke(for: "\"") == nil && international.stroke(for: "`") == nil && international.stroke(for: "~") == nil)
    #expect(international.stroke(for: "a") == KeyStroke(code: 0) && international.stroke(for: ",") != nil)
    var rig = Rig()
    rig.realPointer = true
    let input = NativeComputerInput(sink: rig.sink, windows: rig.windows, priming: rig.priming, focusGuard: rig.guarding, cursor: rig.cursor, real: rig.host, realPointer: { true },
                                    layouts: FixedLayouts(map: international), takeover: rig.monitor, pause: { _ in })
    let reply = try await input.typeText(Rig.request("type_text", ["text": .string("it's"), "delivery_mode": .string("foreground")]))
    #expect(!isError(reply) && reply["structuredContent"]?["delivered_chars"] == .number(4))
    let keyed = rig.host.posted.filter { $0.type == .keyDown }
    #expect(keyed.map(\.keyCode) == [34, 17, 0, 1], "the apostrophe is a payload on key 0, never key 39")
}

// MARK: Takeover

@Test func aUserWhoTypesMidwayStopsTheRunReleasesEveryKeyAndGetsARefusal() async throws {
    let real = Real()
    let host = real.rig.host
    real.rig.monitor.trips = { host.posted.count >= 9 }
    let reply = try await real.type(String(repeating: "A", count: 30))
    #expect(reply["structuredContent"]?["code"]?.string == "user_took_over" && reason(reply) == "user_took_over" && reply["isError"] == .bool(true))
    #expect(reply["structuredContent"]?["effect"]?.string == "refused")
    let delivered = reply["structuredContent"]?["delivered_chars"]?.double ?? -1
    #expect(delivered >= 1 && delivered < 30)
    let posted = host.posted
    #expect(posted.filter { $0.type == .keyDown }.count == posted.filter { $0.type == .keyUp }.count, "no key is left down")
    #expect(posted.last?.type == .flagsChanged && posted.last?.flags == 0, "and Shift is lifted last")
    #expect(posted.count < 60 && real.rig.monitor.counts.started == 1 && real.rig.monitor.counts.stopped == 1)
}

@Test func aUserWhoTakesTheMouseMidwayStopsTheClickBeforeItPressesAnything() async throws {
    let real = Real()
    let host = real.rig.host
    real.rig.monitor.trips = { host.posted.count >= 6 }
    let reply = try await real.rig.input.click(Rig.request("click", ["x": .number(200), "y": .number(100), "delivery_mode": .string("foreground")]))
    #expect(reply["structuredContent"]?["code"]?.string == "user_took_over")
    let kinds = host.posted.map(\.type)
    #expect(kinds.allSatisfy { $0 == .mouseMoved } && kinds.count == 6, "the path stops and the user's pointer is not fought over")
    #expect(real.rig.monitor.counts.started == 1 && real.rig.monitor.counts.stopped == 1)
}

@Test func aUserWhoTakesOverBetweenPressAndReleaseStillGetsTheButtonReleasedAndNoPointerRestore() async throws {
    let real = Real()
    let host = real.rig.host
    real.rig.monitor.trips = { host.posted.contains { $0.type == .leftMouseDown } }
    let reply = try await real.rig.input.click(Rig.request("click", ["x": .number(200), "y": .number(100), "delivery_mode": .string("foreground")]))
    #expect(reply["structuredContent"]?["code"]?.string == "user_took_over")
    let kinds = host.posted.map(\.type)
    #expect(kinds.filter { $0 == .leftMouseDown }.count == 1 && kinds.last == .leftMouseUp, "the release is the last thing posted, so nothing is held and the pointer is left alone")
}

@Test func aUserWhoTakesOverDuringARealDragReleasesTheButtonWhereItStands() async throws {
    let real = Real()
    let host = real.rig.host
    real.rig.monitor.trips = { host.posted.filter { $0.type == .leftMouseDragged }.count >= 3 }
    let reply = try await real.rig.input.drag(Rig.request("drag", ["from_x": .number(0), "from_y": .number(0), "to_x": .number(300), "to_y": .number(0), "delivery_mode": .string("foreground")]))
    #expect(reply["structuredContent"]?["code"]?.string == "user_took_over")
    let kinds = host.posted.map(\.type)
    #expect(kinds.last == .leftMouseUp && kinds.filter { $0 == .leftMouseDragged }.count == 3)
}

@Test func aPointerMovedAwayFromWhereRickPutItCountsAsTheUsersEvenWithoutAnEventTap() async throws {
    let real = Real()
    let host = real.rig.host
    let moved = LockedCount()
    // The cursor's own motion shares this pause, so the move waits on the path's third post, which only the gesture makes.
    let hostile = NativeComputerInput(sink: real.rig.sink, windows: real.rig.windows, priming: real.rig.priming, focusGuard: real.rig.guarding, cursor: real.rig.cursor, real: host,
                                      realPointer: { true }, layouts: FixedLayouts(), takeover: BlindMonitor(), pause: { _ in if host.posted.count >= 3, moved.bump() == 1 { host.setLocation(CGPoint(x: 5, y: 5)) } })
    let reply = try await hostile.click(Rig.request("click", ["x": .number(200), "y": .number(100), "delivery_mode": .string("foreground")]))
    #expect(reply["structuredContent"]?["code"]?.string == "user_took_over")
    #expect(!host.posted.contains { $0.type == .leftMouseDown })
}

@Test func aPointerMovedAfterRickNotedItButBeforeTheFirstCheckCountsAsTheUsers() async throws {
    struct NudgingMonitor: UserInputMonitor {
        let host: FakeRealHost
        func start() -> any UserInputWatch { host.setLocation(CGPoint(x: 5, y: 5)); return BlindWatch() }
    }
    let real = Real()
    let host = real.rig.host
    let nudging = NativeComputerInput(sink: real.rig.sink, windows: real.rig.windows, priming: real.rig.priming, focusGuard: real.rig.guarding, cursor: real.rig.cursor, real: host,
                                      realPointer: { true }, layouts: FixedLayouts(), takeover: NudgingMonitor(host: host), pause: { _ in })
    let reply = try await nudging.click(Rig.request("click", ["x": .number(200), "y": .number(100), "delivery_mode": .string("foreground")]))
    #expect(reply["structuredContent"]?["code"]?.string == "user_took_over")
    #expect(host.posted.isEmpty, "nothing is posted against a pointer that is already the user's")
}

@Test func aPointerThatMovedBeforeTheFirstCheckIsTheUsersOnceTheStartIsKnown() throws {
    var pointer = CGPoint(x: 100, y: 100)
    let seeded = TakeoverCheck(watch: BlindWatch(), pointer: { pointer }, startingAt: CGPoint(x: 100, y: 100))
    pointer = CGPoint(x: 300, y: 300)
    #expect(throws: ComputerRefusal.self) { try seeded.check() }
    let unseeded = TakeoverCheck(watch: BlindWatch(), pointer: { pointer })
    try unseeded.check()
}

@Test func theTakeoverCheckSeesTheWatchTheDriftAndOnePostedEventNotYetApplied() throws {
    final class Flag: UserInputWatch, @unchecked Sendable {
        var on = false
        var tookOver: Bool { on }
        func stop() {}
    }
    let flag = Flag()
    var pointer = CGPoint(x: 10, y: 10)
    let check = TakeoverCheck(watch: flag, pointer: { pointer })
    try check.check()
    check.posted(CGPoint(x: 10, y: 10))
    try check.check()
    check.posted(CGPoint(x: 40, y: 40))
    try check.check()
    pointer = CGPoint(x: 40, y: 42)
    try check.check()
    pointer = CGPoint(x: 100, y: 100)
    #expect(throws: ComputerRefusal.self) { try check.check() }
    pointer = CGPoint(x: 40, y: 40)
    flag.on = true
    #expect(throws: ComputerRefusal.self) { try check.check() }
}

@Test func aPointerTheSystemStoppedAtTheScreenEdgeIsNotTheUsersHand() async throws {
    let real = Real()
    let screen = CGRect(x: 0, y: 0, width: 300, height: 400)
    real.rig.host.screen = screen
    let reply = try await real.rig.input.click(Rig.request("click", ["x": .number(700), "y": .number(500), "delivery_mode": .string("foreground")]))
    #expect(!isError(reply) && code(reply) == nil, "\(reply)")
    let posted = real.rig.host.posted.filter { $0.type != .keyDown && $0.type != .keyUp && $0.type != .flagsChanged }
    #expect(posted.contains { $0.type == .leftMouseDown } && posted.allSatisfy { screen.contains($0.location) }, "every event lands on a display")
}

@Test func theTakeoverCheckAllowsAFastPathsStepLengthBeforeCallingAnOffsetTheUsers() throws {
    var pointer = CGPoint(x: 100, y: 100)
    let check = TakeoverCheck(watch: BlindWatch(), pointer: { pointer })
    check.posted(CGPoint(x: 100, y: 100))
    check.posted(CGPoint(x: 160, y: 100))
    pointer = CGPoint(x: 100, y: 140)
    try check.check()
    pointer = CGPoint(x: 100, y: 300)
    #expect(throws: ComputerRefusal.self) { try check.check() }
}

@Test func rapidWatchStartsAndStopsLeaveNoThreadBehind() async throws {
    func live() -> Int { EventTapWatch.liveThreads.withLock { $0 } }
    let before = live()
    for _ in 0..<200 {
        let made = EventTapWatch(tap: { _, _ in CFMachPortCreate(nil, { _, _, _, _ in }, nil, nil) })
        let watch = try #require(made)
        watch.stop()
        watch.stop()
    }
    let deadline = ContinuousClock.now + .seconds(5)
    while live() > before, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
    #expect(live() <= before, "every watch thread returned")
    #expect(EventTapWatch(tap: { _, _ in nil }) == nil)
}

@Test func typingChecksTheFrontAtEveryWordAndEveryEightCharacters() async throws {
    for (text, expected) in [("aaaaaaaaaaaaaaaaaaaa", 3), ("ab ab ab", 3), ("hello world", 2), ("a\nb", 2)] {
        let real = Real()
        _ = try await real.type(text)
        #expect(real.rig.host.frontChecks == expected, "\(text)")
    }
}

@Test func typingThatLosesTheFrontMidwayReportsHowMuchWentOutAndIsNotSafeToRetype() async throws {
    let real = Real()
    let host = real.rig.host
    host.losesFrontAfterKeyDowns = 3
    let input = NativeComputerInput(sink: real.rig.sink, windows: real.rig.windows, priming: real.rig.priming, focusGuard: real.rig.guarding, cursor: real.rig.cursor, real: host,
                                    realPointer: { true }, layouts: FixedLayouts(), takeover: real.rig.monitor, pause: { _ in })
    let reply = try await input.typeText(Rig.request("type_text", ["text": .string(String(repeating: "a", count: 20)), "delivery_mode": .string("foreground")]))
    #expect(reason(reply) == "activation_lost" && reply["structuredContent"]?["delivered_chars"] == .number(8) && reply["structuredContent"]?["requested_chars"] == .number(20))
    let line = ActionReport(reply).line("type \"aaaa\"")
    #expect(line.hasPrefix("Failed: type") && line.contains("Partially typed 8 of 20 characters before the app lost the front") && line.contains("delivered_chars=8") && line.contains("retry=unsafe"), "\(line)")
    #expect(!line.contains("NOT performed"))
}

@Test func aTakeoverAfterSomeTypingIsAPartialFailureAndOneBeforeAnyIsStillNotPerformed() {
    let partial = ActionReport(ComputerRefusal.userTookOver(["delivered_chars": .int(4), "requested_chars": .int(10)]).reply)
    let line = partial.line("type \"hello\"")
    #expect(partial.outcome == .failed && line.contains("Partially typed 4 of 10 characters before the user took over") && line.contains("retry=unsafe") && line.contains("look first"), "\(line)")
    let none = ActionReport(ComputerRefusal.userTookOver(["delivered_chars": .int(0), "requested_chars": .int(10)]).reply)
    #expect(none.outcome == .refused && none.line("type").hasPrefix("NOT performed"))
    #expect(ActionReport(ComputerRefusal.userTookOver().reply).outcome == .refused, "a click or drag carries no count")
}

private struct BlindMonitor: UserInputMonitor {
    func start() -> any UserInputWatch { BlindWatch() }
}

private final class LockedCount: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func bump() -> Int { lock.withLock { value += 1; return value } }
}

@Test func theUserTookOverRefusalSaysNothingWasCompletedAndNamesItsReason() {
    let refusal = ComputerRefusal.userTookOver(["delivered_chars": .int(4)])
    #expect(refusal.tookOver && refusal.reply["structuredContent"]?["delivered_chars"] == .number(4) && refusal.reply["structuredContent"]?["effect"]?.string == "refused")
    #expect(!ComputerRefusal("invalid_argument", "x").tookOver)
}

@Test func aBackgroundActionMovesTheCursorForAtMostTheBudgetAndNamesItsWindow() async throws {
    var rig = Rig()
    let motion = RecordingMotion()
    rig.motion = motion
    let input = rig.input
    for point in [(100.0, 100.0), (700.0, 500.0)] {
        _ = try await input.click(Rig.request("click", ["x": .number(point.0), "y": .number(point.1), "capture_id": .string("c1")]))
    }
    let played = motion.played
    #expect(played.count == 2 && played.allSatisfy { $0.window == window })
    #expect(played[1].arrival == MotionPlan.backgroundBudget, "a long trip is squeezed to the budget")
    #expect(played[1].end == CGPoint(x: 450, y: 450) && played.allSatisfy { $0.arrival <= MotionPlan.backgroundBudget })
}

@Test func aRealPointerMovePlaysNoAgentCursorPathAndShowsTheChipAsRealInput() async throws {
    var rig = Rig()
    rig.realPointer = true
    let motion = RecordingMotion()
    rig.motion = motion
    let input = rig.input
    _ = try await input.click(Rig.request("click", ["x": .number(100), "y": .number(100), "capture_id": .string("c1"), "delivery_mode": .string("foreground")]))
    _ = try await input.click(Rig.request("click", ["x": .number(700), "y": .number(500), "capture_id": .string("c1"), "delivery_mode": .string("foreground")]))
    #expect(motion.played.isEmpty, "the user's own pointer is the one on screen, so no second cursor travels the same path")
    #expect(rig.cursor.activities == ["begin realInput", "end realInput", "begin realInput", "end realInput"])
    #expect(rig.host.location == CGPoint(x: 450, y: 450) && !rig.host.posted.isEmpty)
}

@Test func aBackgroundActAfterARealOneGlidesFromWhereTheAgentCursorLastWasNotFromTheUsersPointer() async throws {
    var rig = Rig()
    rig.realPointer = true
    let motion = RecordingMotion()
    rig.motion = motion
    let input = rig.input
    _ = try await input.click(Rig.request("click", ["x": .number(100), "y": .number(100), "capture_id": .string("c1"), "delivery_mode": .string("foreground")]))
    rig.host.setLocation(CGPoint(x: 5, y: 5))
    _ = try await input.click(Rig.request("click", ["x": .number(700), "y": .number(500), "capture_id": .string("c1")]))
    let played = try #require(motion.played.first)
    #expect(played.end == CGPoint(x: 450, y: 450) && played.start == CGPoint(x: 150, y: 250), "it starts at the real click's target, not at the pointer's spot (5,5)")
}

@Test func typingShowsTheTypingChipFromTheFirstKeyToTheLastAndAlwaysTakesItDown() async throws {
    let rig = Rig()
    _ = try await rig.input.typeText(Rig.request("type_text", ["text": .string("hi")]))
    #expect(rig.cursor.activities == ["begin typing", "end typing"])
    var losing = Rig()
    losing.realPointer = true
    losing.host.losesFront = true
    let reply = try await losing.input.typeText(Rig.request("type_text", ["text": .string("hi"), "delivery_mode": .string("foreground")]))
    #expect(isError(reply))
    let log = losing.cursor.activities
    #expect(log.filter { $0.hasPrefix("begin") }.count == log.filter { $0.hasPrefix("end") }.count && log.last?.hasPrefix("end") == true)
}

// MARK: Takeover false triggers

private final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var instant = ContinuousClock.now
    var now: ContinuousClock.Instant { lock.withLock { instant } }
    func advance(_ duration: Duration) { lock.withLock { instant += duration } }
}

@Test func aPointerThatTrailsSeveralPostsBehindIsNotTheUsersHandWhileTheSystemCatchesUp() throws {
    let clock = TestClock()
    var pointer = CGPoint(x: 100, y: 100)
    let check = TakeoverCheck(watch: BlindWatch(), pointer: { pointer }, clock: { clock.now })
    try check.check()
    for step in 1...4 {
        check.posted(CGPoint(x: 100 + 30 * step, y: 100))
        clock.advance(.milliseconds(20))
        try check.check()
    }
    #expect(pointer == CGPoint(x: 100, y: 100), "the system has applied none of the four posts yet")
    pointer = CGPoint(x: 160, y: 100)
    try check.check()
}

@Test func aPointerThatNeverFollowsThePostsIsCalledTheUsersOnceTheLagHasPassed() throws {
    let clock = TestClock()
    let pointer = CGPoint(x: 100, y: 100)
    let check = TakeoverCheck(watch: BlindWatch(), pointer: { pointer }, clock: { clock.now })
    try check.check()
    check.posted(CGPoint(x: 130, y: 100))
    check.posted(CGPoint(x: 160, y: 100))
    clock.advance(TakeoverCheck.lag + .milliseconds(50))
    check.posted(CGPoint(x: 190, y: 100))
    check.posted(CGPoint(x: 220, y: 100))
    #expect(throws: ComputerRefusal.self) { try check.check() }
}

@Test func theSpotAPointerStartedFromStopsCountingOnceItHasLeftItBehind() throws {
    let clock = TestClock()
    var pointer = CGPoint(x: 100, y: 100)
    let check = TakeoverCheck(watch: BlindWatch(), pointer: { pointer }, clock: { clock.now })
    try check.check()
    check.posted(CGPoint(x: 140, y: 100))
    check.posted(CGPoint(x: 180, y: 100))
    clock.advance(.milliseconds(400))
    pointer = CGPoint(x: 180, y: 100)
    check.posted(CGPoint(x: 180, y: 100))
    pointer = CGPoint(x: 100, y: 100)
    #expect(throws: ComputerRefusal.self) { try check.check() }
}

@Test func noPostsMeansNoPointerComparison() throws {
    var pointer = CGPoint(x: 0, y: 0)
    let check = TakeoverCheck(watch: BlindWatch(), pointer: { pointer })
    try check.check()
    pointer = CGPoint(x: 500, y: 500)
    try check.check()
}

@Test func mouseNoiseSpreadOverALongActionNeverAddsUpToAHandButABurstDoes() {
    var travel = HandTravel()
    var tripped = false
    for second in 0..<20 { tripped = tripped || travel.add(1, at: Double(second)) }
    #expect(!tripped, "one count a second for twenty seconds")
    #expect(!travel.add(1, at: 30) && !travel.add(1.2, at: 30.05) && travel.add(1, at: 30.1), "three points inside a burst")
}

@Test func onlyAMoveWithNoSourceProcessIsAHandAndEveryOtherEventKindIsOne() {
    #expect(HandTravel.isHand(moving: true, sourcePID: 0))
    #expect(!HandTravel.isHand(moving: true, sourcePID: 612), "another process posted it; the pointer's place is judged by the drift check")
    #expect(HandTravel.isHand(moving: false, sourcePID: 612), "a key or button from anyone but Rick is someone else on the input")
}

// MARK: Session-long takeover

private let foregroundClick: [String: JSONValue] = ["x": .number(200), "y": .number(100), "capture_id": .string("c1"), "delivery_mode": .string("foreground")]

@Test func aPointerTheUserMovedBetweenTwoGesturesStopsTheNextBeforeAnyEventOrFrontRequest() async throws {
    var rig = Rig()
    rig.realPointer = true
    let input = rig.input
    let first = try await input.click(Rig.request("click", foregroundClick))
    #expect(!isError(first))
    let (posted, forwarded) = (rig.host.posted.count, rig.host.forwarded.count)
    rig.host.setLocation(CGPoint(x: 5, y: 5))
    let second = try await input.click(Rig.request("click", foregroundClick))
    #expect(code(second) == "user_took_over")
    #expect(rig.host.posted.count == posted && rig.host.forwarded.count == forwarded, "no event goes out and the app is not brought forward against a hand that is already on the mouse")
    let third = try await input.click(Rig.request("click", foregroundClick))
    #expect(!isError(third), "once the takeover is handled the session starts again from wherever the pointer is")
    #expect(rig.monitor.counts.started == 2 && rig.monitor.counts.stopped == 1)
}

@Test func aKeyTheEventTapSawBetweenTwoGesturesStopsTheNextOneToo() async throws {
    var rig = Rig()
    rig.realPointer = true
    let input = rig.input
    _ = try await input.click(Rig.request("click", foregroundClick))
    let posted = rig.host.posted.count
    rig.monitor.trips = { true }
    let typed = try await input.typeText(Rig.request("type_text", ["text": .string("hi"), "delivery_mode": .string("foreground")]))
    #expect(code(typed) == "user_took_over" && rig.host.posted.count == posted)
}

@Test func aBackgroundOnlyActBetweenTwoRealOnesResetsTheSessionSoTheUsersHandsInBetweenAreIgnored() async throws {
    var rig = Rig()
    rig.realPointer = true
    let input = rig.input
    _ = try await input.click(Rig.request("click", foregroundClick))
    await input.backgroundActDone()
    #expect(rig.monitor.counts.started == 1 && rig.monitor.counts.stopped == 1)
    let monitor = rig.monitor
    monitor.trips = { monitor.counts.started == 1 }
    rig.host.setLocation(CGPoint(x: 5, y: 5))
    let next = try await input.click(Rig.request("click", foregroundClick))
    #expect(!isError(next) && code(next) == nil, "activity during the background step is not held against the next real act: \(next)")
}

@Test func keysTypedWhileRicksOwnWindowHoldsTheKeyboardAreNotATakeoverButOtherKeysAre() throws {
    func tookOver(rickHasKeyboard: Bool) throws -> Bool {
        let made = EventTapWatch(tap: { _, _ in CFMachPortCreate(nil, { _, _, _, _ in }, nil, nil) }, rickHasKeyboard: { rickHasKeyboard })
        let watch = try #require(made)
        defer { watch.stop() }
        let key = try #require(CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true))
        key.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        watch.see(.keyDown, key)
        return watch.tookOver
    }
    #expect(try !tookOver(rickHasKeyboard: true))
    #expect(try tookOver(rickHasKeyboard: false))
}

@Test func theSessionWatchStartsOnceServesEveryGestureAndEndsOnResetOnly() throws {
    let monitor = FakeMonitor()
    let session = TakeoverSession(monitor: monitor)
    var pointer = CGPoint(x: 10, y: 10)
    for _ in 0..<3 {
        let check = session.check(pointer: { pointer })
        try check.check()
        check.posted(CGPoint(x: 10, y: 10))
        check.stop()
        session.left(at: check.resting)
    }
    #expect(monitor.counts.started == 1 && monitor.counts.stopped == 0)
    pointer = CGPoint(x: 400, y: 400)
    #expect(throws: ComputerRefusal.self) { try session.check(pointer: { pointer }).check() }
    session.reset()
    #expect(monitor.counts.stopped == 1)
    try session.check(pointer: { pointer }).check()
    #expect(monitor.counts.started == 2, "after a reset the pointer is accepted where it is")
}

@Test func aClickOnRicksOwnWindowSinceTheLastGestureStartsTheWatchAndThePlaceOver() throws {
    let monitor = FakeMonitor()
    let clicked = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)
    let session = TakeoverSession(monitor: monitor, ownClick: { clicked.withLock { $0 } })
    var pointer = CGPoint(x: 10, y: 10)
    let first = session.check(pointer: { pointer })
    try first.check()
    first.posted(CGPoint(x: 10, y: 10))
    session.left(at: first.resting)
    pointer = CGPoint(x: 400, y: 400)
    clicked.withLock { $0 = .now }
    monitor.trips = { monitor.counts.started == 1 }
    try session.check(pointer: { pointer }).check()
    #expect(monitor.counts.started == 2 && monitor.counts.stopped == 1, "the approval card was the user answering Rick, so neither the hand's travel nor the latch carries over")
}

@Test func aClickOnRicksOwnWindowBeforeTheLastGestureChangesNothing() throws {
    let monitor = FakeMonitor()
    let session = TakeoverSession(monitor: monitor, ownClick: { .now - .seconds(5) })
    var pointer = CGPoint(x: 10, y: 10)
    let first = session.check(pointer: { pointer })
    first.posted(CGPoint(x: 10, y: 10))
    session.left(at: first.resting)
    pointer = CGPoint(x: 400, y: 400)
    #expect(throws: ComputerRefusal.self) { try session.check(pointer: { pointer }).check() }
    #expect(monitor.counts.started == 1 && monitor.counts.stopped == 0)
}

@Test func theEventTapIgnoresTheMouseWhileTheUserIsAnsweringRicksOwnWindowButNotAfter() throws {
    func tookOver(rickHasPointer: Bool) throws -> Bool {
        let made = EventTapWatch(tap: { _, _ in CFMachPortCreate(nil, { _, _, _, _ in }, nil, nil) }, rickHasPointer: { rickHasPointer })
        let watch = try #require(made)
        defer { watch.stop() }
        let click = try #require(CGEvent(mouseEventSource: nil, mouseType: .leftMouseDown, mouseCursorPosition: .zero, mouseButton: .left))
        click.setIntegerValueField(.eventSourceUnixProcessID, value: 0)
        watch.see(.leftMouseDown, click)
        return watch.tookOver
    }
    #expect(try !tookOver(rickHasPointer: true))
    #expect(try tookOver(rickHasPointer: false))
}

// MARK: Typing by paste

private let pasteboard: [[String: Data]] = [["public.utf8-plain-text": Data("mine".utf8), "public.html": Data("<b>mine</b>".utf8)], ["public.png": Data([1, 2, 3])]]

private func pasting(_ rig: Rig, whenPasted: @escaping @Sendable () -> Void = {}) -> NativeComputerInput {
    let host = rig.host
    return NativeComputerInput(sink: rig.sink, windows: rig.windows, priming: rig.priming, focusGuard: rig.guarding, cursor: rig.cursor, real: host, realPointer: { true }, layouts: FixedLayouts(),
                               takeover: rig.monitor, pasteboard: rig.pasteboard, pause: { _ in if host.posted.contains(where: { $0.type == .keyDown && $0.keyCode == 9 }) { whenPasted() } })
}

@Test func aLongForegroundTextIsPastedThroughTheClipboardWhichIsGivenBackWholeAfterwards() async throws {
    let rig = Rig()
    _ = rig.clipboard.write(pasteboard)
    let text = String(repeating: "x", count: NativeComputerInput.pasteThreshold + 20)
    let onBoard = OSAllocatedUnfairLock(initialState: [Data]())
    let clipboard = rig.clipboard, host = rig.host
    let input = pasting(rig) { onBoard.withLock { if $0.isEmpty { $0.append(clipboard.items.first?["public.utf8-plain-text"] ?? Data()) } } }
    let reply = try await input.typeText(Rig.request("type_text", ["text": .string(text), "delivery_mode": .string("foreground")]))
    #expect(!isError(reply) && reply["structuredContent"]?["pasted"] == .bool(true) && reply["structuredContent"]?["delivered_chars"] == .number(Double(text.count)))
    let keys = host.posted.filter { $0.type == .keyDown }
    #expect(keys.map(\.keyCode) == [9] && keys[0].flags & CGEventFlags.maskCommand.rawValue != 0, "one Command-V and no typing")
    #expect(onBoard.withLock { $0 } == [Data(text.utf8)], "the text was on the pasteboard when the paste went out")
    await rig.pasteboard.idle()
    #expect(clipboard.items == pasteboard, "every type of every item the user had copied is back")
}

@Test func theTextOnThePasteboardIsMarkedTransientAndConcealed() async throws {
    let rig = Rig()
    _ = rig.clipboard.write(pasteboard)
    let marks = OSAllocatedUnfairLock(initialState: [String: Data]())
    let clipboard = rig.clipboard
    let input = pasting(rig) { marks.withLock { if $0.isEmpty { $0 = clipboard.items.first ?? [:] } } }
    _ = try await input.typeText(Rig.request("type_text", ["text": .string(String(repeating: "x", count: NativeComputerInput.pasteThreshold + 1)), "delivery_mode": .string("foreground")]))
    let seen = marks.withLock { $0 }
    #expect(seen["org.nspasteboard.TransientType"] == Data() && seen["org.nspasteboard.ConcealedType"] == Data() && seen.keys.contains("public.utf8-plain-text"), "\(seen.keys)")
    await rig.pasteboard.idle()
    #expect(clipboard.items == pasteboard, "the markers are not written back over the user's own items")
}

@Test func aPasteboardThatCannotBeReadBackWholeIsNeverBorrowedAndTheTextIsTypedInstead() async throws {
    let rig = Rig()
    _ = rig.clipboard.write(pasteboard)
    rig.clipboard.unreadable = true
    let writes = rig.clipboard.writes
    let text = String(repeating: "x", count: NativeComputerInput.pasteThreshold + 20)
    let reply = try await pasting(rig).typeText(Rig.request("type_text", ["text": .string(text), "delivery_mode": .string("foreground")]))
    #expect(!isError(reply) && reply["structuredContent"]?["pasted"] == nil && reply["structuredContent"]?["delivered_chars"] == .number(Double(text.count)))
    #expect(rig.host.posted.filter { $0.type == .keyDown }.count == text.count && rig.clipboard.writes == writes, "typed by keys, and the pasteboard untouched")
}

@Test func aShortTextAndAnyTextForATerminalAreTypedAsKeysAndTouchTheClipboardNever() async throws {
    let rig = Rig()
    _ = rig.clipboard.write(pasteboard)
    let writes = rig.clipboard.writes
    let input = pasting(rig)
    let short = String(repeating: "x", count: NativeComputerInput.pasteThreshold - 1)
    _ = try await input.typeText(Rig.request("type_text", ["text": .string(short), "delivery_mode": .string("foreground")]))
    #expect(rig.host.posted.filter { $0.type == .keyDown }.count == short.count)
    let long = String(repeating: "y", count: NativeComputerInput.pasteThreshold + 5)
    let terminal = try await input.typeText(Rig.request("type_text", ["text": .string(long), "delivery_mode": .string("foreground"), "keys_only": .bool(true)]))
    #expect(!isError(terminal) && terminal["structuredContent"]?["pasted"] == nil)
    #expect(rig.host.posted.filter { $0.type == .keyDown }.count == short.count + long.count && rig.clipboard.writes == writes)
}

@Test func aClipboardSomethingElseChangedDuringThePasteIsNotOverwrittenByTheRestore() async throws {
    let rig = Rig()
    _ = rig.clipboard.write(pasteboard)
    let newer: [[String: Data]] = [["public.utf8-plain-text": Data("newer".utf8)]]
    let clipboard = rig.clipboard
    let input = pasting(rig) { if clipboard.items != newer { _ = clipboard.write(newer) } }
    _ = try await input.typeText(Rig.request("type_text", ["text": .string(String(repeating: "z", count: 60)), "delivery_mode": .string("foreground")]))
    await rig.pasteboard.idle()
    #expect(clipboard.items == newer, "a copy made meanwhile is the user's, so the old contents are not put back over it")
}

// MARK: Aiming at an element

private func elementRequest(_ tool: String, _ element: FakeComputerElement, snapshotFrame: CGRect?, _ extra: [String: JSONValue] = [:]) -> ComputerInputRequest {
    let snapshot = ElementSnapshot(id: 1, pid: pid, windowID: window, elements: [element], frames: [snapshotFrame])
    return ComputerInputRequest(tool: tool, arguments: ComputerArguments(["delivery_mode": .string("foreground")].merging(extra) { $1 }), session: "s",
                                target: ComputerInputTarget(pid: pid, windowID: window, resolved: ResolvedElement(snapshot: snapshot, row: 0), capture: nil))
}

@Test func aTokenClickAimsAtTheElementsFrameReadAgainAndIsRefusedWhenItCannotBeRead() async throws {
    var rig = Rig()
    rig.realPointer = true
    let moved = FakeComputerElement("AXButton", "Go", frame: CGRect(x: 300, y: 300, width: 40, height: 20))
    _ = try await rig.input.click(elementRequest("click", moved, snapshotFrame: CGRect(x: 150, y: 250, width: 20, height: 20)))
    #expect(rig.host.posted.first { $0.type == .leftMouseDown }?.location == CGPoint(x: 320, y: 310), "the live frame wins over the one saved at look time")
    var again = Rig()
    again.realPointer = true
    let unreadable = FakeComputerElement("AXButton", "Go", frame: nil)
    let refused = try await again.input.click(elementRequest("click", unreadable, snapshotFrame: CGRect(x: 150, y: 250, width: 20, height: 20)))
    #expect(code(refused) == "element_bounds_unavailable" && again.host.posted.isEmpty, "the frame saved at look time is stale, so it is never aimed at")
}

@Test func anElementOutsideTheWindowIsScrolledIntoViewOrRefusedCleanly() async throws {
    var rig = Rig()
    rig.realPointer = true
    let away = FakeComputerElement("AXButton", "Far", actions: ["AXScrollToVisible"], frame: CGRect(x: 1_000, y: 1_000, width: 40, height: 20))
    away.onPerform { _ in away.edit { $0.frame = CGRect(x: 200, y: 300, width: 40, height: 20) } }
    let reply = try await rig.input.click(elementRequest("click", away, snapshotFrame: nil))
    #expect(!isError(reply) && away.performed == ["AXScrollToVisible"])
    #expect(rig.host.posted.first { $0.type == .leftMouseDown }?.location == CGPoint(x: 220, y: 310))

    var stuck = Rig()
    stuck.realPointer = true
    let fixed = FakeComputerElement("AXButton", "Far", frame: CGRect(x: 1_000, y: 1_000, width: 40, height: 20))
    let refused = try await stuck.input.click(elementRequest("click", fixed, snapshotFrame: nil))
    #expect(code(refused) == "element_not_visible" && stuck.host.posted.isEmpty && stuck.host.forwarded.isEmpty)
}

@Test func aBackgroundCommandChordPressesTheMenuItemItStandsForAndSendsNoKeys() async throws {
    var rig = Rig()
    let menus = RecordingMenus(pressing: true)
    rig.menus = menus
    let reply = try await rig.input.pressKey(Rig.request("press_key", ["key": .string("t"), "modifiers": .array([.string("cmd"), .string("shift")])]))
    #expect(!isError(reply) && reply["structuredContent"]?["route"]?.string == "ax_menu_item")
    #expect(menus.asked == [MenuKeyEquivalent(key: "t", modifiers: ["cmd", "shift"])!])
    #expect(rig.sink.posted.isEmpty)
}

@Test func aChordWithNoMenuItemFallsBackToKeysAndPlainKeysNeverAskTheMenu() async throws {
    var rig = Rig()
    let menus = RecordingMenus(pressing: false)
    rig.menus = menus
    _ = try await rig.input.hotkey(Rig.request("hotkey", ["keys": .array([.string("cmd"), .string("k")])]))
    #expect(menus.asked.count == 1 && rig.sink.posted.map(\.type) == [.keyDown, .keyUp] && rig.sink.posted.allSatisfy { !$0.authenticated })
    _ = try await rig.input.pressKey(Rig.request("press_key", ["key": .string("return")]))
    #expect(menus.asked.count == 1 && rig.sink.posted.suffix(2).allSatisfy { $0.authenticated })
}
