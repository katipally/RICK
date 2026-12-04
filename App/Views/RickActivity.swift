import AppKit
import Observation

/// One shared source for whether drawing is worth it, so no view observes the system itself.
@MainActor @Observable
final class RickActivity {
    static let shared = RickActivity()

    /// No notch window is on screen: the screen is asleep or locked, or something fullscreen covers every panel.
    private(set) var dormant = false
    /// Low Power Mode: per-frame animation is capped at 30 fps.
    private(set) var lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    /// The system is throttling (serious or critical thermal state): the blur layers of text fades drop, and the fades keep their opacity.
    private(set) var throttled = RickActivity.isThrottled(ProcessInfo.processInfo.thermalState)
    /// The fastest refresh of the screen the notch is on, so `frameInterval` follows it (120 Hz on ProMotion).
    private(set) var screenRate = Double(NSScreen.main?.maximumFramesPerSecond ?? 60)

    /// The one frame spacing for every per-frame animation: the screen's full refresh rate, or 30 fps at most in Low Power Mode.
    var frameInterval: TimeInterval { 1 / (lowPower ? min(screenRate, 30) : screenRate) }

    private init() {
        let center = NotificationCenter.default
        center.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { [weak self] note in
            guard note.object is NotchWindow else { return }
            MainActor.assumeIsolated { self?.refreshDormant() }
        }
        center.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled }
        }
        center.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.throttled = Self.isThrottled(ProcessInfo.processInfo.thermalState) }
        }
        center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshDormant() }
        }
    }

    private static func isThrottled(_ state: ProcessInfo.ThermalState) -> Bool { state == .serious || state == .critical }

    private func refreshDormant() {
        var any = false, visible = false, rate = 0
        for case let panel as NotchWindow in NSApp.windows {
            any = true
            visible = visible || panel.occlusionState.contains(.visible)
            rate = max(rate, panel.screen?.maximumFramesPerSecond ?? 0)
        }
        dormant = any && !visible
        if rate > 0, Double(rate) != screenRate { screenRate = Double(rate) }
    }
}
