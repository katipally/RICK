#if os(macOS)
import AppKit
import os

/// One-line `computer:` records of everything that can move app activation or key focus during a computer turn, for finding which path stole the front.
/// On in Debug; in Release only when `rick.computer.trace` is set to true.
public enum ComputerTrace {
    #if DEBUG
    private static let defaultOn = true
    #else
    private static let defaultOn = false
    #endif

    public static var enabled: Bool { UserDefaults.standard.object(forKey: "rick.computer.trace") as? Bool ?? defaultOn }

    private struct Token: @unchecked Sendable { let observer: any NSObjectProtocol }
    private struct Watch { var depth = 0; var token: Token?; var lastOp = "none"; var lastAt = ContinuousClock.Instant.now - .seconds(3600) }
    private static let watch = OSAllocatedUnfairLock(initialState: Watch())
    /// An activation this soon after a logged focus-changing call counts as Rick's own.
    private static let ownWindow = Duration.seconds(1)

    public static func log(_ message: @autoclosure () -> String) {
        guard enabled else { return }
        RickLog.info("computer: \(message(), privacy: .public)")
    }

    /// `com.apple.Safari(123)`, or `pid 123` when the app is gone.
    public static func app(_ pid: pid_t) -> String {
        "\(NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "pid")(\(pid))"
    }

    public static var front: String { NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "none" }

    /// Logs a call that may change activation or key focus, right before it runs, and remembers it for `activation` attribution.
    public static func focus(_ caller: String, target: pid_t? = nil, detail: String = "") {
        guard enabled else { return }
        watch.withLock { $0.lastOp = caller; $0.lastAt = .now }
        log("focus \(caller)\(target.map { " -> " + app($0) } ?? "")\(detail.isEmpty ? "" : " " + detail), front \(front)")
    }

    /// Starts logging every activation while a computer turn runs. Calls nest; the last `stopWatching` removes the observer.
    public static func startWatching() {
        guard enabled else { return }
        watch.withLock { state in
            state.depth += 1
            guard state.token == nil else { return }
            state.token = Token(observer: NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil) { note in
                let bundle = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier ?? "none"
                let (op, at) = watch.withLock { ($0.lastOp, $0.lastAt) }
                let ago = ContinuousClock.now - at
                log("activation -> \(bundle) (rick_initiated: \(ago <= ownWindow ? "yes" : "no"), last rick op: \(op) \(Int(ago.components.seconds * 1000 + ago.components.attoseconds / 1_000_000_000_000_000)) ms ago)")
            })
        }
    }

    public static func stopWatching() {
        let token = watch.withLock { state -> Token? in
            state.depth = max(state.depth - 1, 0)
            guard state.depth == 0 else { return nil }
            defer { state.token = nil }
            return state.token
        }
        token.map { NSWorkspace.shared.notificationCenter.removeObserver($0.observer) }
    }
}
#endif
