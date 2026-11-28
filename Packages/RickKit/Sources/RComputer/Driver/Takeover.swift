import AppKit
import Carbon.HIToolbox
@preconcurrency import CoreGraphics
import Foundation
import os
import RChat
import RHome

/// The person's own keyboard and mouse, seen while Rick drives apps, pause every turn that drives one: each turn's hold goes on (`TaskControl`, reason `hand`), the driver call in flight is
/// abandoned and answers that the user took over, and the turn must read the screen again before it acts (`DriverTurnGate`). Resume and Stop are the paused pill's.
/// A listen-only tap runs only from a turn's first act to its end, so nothing listens while Rick is idle. Without Input Monitoring there is no tap, Rick acts as before, and the pill says it cannot pause.
final class Takeover: Sendable {
    static let shared = Takeover()

    /// One turn that drives apps: the hold it stops under, the apps it acted in, and whether it has driven the person's own pointer and keyboard (a foreground act keeps the app in front until the task ends).
    struct Drive: Sendable, Equatable {
        var holder: TaskID
        var pids: Set<pid_t> = []
        var foreground = false
        /// Input made before this reaches main after a hop, and may belong to the turn before.
        var since = ContinuousClock.now
    }

    /// What the tap saw. A key goes to `target`, the frontmost app; a click lands in `owner`'s window; nil when that cannot be told.
    enum Input: Sendable, Equatable {
        case key(target: pid_t?)
        case click(owner: pid_t?)
        case scroll
        case move
    }

    enum Kind: Sendable { case key, click, scroll, move }

    /// A hand that has just clicked Rick's own window (Resume, Allow) is still moving away from it, and that travel is no takeover.
    static let ownSettle = Duration.seconds(1)

    private struct State {
        var drives: [UUID: Drive] = [:]
        var tap: TakeoverTap?
        var generation = 0
        var ownClick: ContinuousClock.Instant?
        /// Turns waiting on the person's answer to an approval card.
        var asking: Set<UUID> = []
        /// The tap would not start although Input Monitoring is allowed; tried again once no turn drives.
        var failed = false
        /// Called when the person's hand moves while the iPhone holds control.
        var remote: (@Sendable () -> Void)?
    }
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let control: TaskControl
    private let host: DriverHost
    private let listens: @Sendable () -> Bool

    init(control: TaskControl = .shared, host: DriverHost = .shared, listens: @escaping @Sendable () -> Bool = { CGPreflightListenEventAccess() }) {
        self.control = control; self.host = host; self.listens = listens
    }

    /// Goes up with every takeover, so a turn can tell the person's hands touched the screen since it last read it.
    var generation: Int { state.withLock { $0.generation } }

    /// The turn `id` acts, in `pid` when known. Starts the tap the first time, and drops it once Input Monitoring is gone, so a revoked grant is seen at the next act.
    /// Returns whether a takeover can pause the turn.
    @MainActor @discardableResult
    func drive(_ id: UUID, holder: TaskID, pid: pid_t?, foreground: Bool) -> Bool {
        let listening = listens()
        let (start, dropped, failed) = state.withLock { state -> (Bool, TakeoverTap?, Bool) in
            var drive = state.drives[id] ?? Drive(holder: holder)
            if let pid { drive.pids.insert(pid) }
            drive.foreground = drive.foreground || foreground
            state.drives[id] = drive
            guard listening else { defer { state.tap = nil }; return (false, state.tap, false) }
            return (state.tap == nil, nil, state.failed)
        }
        dropped?.stop()
        guard listening, !failed else { return false }
        guard start else { return true }
        guard let tap = TakeoverTap(self) else {
            state.withLock { $0.failed = true }
            RickLog.error("The takeover watch could not start although Input Monitoring is allowed, so Rick cannot pause when the person takes over.")
            return false
        }
        state.withLock { $0.tap = tap }
        return true
    }

