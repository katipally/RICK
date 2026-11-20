import AppKit
import ApplicationServices
@preconcurrency import CoreGraphics
import Foundation
import os
import RChat

/// Stamped on `eventSourceUserData` of every event Rick posts to the HID tap, so the watch can tell them from the user's own.
public enum RickInputTag {
    public static let value: Int64 = 0x5249_434B_0001

    /// True for an event Rick posted itself, by its tag or, where a layer dropped the tag, by the pid that made it.
    public static func isOwn(_ event: CGEvent?) -> Bool {
        guard let event else { return false }
        return event.getIntegerValueField(.eventSourceUserData) == value || event.getIntegerValueField(.eventSourceUnixProcessID) == Int64(getpid())
    }
}

/// Sees the user's own keyboard and mouse while Rick drives them. One watch lives for one real action.
protocol UserInputWatch: Sendable {
    /// Whether the user touched a key, a button, the wheel or moved the mouse since the watch began. Latches.
    var tookOver: Bool { get }
    func stop()
}

protocol UserInputMonitor: Sendable {
    /// Begins watching. Rick's own events, which carry `RickInputTag.value`, never count.
    func start() -> any UserInputWatch
}

extension ComputerRefusal {
    static func userTookOver(_ extra: [String: JSONValue] = [:]) -> ComputerRefusal {
        ComputerRefusal("user_took_over", "The user used the keyboard or mouse, so Rick stopped at once and released every key and button it held. The action was not completed. Read the window with get_window_state before repeating anything, and never resend the interrupted input.",
                        extra.merging(["reason": .string("user_took_over")]) { $1 })
    }

    var tookOver: Bool { reply["structuredContent"]?["reason"]?.string == "user_took_over" }
}

/// What one real action asks before each event it posts: has the user taken over? Also remembers where Rick put the pointer, because a mouse
/// the user nudges moves it away from there even when no event tap is allowed to see the input.
final class TakeoverCheck {
    /// Points the pointer may sit from where Rick left it before it counts as the user's, plus the longest step among the places it may still be. Looser than a jitter:
    /// the system applies a post a moment late, and the faster the path the further behind it can be.
    static let driftTolerance: CGFloat = 6
    /// How long a posted point stays a place the pointer may still be. A busy system, or an app just brought forward, applies posts later than a quiet one, so the pointer
    /// can trail several steps behind the path; the spot it started from counts too, until the same time has passed.
    static let lag = Duration.milliseconds(300)

    private let watch: any UserInputWatch
    private let pointer: () -> CGPoint
    private let clock: () -> ContinuousClock.Instant
    private var anchor: CGPoint?
    private var placed: [(point: CGPoint, at: ContinuousClock.Instant)] = []
    /// The last point Rick posted, which the next gesture of the session starts its watch from.
    private(set) var lastPosted: CGPoint?
    /// Where the pointer is left: the last point posted, else the place it was found.
    var resting: CGPoint? { lastPosted ?? anchor }

    /// `start` is where the pointer was before the watch began, so a nudge between then and the first check still counts. Without it the first check takes the pointer's place as it finds it.
    init(watch: any UserInputWatch, pointer: @escaping () -> CGPoint, startingAt start: CGPoint? = nil, clock: @escaping () -> ContinuousClock.Instant = { .now }) {
        self.watch = watch; self.pointer = pointer; self.clock = clock
        if let start { anchor = start; placed = [(start, clock())] }
    }

    func posted(_ point: CGPoint) {
        let now = clock()
        if placed.isEmpty, let anchor { placed.append((anchor, now)) }
        placed.append((point, now))
        lastPosted = point
        keepRecent(now)
    }

    /// Throws the refusal for a user who took over. The pointer is compared with every point posted within `lag` and the last two, so events the system has not
    /// applied yet are not a nudge. Before anything is posted only the watch is asked, unless the pointer's start was given: it counts as a post then.
    func check() throws {
        if watch.tookOver { throw ComputerRefusal.userTookOver() }
        let here = pointer()
        if anchor == nil { anchor = here }
        guard !placed.isEmpty else { return }
        keepRecent(clock())
        let stride = zip(placed, placed.dropFirst()).map { hypot($1.point.x - $0.point.x, $1.point.y - $0.point.y) }.max() ?? 0
        if placed.allSatisfy({ hypot(here.x - $0.point.x, here.y - $0.point.y) > Self.driftTolerance + stride }) { throw ComputerRefusal.userTookOver() }
    }

