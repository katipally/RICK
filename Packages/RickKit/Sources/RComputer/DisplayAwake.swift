import Foundation
import IOKit.pwr_mgt
import os

/// Holds a `PreventUserIdleDisplaySleep` assertion while a computer turn runs, so the screen it reads and drives does not go dark. Released by `off`, when this goes away,
/// and by the system when the process dies.
final class DisplayAwake: Sendable {
    private let held = OSAllocatedUnfairLock<IOPMAssertionID?>(initialState: nil)

    init() {}
    deinit { off() }

    var isHeld: Bool { held.withLock { $0 != nil } }

    /// Holding again does nothing. A refused assertion leaves the display to sleep as it would.
    func on() {
        held.withLock { id in
            guard id == nil else { return }
            var created = IOPMAssertionID(0)
            let properties: [String: Any] = ["AssertType": "PreventUserIdleDisplaySleep", "AssertName": "Rick is working in an app", "AssertLevel": kIOPMAssertionLevelOn]
            guard IOPMAssertionCreateWithProperties(properties as CFDictionary, &created) == kIOReturnSuccess else { return }
            id = created
        }
    }

    func off() {
        held.withLock { id in
            guard let current = id else { return }
            IOPMAssertionRelease(current)
            id = nil
        }
    }
}
