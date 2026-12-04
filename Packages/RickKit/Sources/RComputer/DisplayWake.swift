import CoreGraphics
import Foundation
import IOKit.pwr_mgt

/// Lights the Mac's display for an iPhone that views or drives it, and keeps it from idling off (and from locking on the idle dim) while a viewer is attached.
/// The hold ends at `release`, when the last viewer leaves.
@MainActor
public final class DisplayWake {
    public static let shared = DisplayWake()

    private let none = IOPMAssertionID(kIOPMNullAssertionID)
    private var activity = IOPMAssertionID(kIOPMNullAssertionID)
    private var hold = IOPMAssertionID(kIOPMNullAssertionID)

    /// Declares local user activity when the display is asleep or the session is locked, which lights a sleeping display and restarts the idle timer. It does not unlock the Mac.
    public func wake() {
        guard CGDisplayIsAsleep(CGMainDisplayID()) != 0 || ScreenView.isLocked else { return }
        IOPMAssertionDeclareUserActivity("Rick iPhone remote" as CFString, kIOPMUserActiveLocal, &activity)
    }

    /// Wakes the display, then holds an assertion that stops idle display sleep until `release`. The hold alone never lights a display that is already off.
    public func keepAwake() {
        wake()
        guard hold == none else { return }
        IOPMAssertionCreateWithName("PreventUserIdleDisplaySleep" as CFString, IOPMAssertionLevel(kIOPMAssertionLevelOn), "Rick iPhone is viewing this Mac" as CFString, &hold)
    }

    public func release() {
        for id in [activity, hold] where id != none { IOPMAssertionRelease(id) }
        (activity, hold) = (none, none)
    }
}