    func stop() { watch.stop() }

    private func keepRecent(_ now: ContinuousClock.Instant) {
        let tail = placed.count - 2
        placed = placed.enumerated().filter { $0.offset >= tail || now - $0.element.at <= Self.lag }.map(\.element)
    }
}

/// The watch and the anchor of a whole computer session, so a hand that moves the mouse or presses a key between two gestures is seen by the next one. The tap
/// starts with the first real gesture and runs until `reset`, which is when the session ends or a takeover has been dealt with.
final class TakeoverSession: Sendable {
    private struct State {
        var watch: (any UserInputWatch)?
        var anchor: CGPoint?
        /// The last time a gesture asked or left a place.
        var touched = ContinuousClock.Instant.now
    }

    /// Keeps the one tap alive when a gesture's check stops its watch.
    private struct SharedWatch: UserInputWatch {
        let base: any UserInputWatch
        var tookOver: Bool { base.tookOver }
        func stop() {}
    }

    private let monitor: any UserInputMonitor
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let ownClick: @Sendable () -> ContinuousClock.Instant?
    private let clock: @Sendable () -> ContinuousClock.Instant

    init(monitor: any UserInputMonitor, ownClick: @escaping @Sendable () -> ContinuousClock.Instant? = OwnClick.latest, clock: @escaping @Sendable () -> ContinuousClock.Instant = { .now }) {
        self.monitor = monitor; self.ownClick = ownClick; self.clock = clock
    }

    /// The check for one real gesture, anchored where Rick last placed the pointer, so a nudge since then counts from its first event. With no place yet, it is where the
    /// pointer is before the tap starts. A click on Rick's own window since the last gesture, such as Allow on the approval card, was the user answering Rick, so the hand that
    /// travelled there is not held against the gesture: the watch and the place start over.
    func check(pointer: @escaping () -> CGPoint) -> TakeoverCheck {
        let found = pointer()
        let (watch, anchor, stale) = state.withLock { state -> (any UserInputWatch, CGPoint?, (any UserInputWatch)?) in
            let now = clock()
            var stale: (any UserInputWatch)?
            if let click = ownClick(), click > state.touched { stale = state.watch; state = State() }
            state.touched = now
            if state.watch == nil { state.watch = monitor.start() }
            return (state.watch ?? BlindWatch(), state.anchor ?? found, stale)
        }
        stale?.stop()
        return TakeoverCheck(watch: SharedWatch(base: watch), pointer: pointer, startingAt: anchor)
    }

    /// Where the gesture left the pointer, kept for the next one. Nil when it posted no point, which keeps the old place.
    func left(at point: CGPoint?) {
        state.withLock { state in
            state.touched = clock()
            if let point { state.anchor = point }
        }
    }

    /// Ends the watch and forgets the place: the next real gesture starts from wherever the pointer is.
    func reset() {
        let watch = state.withLock { state -> (any UserInputWatch)? in defer { state = State() }; return state.watch }
        watch?.stop()
    }
}

/// Adds up the mouse travel of a hand. Travel counts only within a burst: a pause starts the sum again, so the odd count of sensor noise across a long action
/// never adds up to a hand, while a real move is several counts in a few milliseconds.
struct HandTravel {
    /// Points of travel that count as the user's hand rather than sensor noise.
    static let threshold = 3.0
    static let burst = 0.25

    private var total = 0.0
    private var last: Double?

    /// `at` is the event's time in seconds. True once the burst reaches the threshold.
    mutating func add(_ points: Double, at seconds: Double) -> Bool {
        if let last, seconds - last > Self.burst { total = 0 }
        last = seconds
        total += points
        return total >= Self.threshold
    }

