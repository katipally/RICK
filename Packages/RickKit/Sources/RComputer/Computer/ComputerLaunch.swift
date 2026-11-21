import AppKit
import Foundation
import RHome
import os
import RChat

/// Counts activations Rick itself asked for, so an app that came forward because of Rick is never sent back.
enum FocusEpoch {
    private static let value = OSAllocatedUnfairLock(initialState: 0)
    static var current: Int { value.withLock { $0 } }
    static func noteIntentional() { value.withLock { $0 += 1 } }
}

/// One launch's right to undo an activation. The first activation it declines to undo ends that right for good, so a user's own switch is never reverted later.
final class UndoWatch: Sendable {
    /// A hardware click or modifier change this recently before an activation may be the user's own switch. Events Rick posts do not count.
    static let userSwitchWindow = 1.0

    private let epoch: @Sendable () -> Int
    private let userSwitched: @Sendable () -> Bool
    private let armedAt: Int
    private let left = OSAllocatedUnfairLock(initialState: false)

    init(epoch: @escaping @Sendable () -> Int = { FocusEpoch.current }, userSwitched: @escaping @Sendable () -> Bool = UndoWatch.userSwitchedRecently) {
        self.epoch = epoch; self.userSwitched = userSwitched; armedAt = epoch()
    }

    func mayUndo() -> Bool {
        left.withLock { left in
            if !left, armedAt == epoch(), !userSwitched() { return true }
            left = true
            return false
        }
    }

    static func userSwitchedRecently() -> Bool {
        [CGEventType.leftMouseDown, .rightMouseDown, .flagsChanged].contains { CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: $0) < userSwitchWindow }
    }
}

/// Gives the front back to the app that held it when a launched app activates itself. It watches activations as they happen, reverts each at most once,
/// and reacts only to the launched app, only while its lease runs, and only if the user has not touched the mouse or a modifier since it was armed.
final class FocusStealPreventer: @unchecked Sendable {
    /// No lease outlives this, whatever the caller asks for.
    static let hardCap = Duration.seconds(5)
    static let maxUndos = 3

    private struct State { var launched: pid_t?; var seen: Set<pid_t> = []; var until: ContinuousClock.Instant?; var undone = 0 }

    private let prior: pid_t?
    private let watch: UndoWatch
    private let restore: @Sendable (pid_t) -> Void
    private let state = OSAllocatedUnfairLock(initialState: State())
    private var token: (any NSObjectProtocol)?

    /// Armed on creation, before the launch: an app can activate before the launch call returns, and its pid is not known until then.
    init(prior: pid_t? = NSWorkspace.shared.frontmostApplication?.processIdentifier, watch: UndoWatch = UndoWatch(),
         restore: @escaping @Sendable (pid_t) -> Void = { ComputerTrace.focus("FocusStealPreventer undo", target: $0); NSRunningApplication(processIdentifier: $0)?.activate() }) {
        self.prior = prior; self.watch = watch; self.restore = restore
        token = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil) { [weak self] note in
            if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication { self?.activated(app.processIdentifier) }
        }
    }

    deinit { finish() }

    /// Holds the lease on `launched` for `span` (capped), then reports whether the prior app is in front. Nil when nothing was in front to give back.
    func hold(launched: pid_t, for span: Duration) async -> Bool? {
        guard let prior, prior != launched else { return nil }
        let replay = state.withLock { state -> Bool in
            state.launched = launched
            state.until = .now + min(span, Self.hardCap)
            return state.seen.contains(launched)
        }
        if replay { activated(launched) }
        try? await Task.sleep(for: min(span, Self.hardCap))
        finish()
        return NSWorkspace.shared.frontmostApplication?.processIdentifier != launched
    }

    func finish() {
        if let token { NSWorkspace.shared.notificationCenter.removeObserver(token) }
        token = nil
        state.withLock { $0.until = nil }
    }

    /// Sends the front back once if `pid` is the launched app activating inside its lease. Before the launch's pid is known, activations are only noted.
    func activated(_ pid: pid_t) {
        let live = state.withLock { state -> Bool in
            guard let launched = state.launched else { state.seen.insert(pid); return false }
            guard launched == pid, let until = state.until, .now < until, state.undone < Self.maxUndos else { return false }
            state.undone += 1
            return true
        }
        if live, let prior, watch.mayUndo() { restore(prior) }
    }
}

/// Opens a URL in its handler without activating it. A handler that comes forward anyway is sent back to the app that held the front.
public enum BackgroundOpen {
    /// Seconds after a launch in which an app handed files or arguments may activate itself a second time, from its open handler.
    static let slowActivationWindow = 2.5

    /// With `application`, the URL goes to that app instead of the system's default handler for its scheme.
    public static func open(_ url: URL, with application: URL? = nil) async throws {
        let preventer = FocusStealPreventer()
        defer { preventer.finish() }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = false
        configuration.addsToRecentItems = false
        ComputerTrace.focus("BackgroundOpen.open (activates: false)", detail: url.scheme ?? "")
        let app = if let application { try await NSWorkspace.shared.open([url], withApplicationAt: application, configuration: configuration) } else { try await NSWorkspace.shared.open(url, configuration: configuration) }
        _ = await preventer.hold(launched: app.processIdentifier, for: .seconds(BackgroundOpen.slowActivationWindow))
    }
}
