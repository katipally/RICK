import AppKit
import CoreGraphics

/// Whether the person is away from the Mac: the screen is locked, or nothing was touched for ten minutes with Rick's notch closed.
@MainActor
final class AwayMonitor {
    static let idleAfter: TimeInterval = 600

    private var locked = false
    private var observers: [any NSObjectProtocol] = []
    var idleSeconds: () -> TimeInterval = { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!) }
    var notchOpen: () -> Bool = { false }

    var isAway: Bool { locked || (idleSeconds() > Self.idleAfter && !notchOpen()) }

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