    /// The turn `id` ended. A hold its takeover left goes with it, or the next turn under the same holder would wait at its first call. The last turn takes the tap down.
    @MainActor func end(_ id: UUID) {
        let (ended, still, tap) = state.withLock { state -> (Drive?, Bool, TakeoverTap?) in
            let ended = state.drives.removeValue(forKey: id)
            let still = state.drives.values.contains { $0.holder == ended?.holder }
            state.asking.remove(id)
            guard state.drives.isEmpty else { return (ended, still, nil) }
            defer { state.tap = nil; state.failed = false }
            return (ended, still, state.tap)
        }
        tap?.stop()
        if let holder = ended?.holder, !still, control.hold(for: holder)?.reason == .hand { control.release(holder) }
    }

    private static let remoteHolder: TaskID = "iphone"
    private let remoteID = UUID()

    /// While the iPhone holds control, the person's own input calls `onHand`, filtered as a takeover is. False without Input Monitoring, when nothing can watch.
    @MainActor @discardableResult
    func watchRemote(_ onHand: @escaping @Sendable () -> Void) -> Bool {
        state.withLock { $0.remote = onHand }
        return drive(remoteID, holder: Self.remoteHolder, pid: nil, foreground: true)
    }

    @MainActor func unwatchRemote() {
        state.withLock { $0.remote = nil }
        end(remoteID)
    }

    /// The iPhone changed the screen, so a turn that read it earlier must read it again before it acts.
    func noteRemoteInput() { state.withLock { $0.generation += 1 } }

    /// Whether some turn has driven the person's own pointer, the only case where mouse travel or a scroll can take over. Read by the tap on every move, so O(turns) under the lock.
    var pointerCounts: Bool { state.withLock { $0.drives.values.contains { $0.foreground } } }

    /// The turn `id` waits on, or got, the person's answer to an approval card. Meanwhile only a key typed into one of its apps takes it over: the hand travels to the card,
    /// or to a notification's buttons, and that is no takeover.
    func asking(_ id: UUID, _ on: Bool) {
        state.withLock { state in
            guard on else { state.asking.remove(id); return }
            state.asking.insert(id)
        }
    }

    /// The tap saw the person's input of `kind` at `point`, in global coordinates from the top left, at `time`. Input Rick's own windows take, such as a click on Resume or Allow,
    /// a steer typed in the composer, or the hand moving or scrolling over the notch panel, answers Rick and is no takeover. O(windows) for a click, move or scroll, O(1) for a key.
    @MainActor func seen(_ kind: Kind, at point: CGPoint, time: ContinuousClock.Instant) {
        let input: Input
        switch kind {
        case .key:
            guard NSApp.keyWindow == nil else { return }
            input = .key(target: NSWorkspace.shared.frontmostApplication?.processIdentifier)
        case .click:
            if Self.ownWindow(at: point) { state.withLock { $0.ownClick = time }; return }
            input = .click(owner: Self.windowOwner(at: point))
        case .scroll:
            guard !Self.ownWindow(at: point) else { return }
            input = .scroll
        case .move:
            guard state.withLock({ $0.ownClick.map { time - $0 > Self.ownSettle } ?? true }), !Self.ownWindow(at: point) else { return }
            input = .move
        }
        pause(for: input, at: time)
    }

    /// Holds every turn `input` made at `time` takes over that is not held yet, then abandons the driver call in flight. The iPhone has no hold (`TaskControl` holds only delegated tasks and
    /// the chat), so its watch ends here instead and `onHand` is told once. O(turns).
    func pause(for input: Input, at time: ContinuousClock.Instant = .now) {
        let (holders, onHand) = state.withLock { state -> (Set<TaskID>, (@Sendable () -> Void)?) in
            let asking = state.asking
            let taken = Set(state.drives.filter { id, drive in
                drive.since <= time && control.hold(for: drive.holder) == nil && (asking.contains(id) ? Self.takesOver(input, asking: drive) : Self.takesOver(input, drive))
            }.map { $0.value.holder })
            if !taken.isEmpty { state.generation += 1 }
            guard taken.contains(Self.remoteHolder) else { return (taken, nil) }
            state.drives = state.drives.filter { $0.value.holder != Self.remoteHolder }
            defer { state.remote = nil }
            return (taken, state.remote)
        }
        guard !holders.isEmpty else { return }
        onHand?()
        for holder in holders { control.pause(holder, .hand) }
        Task { [host] in await host.cancelInFlight() }
    }

