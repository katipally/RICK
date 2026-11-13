import AppKit
import Observation

/// One shared source for whether drawing is worth it, so no view observes the system itself.
@MainActor @Observable
final class RickActivity {
    static let shared = RickActivity()

    /// No notch window is on screen: the screen is asleep or locked, or something fullscreen covers every panel.
    private(set) var dormant = false
    /// Low Power Mode: per-frame animation drops to half rate.
    private(set) var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled

    /// Frame spacing for an animation that normally runs at 60 fps.
    var frameInterval: TimeInterval { lowPower ? 1.0 / 30 : 1.0 / 60 }

    private init() {
        let center = NotificationCenter.default
        center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { [weak self] note in
            guard note.object is NotchWindow else { return }
            MainActor.assumeIsolated { self?.refreshDormant() }
        }
        center.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled }
        }
    }

    private func refreshDormant() {
        var any = false, visible = false
        for case let panel as NotchWindow in NSApp.windows {
            any = true
            if panel.occlusionState.contains(.visible) { visible = true; break }
        }
        dormant = any && !visible
    }
}
