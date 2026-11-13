import CoreGraphics
import Darwin
import Foundation
import os

/// Keeps a driven Chromium window "visible" to its own app while it is covered. Apps learn they are covered only through WindowServer occlusion
/// notifications, and Chromium reacts by dropping the page's accessibility tree and pausing rendering. Turning the notifications off for a window that is
/// unoccluded now pins the app's notion at visible. Nothing is raised, activated or moved. It cannot un-hide a window that is already covered.
/// A no-op unless the OS is the one the private call was verified on, the symbol resolves, and the kill switch is on.
final class OcclusionKeepAlive: @unchecked Sendable {
    static let shared = OcclusionKeepAlive()

    struct Candidate: Sendable {
        let id: UInt32
        let bounds: CGRect
        /// Frames of the windows stacked above this one.
        let covering: [CGRect]
    }

    /// `UserDefaults` key; the keep-alive runs unless this is set to false.
    static let killSwitchKey = "rick.computer.occlusionKeepAlive"
    /// The major version the call was verified on; other releases may use the arguments differently.
    static let verifiedMajorVersion = 27
    /// Samples per side when deciding a window is unoccluded: the window counts as visible if any sample is uncovered.
    static let grid = 16

    static func isSupported(majorVersion: Int) -> Bool { majorVersion == verifiedMajorVersion }

    /// Visible when at least one sample point of `bounds` lies under no covering window. Freezing a covered window would pin the page hidden. O(grid^2 * covering).
    static func looksUnoccluded(bounds: CGRect, covering: [CGRect]) -> Bool {
        guard bounds.width > 0, bounds.height > 0 else { return false }
        return (0..<grid).contains { row in
            (0..<grid).contains { column in
                let point = CGPoint(x: bounds.minX + bounds.width * (CGFloat(column) + 0.5) / CGFloat(grid), y: bounds.minY + bounds.height * (CGFloat(row) + 0.5) / CGFloat(grid))
                return !covering.contains { $0.contains(point) }
            }
        }
    }

    private struct State { var previous: [UInt32: Bool] = [:]; var pids: Set<pid_t> = [] }

    private let enabled: @Sendable () -> Bool
    private let set: @Sendable (UInt32, Bool) -> Bool?
    private let candidates: @Sendable (pid_t) -> [Candidate]
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let exitHook = OSAllocatedUnfairLock(initialState: false)

    /// `set` turns a window's notifications on or off and answers whether they were on before, or nil when the call failed.
    init(enabled: @escaping @Sendable () -> Bool = OcclusionKeepAlive.systemEnabled, set: @escaping @Sendable (UInt32, Bool) -> Bool? = OcclusionKeepAlive.systemSet,
         candidates: @escaping @Sendable (pid_t) -> [Candidate] = OcclusionKeepAlive.systemCandidates) {
        self.enabled = enabled; self.set = set; self.candidates = candidates
    }

    /// Pins every unoccluded window of `pid`, once per process. Returns how many windows are pinned for it.
    @discardableResult
    func keepVisible(pid: pid_t) -> Int {
        guard enabled(), state.withLock({ $0.pids.insert(pid).inserted }) else { return 0 }
        var pinned = 0
        for window in candidates(pid) where Self.looksUnoccluded(bounds: window.bounds, covering: window.covering) {
            guard state.withLock({ $0.previous[window.id] == nil }), let was = set(window.id, false) else { continue }
            state.withLock { $0.previous[window.id] = was }
            pinned += 1
        }
        if pinned > 0 { installExitHook() }
        return pinned
    }

    /// Puts every pinned window's notifications back as they were. Call when the computer turn ends; safe to call again.
    func releaseAll() {
        let held = state.withLock { state -> [UInt32: Bool] in defer { state = State() }; return state.previous }
        for (window, was) in held { _ = set(window, was) }
    }

    private func installExitHook() {
        guard exitHook.withLock({ let first = !$0; $0 = true; return first }) else { return }
        atexit { OcclusionKeepAlive.shared.releaseAll() }
    }

    // MARK: System

    private typealias Enable = @convention(c) (UInt32, UInt32, UInt8, UnsafeMutablePointer<UInt8>?) -> Int32
    private typealias MainConnection = @convention(c) () -> UInt32

    private static let symbols: (enable: Enable, connection: MainConnection)? = {
        guard let handle = dlopen(nil, RTLD_NOW), let enable = dlsym(handle, "SLSPackagesEnableWindowOcclusionNotifications"), let connection = dlsym(handle, "CGSMainConnectionID") else { return nil }
        return (unsafeBitCast(enable, to: Enable.self), unsafeBitCast(connection, to: MainConnection.self))
    }()

    @Sendable static func systemEnabled() -> Bool {
        isSupported(majorVersion: ProcessInfo.processInfo.operatingSystemVersion.majorVersion) && symbols != nil
            && (UserDefaults.standard.object(forKey: killSwitchKey) as? Bool ?? true)
    }

    @Sendable static func systemSet(window: UInt32, on: Bool) -> Bool? {
        guard let symbols else { return nil }
        var previous: UInt8 = 0
        return symbols.enable(symbols.connection(), window, on ? 1 : 0, &previous) == 0 ? previous != 0 : nil
    }

    @Sendable static func systemCandidates(pid: pid_t) -> [Candidate] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return [] }
        var above: [CGRect] = []
        var found: [Candidate] = []
        // The list is front to back, so everything seen before a window is stacked above it.
        for info in list {
            guard let id = info[kCGWindowNumber as String] as? UInt32, let dictionary = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dictionary), (info[kCGWindowAlpha as String] as? Double ?? 1) > 0.01 else { continue }
            if info[kCGWindowOwnerPID as String] as? pid_t == pid, info[kCGWindowLayer as String] as? Int == 0 { found.append(Candidate(id: id, bounds: bounds, covering: above)) }
            // Rick's own overlays are click-through and never hide a page from its app.
            if info[kCGWindowOwnerPID as String] as? pid_t != ProcessInfo.processInfo.processIdentifier { above.append(bounds) }
        }
        return found
    }
}
