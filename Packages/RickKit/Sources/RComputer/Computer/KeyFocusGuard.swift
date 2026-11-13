import AppKit
import CoreGraphics
import Foundation
import RHome
import os

/// Keeps the user's key window while a background app opens a menu. A menu in an app that is not active calls `SLPSStealKeyFocusReturningID`, and
/// WindowServer then tells the user's app it lost key focus, so their typing stops landing in it. The guard sits a per-process event tap on the
/// user's frontmost app, drops that notice, and releases the theft by id once the menu is on screen. No app is activated and no window raised.
protocol KeyFocusGuarding: Sendable {
    /// Nil when there is nothing to guard: the target is the user's app, or the SPIs or the tap are missing. The action then runs as before.
    func protect(_ target: pid_t) async -> KeyFocusLease?
    /// False when this system cannot guard at all (a SPI is missing), so a nil lease means the action ran unprotected and the caller should say so.
    var isAvailable: Bool { get }
}

extension KeyFocusGuarding {
    var isAvailable: Bool { true }
}

struct NoKeyFocusGuard: KeyFocusGuarding {
    func protect(_ target: pid_t) async -> KeyFocusLease? { nil }
}

final class KeyFocusLease: Sendable {
    private let onEnd: @Sendable () -> Void
    private let ended = OSAllocatedUnfairLock(initialState: false)

    init(onEnd: @escaping @Sendable () -> Void) { self.onEnd = onEnd }

    deinit { end() }

    func end() {
        guard !ended.withLock({ (done: inout Bool) -> Bool in let before = done; done = true; return before }) else { return }
        onEnd()
    }
}

/// What the tap does with one focus notice.
enum KeyFocusNotice: Equatable, Sendable {
    case pass
    /// Rick's own theft while it looks up a target's theft id: swallow it.
    case dropOwn
    /// A guarded target stole key focus: swallow the notice, then release the theft.
    case releaseAndDrop

    static let eventType: UInt32 = 21
    static let subtypeField: UInt32 = 64
    static let thiefField: UInt32 = 73
    static let lostKeyFocus: Int64 = 0x4000

    static func classify(type: UInt32, subtype: Int64, thief: Int64, ownPID: pid_t, isGuarded: (pid_t) -> Bool) -> KeyFocusNotice {
        guard type == eventType, subtype == lostKeyFocus, let thief = pid_t(exactly: thief) else { return .pass }
        if thief == ownPID { return .dropOwn }
        return isGuarded(thief) ? .releaseAndDrop : .pass
    }

    /// Theft ids come from one session-wide counter that only the thief learns. Rick steals on its own connection, which takes the next id,
    /// and the target's live theft is the newest one below it; `slack` older ids are tried too in case another app stole in between.
    /// `release` returns 0 for a live id. Returns the id released.
    static func releaseNewest(below own: Int32, slack: Int = 3, release: (Int32) -> Int32) -> Int32? {
        (1...slack + 1).lazy.map { own &- Int32($0) }.first { $0 != 0 && release($0) == 0 }
    }
}

/// A tap on one process, on its own run-loop thread. The Core Foundation objects are thread-safe for the two calls made on them from outside.
final class KeyFocusTap: @unchecked Sendable {
    let pid: pid_t
    private let port: CFMachPort
    private let runLoop: CFRunLoop

    init(pid: pid_t, port: CFMachPort, runLoop: CFRunLoop) { self.pid = pid; self.port = port; self.runLoop = runLoop }

    func enable() { CGEvent.tapEnable(tap: port, enable: true) }

    func stop() {
        CFMachPortInvalidate(port)
        CFRunLoopStop(runLoop)
    }
}

final class KeyFocusGuard: KeyFocusGuarding {
    static let shared = KeyFocusGuard()

    /// How long a target stays guarded after the action that armed it. AppKit opens a pressed popup's menu from a delayed perform that runs just
    /// after the accessibility call returns.
    static let tail = Duration.seconds(3)
    /// How long a target's tap hides Rick's own theft after an id lookup starts. Outside it the notice passes: the target may be the front app by then.
    static let lookupWindow = Duration.milliseconds(500)
    /// Longest wait for the thief's menu window before its theft is released. Released earlier, AppKit lifts the target's window over the user's.
    static let menuWait = Duration.milliseconds(150)
    static let menuPoll = Duration.milliseconds(10)
    /// `kCGPopUpMenuWindowLevel`.
    static let popupMenuLayer = 101
    static let tapStartLimit = DispatchTimeInterval.seconds(2)
    private static let tapDisabledByTimeout: UInt32 = 0xFFFF_FFFE
    private static let tapDisabledByUserInput: UInt32 = 0xFFFF_FFFF

