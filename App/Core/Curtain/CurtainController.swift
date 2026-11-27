import AppKit
import IOKit
import IOKit.pwr_mgt
import Observation
import RHome
import RPhone

/// While the keeper holds the Mac awake and the iPhone is running a task or viewing the Mac, the screen shows black and stays unlocked for Rick. The first touch at the Mac, or the lid opening, locks it.
/// The curtain is a window, not a lock, so the driver's `screen_locked` check and accessibility never see it.
/// Wanted, then: lid shut (and kept awake) or quiet for `idleBeforeCurtain` -> engaged -> lock -> off again once unlocked. No virtual display can be made under a shut lid -> needsLidOpen. No Input Monitoring or lock call -> unavailable.
/// Coming down while engaged locks first, since nobody was at the Mac.
@MainActor @Observable
final class CurtainController {
    /// Quiet time at the Mac before the screen goes black, so someone who just unlocked is not blacked out again. Under the shortest display sleep macOS offers, so the screen never sleeps and locks first.
    static let idleBeforeCurtain: TimeInterval = 30

    private(set) var state = CurtainState.off

    /// Set by the iPhone viewer sessions while one is open, so the curtain stays up for them after any task ends.
    @ObservationIgnored var phoneViewing = false { didSet { apply() } }
    @ObservationIgnored var lidClosed = false
    /// The keeper confirms the Mac stays awake with the lid shut. Only then does a shut lid get a virtual display.
    @ObservationIgnored private(set) var lidKept = false
    @ObservationIgnored var windows: [CGDirectDisplayID: NSWindow] = [:]
    @ObservationIgnored var virtual: NSObject?
    @ObservationIgnored var native: (pixels: CGSize, points: CGSize, millimeters: CGSize, hertz: Double)?
    @ObservationIgnored var tap: CFMachPort?
    @ObservationIgnored var lid: (port: IONotificationPortRef, notifier: io_object_t)?
    @ObservationIgnored var locking: Task<Void, Never>?
    @ObservationIgnored private var wanted = false
    @ObservationIgnored private var held = false
    @ObservationIgnored private var working = false
    @ObservationIgnored private var assertion: IOPMAssertionID?
    @ObservationIgnored private var observers: [(center: NotificationCenter, token: any NSObjectProtocol)] = []
    @ObservationIgnored private var timer: Task<Void, Never>?

    /// The keeper's hold, the setting and the iPhone link (`held`) plus a phone task running (`working`) or a phone viewer (`phoneViewing`) say whether the curtain is wanted. Repeating the same answer does nothing.
    func update(held: Bool, working: Bool, lidKept kept: Bool) {
        (self.held, self.working) = (held, working)
        let lidChanged = kept != lidKept
        lidKept = kept
        if lidChanged, wanted { evaluate(); fit() }
        apply()
    }

    /// True while the screen is blacked or waiting for the lid, so the Mac is unlocked with nobody at it.
    var needsLock: Bool { state == .engaged || state == .needsLidOpen }

    private func apply() {
        let new = held && (working || phoneViewing)
        guard new != wanted else { return }
        wanted = new
        if new {
            watch()
            evaluate()
        } else {
            unwatch()
            if needsLock { _ = Self.lockScreen?() }
            release()
            state = .off
        }
    }

    /// Drops the curtain when the lid is shut (and kept awake) with no other screen, or the Mac has sat quiet long enough, else waits out the rest of the quiet time. One timer at most, no polling.
    func evaluate() {
        timer?.cancel()
        timer = nil
        guard wanted, state == .off || state == .needsLidOpen || state == .unavailable else { return }
        if sessionLocked { state = .locked; return }
        let idle = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
        if (lidClosed && lidKept && !hasExternalDisplay) || idle >= Self.idleBeforeCurtain { return engage() }
        timer = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(Self.idleBeforeCurtain - idle))) != nil else { return }
            self?.evaluate()
        }
    }

    /// Never blinds a Mac that cannot be locked again: without Input Monitoring or the lock call it stays as it is, and says so as `unavailable`.
    func engage() {
        guard Self.lockScreen != nil, startTap() else {
            state = .unavailable
            return RickLog.error("Curtain mode needs Input Monitoring and the lock call, so the screen was left as it is.")
        }
        if !lidClosed { remember() }
        state = .engaged
        holdAwake()
        fit()
    }

    /// Makes the curtain match the displays as they are now. Runs on every screen and lid change while engaged.
    func fit() {
        guard state == .engaged else { return }
        if lidClosed, lidKept, virtual == nil, !hasExternalDisplay, !makeVirtualDisplay() {
            release()
            state = .needsLidOpen
            return
        }
        fitWindows()
    }

    /// Takes down everything the curtain holds: the touch watch, the display hold, its windows and the virtual display.
    func release() {
        locking?.cancel()
        locking = nil
        stopTap()
        if let assertion { IOPMAssertionRelease(assertion) }
        assertion = nil
        windows.values.forEach { $0.close() }
        windows = [:]
        virtual = nil
    }

    /// The lock never showed: take everything down and start the wait again. In this file because `state` is settable only here.
    func dropWithoutLock() {
        release()
        state = .off
        evaluate()
    }

    private var sessionLocked: Bool { (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false }

    private func holdAwake() {
        guard assertion == nil else { return }
        var created = IOPMAssertionID(0)
        let properties: [String: Any] = ["AssertType": "PreventUserIdleDisplaySleep", "AssertName": "Rick keeps this Mac unlocked for your iPhone", "AssertLevel": kIOPMAssertionLevelOn]
        guard IOPMAssertionCreateWithProperties(properties as CFDictionary, &created) == kIOReturnSuccess else { return RickLog.error("Curtain mode could not hold the display awake.") }
        assertion = created
    }

    private func watch() {
        let screens = NotificationCenter.default, session: NotificationCenter = DistributedNotificationCenter.default()
        observers = [
            (screens, screens.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.remember(); self?.fit() }
            }),
            (screens, screens.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.evaluate() } }),
            (session, session.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.sessionDidLock() } }),
            (session, session.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in MainActor.assumeIsolated { self?.sessionDidUnlock() } }),
        ]
        watchLid()
    }

    private func unwatch() {
        timer?.cancel()
        timer = nil
        observers.forEach { $0.center.removeObserver($0.token) }
        observers = []
        unwatchLid()
    }

    /// The Mac locked, by the curtain's own call, the lid, or the person. The curtain stays up until now so nothing shows in between.
    private func sessionDidLock() {
        release()
        state = .locked
    }

    private func sessionDidUnlock() {
        guard state == .locked else { return }
        state = .off
        evaluate()
    }
}