    /// Whether a mouse move is a hand on the hardware. Hardware reports no source process; a move another process posted is software, and where it left the
    /// pointer is what the drift check judges.
    static func isHand(moving: Bool, sourcePID: Int64) -> Bool { !moving || sourcePID == 0 }
}

/// A listen-only session event tap on its own thread, alive from `start` to `stop`, so Rick watches input only while it acts.
/// A tap needs Input Monitoring; without it `start` hands back a watch that sees nothing, and the pointer comparison in `TakeoverCheck` still catches a moved mouse.
struct SystemUserInputMonitor: UserInputMonitor {
    func start() -> any UserInputWatch { EventTapWatch() ?? BlindWatch() }
}

struct BlindWatch: UserInputWatch {
    var tookOver: Bool { false }
    func stop() {}
}

/// Whether a window of Rick's own holds the keyboard, such as the composer a steer is typed in. The tap thread cannot ask AppKit, so the answer is kept up to date from
/// the key-window notifications. `NSApp.isActive` would not do: the notch panel takes keys without activating Rick.
enum OwnKeyWindow {
    private static let held = OSAllocatedUnfairLock(initialState: false)
    private static let tracking: Void = {
        DispatchQueue.main.async { MainActor.assumeIsolated { let key = NSApp?.keyWindow != nil; held.withLock { $0 = key } } }
        for (name, value) in [(NSWindow.didBecomeKeyNotification, true), (NSWindow.didResignKeyNotification, false)] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in held.withLock { $0 = value } }
        }
    }()

    static func isHeld() -> Bool { tracking; return held.withLock { $0 } }
}

/// When the user last pressed a mouse button on a window of Rick's own, such as Allow on the approval card. The tap thread cannot ask AppKit and needs no Input Monitoring
/// for this: a local monitor sees the clicks AppKit delivers to Rick's windows, the notch panel included.
enum OwnClick {
    /// How long after such a click the hand is still Rick's own business: it keeps moving as the card goes away.
    static let settle = Duration.milliseconds(500)
    private static let last = OSAllocatedUnfairLock<ContinuousClock.Instant?>(initialState: nil)
    private static let tracking: Void = {
        DispatchQueue.main.async {
            _ = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { event in
                last.withLock { $0 = .now }
                return event
            }
        }
    }()

    static func latest() -> ContinuousClock.Instant? { tracking; return last.withLock { $0 } }
    static func isSettling() -> Bool { latest().map { .now - $0 <= settle } ?? false }
}

private extension Duration {
    var inSeconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}

/// How long the person's hands have been off the keyboard and mouse, for lifting a hold made by them. Input that answers Rick does not count, or answering it would keep the
/// hold: a click on Rick's own window (Resume, Stop, the pill's label) and keys typed in one.
enum HandIdle {
    private static let buttons: [CGEventType] = [.leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp]
    private static let rest: [CGEventType] = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel, .keyDown, .flagsChanged]

    /// `since` is the system's seconds since the last event of a type, and `ownClickAge` the seconds since the last click on a window of Rick's own. A button event that is that
    /// click, or follows it within `OwnClick.settle`, does not count, and neither does a key while `rickHasKeyboard`. O(event types).
    static func seconds(since: (CGEventType) -> Double, ownClickAge: Double?, rickHasKeyboard: Bool) -> Double {
        let hand = buttons.filter { type in ownClickAge.map { since(type) < $0 - OwnClick.settle.inSeconds } ?? true } + rest.filter { !(rickHasKeyboard && $0 == .keyDown) }
        return hand.map(since).min() ?? .infinity
    }

    /// The system's own clock, with `OwnClick` and `OwnKeyWindow` as they are now.
    static var current: Double {
        let age = OwnClick.latest().map { (ContinuousClock.now - $0).inSeconds }
        return seconds(since: { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }, ownClickAge: age, rickHasKeyboard: OwnKeyWindow.isHeld())
    }
}

/// Makes the tap for a callback and its context, or nil when the system will not.
typealias EventTapFactory = @Sendable (_ callback: @escaping CGEventTapCallBack, _ context: UnsafeMutableRawPointer) -> CFMachPort?

final class EventTapWatch: UserInputWatch, @unchecked Sendable {
    /// Watch threads that have started and not yet returned.
    static let liveThreads = OSAllocatedUnfairLock(initialState: 0)

