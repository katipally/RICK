import AppKit
import Foundation
import RHome

/// Armed before an accessibility act on a background app. If the act itself brought that app to the front, the app that held it gets the front back once.
/// An activation the user caused is left alone: `UndoWatch` declines it and ends its right to undo.
struct FrontWatch: Sendable {
    /// Time the front gets to settle after an act, since WindowServer reports an activation a moment after the call returns.
    static let settle = Duration.milliseconds(40)

    let target: pid_t
    private let prior: pid_t?
    private let front: @Sendable () -> pid_t?
    private let watch: UndoWatch
    private let restore: @Sendable (pid_t) -> Void

    init(target: pid_t, front: @escaping @Sendable () -> pid_t? = FrontWatch.systemFront, watch: UndoWatch = UndoWatch(),
         restore: @escaping @Sendable (pid_t) -> Void = { ComputerTrace.focus("FrontWatch undo", target: $0); NSRunningApplication(processIdentifier: $0)?.activate() }) {
        self.target = target; self.front = front; self.watch = watch; self.restore = restore
        prior = front()
    }

    static func systemFront() -> pid_t? { SkyLightSymbols.system.frontProcessPID() ?? NSWorkspace.shared.frontmostApplication?.processIdentifier }

    /// An act moved the front when the target is in front now and something else was before.
    static func moved(from before: pid_t?, to after: pid_t?, target: pid_t) -> Bool { before != nil && before != target && after == target }

    /// Whether the act pulled the target forward, in which case the prior app has been re-activated. O(1).
    func finish() async -> Bool {
        try? await Task.sleep(for: Self.settle)
        guard let prior, Self.moved(from: prior, to: front(), target: target), watch.mayUndo() else { return false }
        FocusEpoch.noteIntentional()
        restore(prior)
        return true
    }
}
