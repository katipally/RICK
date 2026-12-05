import CoreGraphics
import Foundation
import IOKit
import IOKit.pwr_mgt

/// Watches the lid through the root power domain's `AppleClamshellState`. It settles for 2 s, so a lid that bounces reports once, and costs nothing between events.
@MainActor final class LidObserver {
    private static let settle = Duration.seconds(2)

    private(set) var closed = false
    private let onChange: () -> Void
    private var root: io_service_t = 0
    private var port: IONotificationPortRef?
    private var notifier: io_object_t = 0
    private var pending: Task<Void, Never>?

    init(onChange: @escaping () -> Void) { self.onChange = onChange }

    /// Reads the lid now and then on every change. A Mac without a lid always reads open.
    func start() {
        guard root == 0 else { return }
        root = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard root != 0, let created = IONotificationPortCreate(kIOMainPortDefault) else { return }
        port = created
        CFRunLoopAddSource(CFRunLoopGetMain(), IONotificationPortGetRunLoopSource(created).takeUnretainedValue(), .defaultMode)
        IOServiceAddInterestNotification(created, root, kIOGeneralInterest, { context, _, _, _ in
            guard let context else { return }
            MainActor.assumeIsolated { Unmanaged<LidObserver>.fromOpaque(context).takeUnretainedValue().changed() }
        }, Unmanaged.passUnretained(self).toOpaque(), &notifier)
        closed = read()
    }

    private func changed() {
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: Self.settle)
            guard let self, !Task.isCancelled else { return }
            let now = read()
            guard now != closed else { return }
            closed = now
            onChange()
        }
    }

    private func read() -> Bool {
        IORegistryEntryCreateCFProperty(root, "AppleClamshellState" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool ?? false
    }

    /// A display other than the built-in one is online. With the lid closed and one on, the Mac runs as a desktop. O(displays).
    static var externalDisplay: Bool {
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(0, nil, &count) == .success, count > 0 else { return false }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetOnlineDisplayList(count, &ids, &count) == .success else { return false }
        return ids.prefix(Int(count)).contains { CGDisplayIsBuiltin($0) == 0 }
    }

    /// Puts the Mac to sleep now. Turning the closed-lid flag off does not sleep a closed lid by itself, because macOS asks for lid sleep only once, when the lid closes.
    static func sleepNow() {
        let power = IOPMFindPowerManagement(kIOMainPortDefault)
        guard power != 0 else { return }
        IOPMSleepSystem(power)
        IOServiceClose(power)
    }
}