    private enum Role { case front, target }

    private struct Guarded { var leases: Int; var until: ContinuousClock.Instant }

    private struct State {
        var front: KeyFocusTap?
        var targets: [pid_t: KeyFocusTap] = [:]
        var guarded: [pid_t: Guarded] = [:]
        var lookupUntil: ContinuousClock.Instant?
        var released = 0
        var missed = 0
    }

    private let skyLight: SkyLightSymbols
    private let frontmost: @Sendable () -> pid_t?
    private let state = OSAllocatedUnfairLock(initialState: State())

    init(skyLight: SkyLightSymbols = .system,
         frontmost: @escaping @Sendable () -> pid_t? = { SkyLightSymbols.system.frontProcessPID() ?? NSWorkspace.shared.frontmostApplication?.processIdentifier }) {
        self.skyLight = skyLight; self.frontmost = frontmost
    }

    /// Thefts by a guarded target that were released, and those that could not be.
    var counts: (released: Int, missed: Int) { state.withLock { ($0.released, $0.missed) } }

    var isAvailable: Bool { skyLight.canGuardKeyFocus }

    func protect(_ target: pid_t) async -> KeyFocusLease? {
        await ComputerBlocking.run { [self] in arm(target) }
    }

    private func arm(_ target: pid_t) -> KeyFocusLease? {
        guard skyLight.canGuardKeyFocus, let front = frontmost(), front != target, front != getpid(),
              (skyLight.keyFocusPID() ?? front) == front else { return nil }
        // Registered first, so an idle teardown cannot remove the tap right after it is made.
        state.withLock { state in
            var entry = state.guarded[target] ?? Guarded(leases: 0, until: .now)
            entry.leases += 1
            entry.until = .now + Self.tail
            state.guarded[target] = entry
        }
        let lease = KeyFocusLease { [self] in disarm(target) }
        guard ensureFrontTap(front) else { lease.end(); return nil }
        // Arming never moves key focus: a steal on every action would route a keystroke the user types in that instant to Rick, which drops it.
        _ = ensureTargetTap(target)
        return lease
    }

    private func disarm(_ target: pid_t) {
        state.withLock { state in
            guard var entry = state.guarded[target] else { return }
            entry.leases = max(entry.leases - 1, 0)
            entry.until = .now + Self.tail
            state.guarded[target] = entry
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(Int(Self.tail.components.seconds) + 1)) { [self] in teardownWhenIdle() }
    }

    private func teardownWhenIdle() {
        let taps = state.withLock { state -> [KeyFocusTap] in
            state.guarded = state.guarded.filter { $0.value.leases > 0 || .now < $0.value.until }
            guard state.guarded.isEmpty else { return [] }
            defer { state.front = nil; state.targets = [:] }
            return (state.front.map { [$0] } ?? []) + Array(state.targets.values)
        }
        taps.forEach { $0.stop() }
    }

    private func isGuarded(_ pid: pid_t) -> Bool {
        state.withLock { $0.guarded[pid].map { $0.leases > 0 || .now < $0.until } ?? false }
    }

    // MARK: Taps

    private func ensureFrontTap(_ pid: pid_t) -> Bool {
        if state.withLock({ $0.front?.pid == pid }) { return true }
        guard let tap = spawnTap(pid: pid, role: .front) else { return false }
        let old = state.withLock { state -> KeyFocusTap? in defer { state.front = tap }; return state.front }
        old?.stop()
        return true
    }

    private func ensureTargetTap(_ pid: pid_t) -> Bool {
        if state.withLock({ $0.targets[pid] != nil }) { return true }
        guard let tap = spawnTap(pid: pid, role: .target) else { return false }
        let old = state.withLock { state -> KeyFocusTap? in defer { state.targets[pid] = tap }; return state.targets[pid] }
        old?.stop()
        return true
    }

