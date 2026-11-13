import Foundation
import os

/// The app a computer turn is working on, so screen reads follow it and not whatever the person has in front.
/// AppControl sets it when it picks an app and clears it when the turn ends.
enum ComputerTarget {
    private static let current = OSAllocatedUnfairLock<pid_t?>(initialState: nil)

    static var pid: pid_t? {
        get { current.withLock { $0 } }
        set { current.withLock { $0 = newValue } }
    }

    /// The app to read: the turn's target while it still runs, else `fallback` (the frontmost app).
    static func select(target: pid_t?, isRunning: (pid_t) -> Bool, fallback: pid_t?) -> pid_t? {
        guard let target, isRunning(target) else { return fallback }
        return target
    }
}