    /// Whether `input` is the person taking over `drive`. A background act leaves the person's pointer and focus alone, so there only a key or click aimed at an app the turn drives counts,
    /// or one whose target cannot be told; mouse travel and scrolling are the person's own business. While Rick has driven the person's own pointer and keyboard, any of them counts.
    static func takesOver(_ input: Input, _ drive: Drive) -> Bool {
        switch input {
        case .key(let pid), .click(let pid): drive.foreground || pid.map(drive.pids.contains) ?? true
        case .scroll, .move: drive.foreground
        }
    }

    /// Whether `input` takes over `drive` while it waits on an approval card: only a key typed into one of its apps. A click may be on a notification's Allow, drawn over any window.
    static func takesOver(_ input: Input, asking drive: Drive) -> Bool {
        guard case .key(let pid?) = input else { return false }
        return drive.pids.contains(pid)
    }

    /// Runs one driver call. An acting call cut short by a takeover answers that the user took over, as a verdict the model reads and not an error; one that finished first keeps
    /// its result with a note. A cancellation of the turn itself, such as Stop, still throws.
    func watching(_ tool: String, _ call: @Sendable () async throws -> JSONValue) async throws -> JSONValue {
        guard DriverToolNames.acting.contains(tool) else { return try await call() }
        let before = generation
        do {
            let result = try await call()
            return generation == before ? result : DriverRender.noting(Self.tookOverAfter, in: result)
        } catch is CancellationError where generation != before && !Task.isCancelled {
            return Self.tookOver
        }
    }

    static let tookOverAfter = "The user took control of the keyboard or mouse as this call ended, so Rick is paused until they resume. Then read the window with get_window_state before acting again."

    static let tookOver: JSONValue = {
        let summary = "The user took control of the keyboard or mouse, so Rick stopped this call part way: some of its input may have landed. Rick is paused until the user resumes. Then read the window with get_window_state before acting, and never resend the interrupted input without checking what landed."
        return .object([
            "structuredContent": .object(["effect": .string("cancelled"), "code": .string("user_took_over"), "summary": .string(summary)]),
            "content": .array([.object(["type": .string("text"), "text": .string(summary)])]),
        ])
    }()

    /// Whether a window of Rick's own that takes the mouse is under `point`, such as the notch panel or its pill.
    @MainActor private static func ownWindow(at point: CGPoint) -> Bool {
        guard let top = NSScreen.screens.first?.frame.maxY else { return false }
        let flipped = CGPoint(x: point.x, y: top - point.y)
        return NSApp.windows.contains { $0.isVisible && !$0.ignoresMouseEvents && $0.frame.contains(flipped) }
    }