    private static let frontCallback: SkyLightSymbols.TapCallback = { _, type, event, _ in KeyFocusGuard.shared.handle(.front, type: type, event: event) }
    private static let targetCallback: SkyLightSymbols.TapCallback = { _, type, event, _ in KeyFocusGuard.shared.handle(.target, type: type, event: event) }

    /// Blocks until the tap exists or fails, so call it off the cooperative pool.
    private func spawnTap(pid: pid_t, role: Role) -> KeyFocusTap? {
        let ready = DispatchSemaphore(value: 0)
        let made = OSAllocatedUnfairLock<KeyFocusTap?>(initialState: nil)
        let thread = Thread { [self] in
            defer { ready.signal() }
            guard let create = skyLight.createTapForPid else { return }
            let callback = role == .front ? Self.frontCallback : Self.targetCallback
            // Head insert, active filter: a callback that returns null drops the notice.
            guard let raw = create(pid, 0, 0, 1 << UInt64(KeyFocusNotice.eventType), callback, nil) else { return }
            let port = Unmanaged<CFMachPort>.fromOpaque(raw).takeRetainedValue()
            guard let source = CFMachPortCreateRunLoopSource(nil, port, 0) else { return CFMachPortInvalidate(port) }
            let loop: CFRunLoop = CFRunLoopGetCurrent()
            CFRunLoopAddSource(loop, source, .commonModes)
            let tap = KeyFocusTap(pid: pid, port: port, runLoop: loop)
            tap.enable()
            made.withLock { $0 = tap }
            ready.signal()
            CFRunLoopRun()
            CFMachPortInvalidate(port)
        }
        thread.name = "rick-key-focus-guard"
        thread.start()
        guard ready.wait(timeout: .now() + Self.tapStartLimit) == .success else { return nil }
        return made.withLock { $0 }
    }

    // MARK: Notices

    /// Runs on the tap's thread. Returns the event to pass it on, or nil to drop it.
    private func handle(_ role: Role, type: UInt32, event: UnsafeMutableRawPointer?) -> UnsafeMutableRawPointer? {
        guard let event else { return nil }
        if type == Self.tapDisabledByTimeout || type == Self.tapDisabledByUserInput {
            state.withLock { current in [current.front].compactMap { $0 } + Array(current.targets.values) }.forEach { $0.enable() }
            return event
        }
        let subtype = skyLight.integerField(event, KeyFocusNotice.subtypeField) ?? 0
        let thief = skyLight.integerField(event, KeyFocusNotice.thiefField) ?? 0
        switch role {
        case .target:
            let looking = state.withLock { $0.lookupUntil.map { .now < $0 } ?? false }
            let own = KeyFocusNotice.classify(type: type, subtype: subtype, thief: thief, ownPID: getpid(), isGuarded: { _ in false }) == .dropOwn
            return looking && own ? nil : event
        case .front:
            switch KeyFocusNotice.classify(type: type, subtype: subtype, thief: thief, ownPID: getpid(), isGuarded: isGuarded) {
            case .pass: return event
            case .dropOwn: return nil
            case .releaseAndDrop:
                // The notice is dropped now, so the user's window never resigns key; the theft is released once the menu window is up.
                guard let thief = pid_t(exactly: thief) else { return event }
                Thread.detachNewThread { [self] in release(theftBy: thief) }
                return nil
            }
        }
    }

    private func release(theftBy thief: pid_t) {
        waitForMenuWindow(of: thief)
        state.withLock { $0.lookupUntil = .now + Self.lookupWindow }
        let released: Bool
        ComputerTrace.focus("KeyFocusGuard SLPSStealKeyFocus+Release", target: thief)
        if let own = skyLight.stealKeyFocusID() {
            _ = skyLight.releaseTheft(id: own)
            released = KeyFocusNotice.releaseNewest(below: own, release: skyLight.releaseTheft(id:)) != nil
        } else {
            released = false
        }
        state.withLock { if released { $0.released += 1 } else { $0.missed += 1 } }
    }

    private func waitForMenuWindow(of pid: pid_t) {
        let deadline = ContinuousClock.now + Self.menuWait
        while ContinuousClock.now < deadline {
            if WindowCatalog.all(onScreenOnly: true).contains(where: { $0.pid == pid && $0.layer >= Self.popupMenuLayer }) { return }
            Thread.sleep(forTimeInterval: Double(Self.menuPoll.components.attoseconds) / 1e18)
        }
    }
}
