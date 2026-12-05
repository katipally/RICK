import AppKit
import CoreGraphics
import RHome

/// Whether the person is away from the Mac by the owner's rule: the screen is locked, or nothing was touched for the set minutes with Rick's notch closed.
@MainActor
final class AwayMonitor {
    private var locked = false
    private var observers: [any NSObjectProtocol] = []
    var idleSeconds: () -> TimeInterval = { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!) }
    var notchOpen: () -> Bool = { false }

    /// `awayIdleMinutes` 0 turns the idle rule off.
    func isAway(_ rule: PhoneSettings) -> Bool {
        (rule.awayWhenLocked && locked) || (rule.awayIdleMinutes > 0 && idleSeconds() > TimeInterval(rule.awayIdleMinutes * 60) && !notchOpen())
    }

    func start() {
        guard observers.isEmpty else { return }
        observers = [
            DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in Task { @MainActor in self?.locked = true } },
            DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in Task { @MainActor in self?.locked = false } }
        ]
    }

    func stop() {
        observers.forEach { DistributedNotificationCenter.default().removeObserver($0) }
        observers = []
    }
}