    static let systemTap: EventTapFactory = { callback, context in
        let mask = EventTapWatch.types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        return CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly, eventsOfInterest: mask, callback: callback, userInfo: context)
    }

    private static let types: [CGEventType] = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown, .scrollWheel]

    private let lock = NSLock()
    private let rickHasKeyboard: @Sendable () -> Bool
    private let rickHasPointer: @Sendable () -> Bool
    private var travel = HandTravel()
    private var hasTakenOver = false
    private var port: CFMachPort?
    private var loop: CFRunLoop?

    var tookOver: Bool { lock.withLock { hasTakenOver } }

    /// Nil without Input Monitoring.
    convenience init?() {
        guard CGPreflightListenEventAccess() else { return nil }
        self.init(tap: Self.systemTap, rickHasKeyboard: OwnKeyWindow.isHeld, rickHasPointer: OwnClick.isSettling)
    }

    /// Nil when `tap` makes nothing. Blocks for the thread to report, a millisecond or two. Keys typed while `rickHasKeyboard`, and mouse input while `rickHasPointer`, are for Rick, not a hand on the app it drives.
    init?(tap: @escaping EventTapFactory, rickHasKeyboard: @escaping @Sendable () -> Bool = { false }, rickHasPointer: @escaping @Sendable () -> Bool = { false }) {
        self.rickHasKeyboard = rickHasKeyboard; self.rickHasPointer = rickHasPointer
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in run(ready, tap) }
        thread.name = "rick.user-input-watch"
        thread.start()
        ready.wait()
        guard lock.withLock({ port != nil }) else { return nil }
    }

    /// Safe at any moment after `init`, even before the thread has entered its run loop, and safe to repeat.
    func stop() {
        let (port, loop) = lock.withLock { (self.port, self.loop) }
        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        // A block queued on the loop runs on its first pass, so it ends the run even when the stop comes before the loop started, where CFRunLoopStop does nothing.
        if let loop {
            CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { CFRunLoopStop(loop) }
            CFRunLoopWakeUp(loop)
        }
    }

    private func run(_ ready: DispatchSemaphore, _ makeTap: EventTapFactory) {
        Self.liveThreads.withLock { $0 += 1 }
        defer { Self.liveThreads.withLock { $0 -= 1 } }
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            if let refcon { Unmanaged<EventTapWatch>.fromOpaque(refcon).takeUnretainedValue().see(type, event) }
            return Unmanaged.passUnretained(event)
        }
        guard let port = makeTap(callback, Unmanaged.passUnretained(self).toOpaque()) else {
            ready.signal()
            return
        }
        let source = CFMachPortCreateRunLoopSource(nil, port, 0)
        let loop = CFRunLoopGetCurrent()
        CFRunLoopAddSource(loop, source, .commonModes)
        lock.withLock { self.port = port; self.loop = loop }
        ready.signal()
        CFRunLoopRun()
        CFRunLoopRemoveSource(loop, source, .commonModes)
        CFMachPortInvalidate(port)
    }

    func see(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let port = lock.withLock({ port }) { CGEvent.tapEnable(tap: port, enable: true) }
            return
        }
        // The pid is a second proof for an event whose user data a layer in between dropped.
        guard event.getIntegerValueField(.eventSourceUserData) != RickInputTag.value,
              event.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid()) else { return }
        guard type == .keyDown ? !rickHasKeyboard() : !rickHasPointer() else { return }
        let moving = type == .mouseMoved || type == .leftMouseDragged || type == .rightMouseDragged || type == .otherMouseDragged
        guard HandTravel.isHand(moving: moving, sourcePID: event.getIntegerValueField(.eventSourceUnixProcessID)) else { return }
        let moved = moving ? hypot(Double(event.getIntegerValueField(.mouseEventDeltaX)), Double(event.getIntegerValueField(.mouseEventDeltaY))) : 0
        let seconds = Double(event.timestamp) / 1e9
        lock.withLock {
            if !moving || travel.add(moved, at: seconds) { hasTakenOver = true }
        }
    }
}