    /// The app whose ordinary window is topmost under `point`, from the window server's front-to-back list. O(windows on screen).
    private static func windowOwner(at point: CGPoint) -> pid_t? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let hit = windows.first { info in
            guard (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0, let bounds = info[kCGWindowBounds as String] as? NSDictionary else { return false }
            return CGRect(dictionaryRepresentation: bounds as CFDictionary)?.contains(point) == true
        }
        return (hit?[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value
    }
}

/// Adds up the mouse travel of a hand within a burst, so the odd count of sensor noise across a long action never adds up to one, while a real move is several counts in a few milliseconds.
struct HandTravel {
    /// Points of travel that count as the user's hand rather than sensor noise.
    static let threshold = 3.0
    /// Time without movement that starts the sum again.
    static let burst = Duration.milliseconds(250)

    private var total = 0.0
    private var last: ContinuousClock.Instant?

    /// `time` is when the tap saw the event. True once the burst reaches the threshold, which starts the next sum.
    mutating func add(_ points: Double, at time: ContinuousClock.Instant) -> Bool {
        if let last, time - last > Self.burst { total = 0 }
        last = time
        total += points
        guard total >= Self.threshold else { return false }
        total = 0
        return true
    }
}

/// A listen-only session tap on its own thread, alive from `init` to `stop`. It drops what Rick posts itself and the Stop Everything chord, adds up mouse travel, and hands the rest
/// to `Takeover.seen` on the main actor.
final class TakeoverTap: @unchecked Sendable {
    private static let types: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
    /// The driver's `RICK_SYNTHETIC_EVENT_USER_DATA` (rick_computer.h), stamped on every event it posts. Repeated here because this package never links the driver.
    static let driverTag: Int64 = 0x5249_434B

    private let owner: Takeover
    private let lock = NSLock()
    private var port: CFMachPort?
    private var loop: CFRunLoop?
    /// Read and written only on the tap's thread.
    private var travel = HandTravel()

    /// Nil when the system makes no tap. Blocks for the thread to report, a millisecond or two.
    init?(_ owner: Takeover) {
        self.owner = owner
        let ready = DispatchSemaphore(value: 0)
        let thread = Thread { [self] in run(ready) }
        thread.name = "rick.takeover-watch"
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
            // The block runs on the tap's own thread, so its current loop is `loop`; capturing nothing keeps it clear of Sendable checks.
            CFRunLoopPerformBlock(loop, CFRunLoopMode.defaultMode.rawValue) { CFRunLoopStop(CFRunLoopGetCurrent()) }
            CFRunLoopWakeUp(loop)
        }
    }

    private func run(_ ready: DispatchSemaphore) {
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            if let refcon { Unmanaged<TakeoverTap>.fromOpaque(refcon).takeUnretainedValue().see(type, event) }
            return Unmanaged.passUnretained(event)
        }
        let mask = Self.types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly, eventsOfInterest: mask, callback: callback,
                                           userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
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

    private func see(_ type: CGEventType, _ event: CGEvent) {
        // The system turns a tap off when it is slow or when secure input starts; a listen-only tap delays nothing, so it goes straight back on.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let port = lock.withLock({ port }) { CGEvent.tapEnable(tap: port, enable: true) }
            return
        }
        // The driver's tag and Rick's own typing tag mark synthetic input; the source pid covers a layer that drops the tag, since the driver posts from Rick's process.
        guard event.getIntegerValueField(.eventSourceUserData) != Self.driverTag, !RickInputTag.isOwn(event) else { return }
        // Stamped here, not on main, so input queued before a turn began never pauses it.
        let time = ContinuousClock.now
        let kind: Takeover.Kind
        switch type {
        case .keyDown:
            // Command-Escape is Stop Everything, which ends the run itself.
            if event.getIntegerValueField(.keyboardEventKeycode) == Int64(kVK_Escape), event.flags.contains(.maskCommand) { return }
            kind = .key
        case .leftMouseDown, .rightMouseDown, .otherMouseDown: kind = .click
        case .scrollWheel:
            guard owner.pointerCounts else { return }
            kind = .scroll
        default:
            // Hardware reports no source process; a move another app posted is software, not a hand.
            guard owner.pointerCounts, event.getIntegerValueField(.eventSourceUnixProcessID) == 0 else { return }
            let moved = hypot(Double(event.getIntegerValueField(.mouseEventDeltaX)), Double(event.getIntegerValueField(.mouseEventDeltaY)))
            guard travel.add(moved, at: time) else { return }
            kind = .move
        }
        let point = event.location
        DispatchQueue.main.async { [owner] in MainActor.assumeIsolated { owner.seen(kind, at: point, time: time) } }
    }
}
