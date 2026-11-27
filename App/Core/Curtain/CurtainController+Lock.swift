import AppKit
import IOKit
@preconcurrency import CoreGraphics
import RComputer
import RHome

extension CurtainController {
    /// iokit_family_msg(sub_iokit_powermanagement, 0x100), `kIOPMMessageClamshellStateChange`, which Swift does not import. Its argument's bit 0 is 1 when the lid is closed.
    nonisolated private static let clamshellMessage: UInt32 = 0xE003_4100

    /// The driver's `RICK_SYNTHETIC_EVENT_USER_DATA` (rick_computer.h), as in `TakeoverTap`.
    nonisolated private static let driverTag: Int64 = 0x5249_434B

    private static let touches: [CGEventType] = [.keyDown, .flagsChanged, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel, .mouseMoved]

    /// login.framework's private lock call, the one the lock key chord ends in. Nil when this macOS has no such symbol.
    static let lockScreen: (@convention(c) () -> Int32)? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/login.framework/login", RTLD_LAZY), let symbol = dlsym(handle, "SACLockScreenImmediate") else { return nil }
        return unsafeBitCast(symbol, to: (@convention(c) () -> Int32).self)
    }()

    // C callbacks cannot be actor-isolated, so both are nonisolated and hop to the main actor, which their run loop and queue already are.
    nonisolated private static let tapCallback: CGEventTapCallBack = { _, type, event, refcon in
        if let refcon {
            let controller = Unmanaged<CurtainController>.fromOpaque(refcon).takeUnretainedValue()
            MainActor.assumeIsolated { controller.saw(type, event) }
        }
        return Unmanaged.passUnretained(event)
    }

    nonisolated private static let lidCallback: IOServiceInterestCallback = { refcon, _, message, argument in
        guard message == CurtainController.clamshellMessage, let refcon else { return }
        let closed = UInt(bitPattern: argument) & 1 != 0
        let controller = Unmanaged<CurtainController>.fromOpaque(refcon).takeUnretainedValue()
        MainActor.assumeIsolated { controller.lidDidChange(closed: closed) }
    }

    // MARK: touch

    /// A listen-only session tap on the main run loop. False without Input Monitoring or when the system makes no tap, and the curtain does not go up, since nothing could lock it.
    func startTap() -> Bool {
        guard tap == nil else { return true }
        guard CGPreflightListenEventAccess() else { return false }
        let mask = Self.touches.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly, eventsOfInterest: mask, callback: Self.tapCallback,
                                           userInfo: Unmanaged.passUnretained(self).toOpaque()) else { return false }
        CFRunLoopAddSource(CFRunLoopGetMain(), CFMachPortCreateRunLoopSource(nil, port, 0), .commonModes)
        tap = port
        return true
    }

    func stopTap() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        CFMachPortInvalidate(tap)
        self.tap = nil
    }

    private func saw(_ type: CGEventType, _ event: CGEvent) {
        // The system turns a tap off when it is slow or secure input starts; a listen-only tap delays nothing, so it goes straight back on.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        // Pid 0 is what HID hardware reports; must be live-verified. The driver and the agent's typing post from Rick's own process and stamp a tag, so neither locks the Mac.
        guard event.getIntegerValueField(.eventSourceUnixProcessID) == 0, event.getIntegerValueField(.eventSourceUserData) != Self.driverTag, !RickInputTag.isOwn(event) else { return }
        if type == .mouseMoved, event.getIntegerValueField(.mouseEventDeltaX) == 0, event.getIntegerValueField(.mouseEventDeltaY) == 0 { return }
        lock()
    }

    // MARK: lock

    /// Locks the Mac, and keeps the curtain until the lock shows (`sessionDidLock` takes it down). A lock that never shows drops the curtain after three seconds instead of leaving a black, unlockable screen.
    func lock() {
        guard needsLock, locking == nil else { return }
        stopTap()
        guard let lockScreen = Self.lockScreen else { return }
        _ = lockScreen()
        locking = Task { [weak self] in
            guard (try? await Task.sleep(for: .seconds(3))) != nil, let self, needsLock else { return }
            RickLog.error("The Mac did not lock after a touch, so the curtain was dropped.")
            dropWithoutLock()
        }
    }

    // MARK: lid

    func watchLid() {
        let root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0 else { return RickLog.error("Curtain mode cannot see the lid.") }
        defer { IOObjectRelease(root) }
        lidClosed = IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool ?? false
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        IONotificationPortSetDispatchQueue(port, .main)
        var notifier = io_object_t()
        guard IOServiceAddInterestNotification(port, root, kIOGeneralInterest, Self.lidCallback, Unmanaged.passUnretained(self).toOpaque(), &notifier) == KERN_SUCCESS else {
            return IONotificationPortDestroy(port)
        }
        lid = (port, notifier)
    }

    func unwatchLid() {
        guard let lid else { return }
        IOObjectRelease(lid.notifier)
        IONotificationPortDestroy(lid.port)
        self.lid = nil
    }

    /// Opening the lid while engaged or waiting for it locks at once; the curtain is still up, so the panel lights black. Shutting it, when the keeper holds the Mac awake that way, makes a screen for the Mac to work on.
    private func lidDidChange(closed: Bool) {
        guard closed != lidClosed else { return }
        if closed { remember() }
        lidClosed = closed
        switch state {
        case .engaged: if closed { fit() } else { lock() }
        case .needsLidOpen where !closed: lock()
        case .off, .needsLidOpen, .unavailable: evaluate()
        case .locked: break
        }
    }
}
