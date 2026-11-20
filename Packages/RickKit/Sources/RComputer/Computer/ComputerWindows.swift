import AppKit
import Foundation

struct ComputerWindowFrame: Equatable, Sendable {
    let pid: pid_t
    let bounds: CGRect
    let isOnScreen: Bool
}

protocol ComputerWindows: Sendable {
    func frame(of window: Int) -> ComputerWindowFrame?
    /// On-screen windows of `pid` at the pop-up menu level or above, where a context menu or a pop-up button's menu is drawn.
    func menuWindows(of pid: pid_t) -> Set<Int>
    /// The frontmost visible normal window holding `point`, other than Rick's own, whose cursor overlay sits at the target's level and is never what a click lands on. Nil when unknown, which does not stop a gesture.
    func topmost(at point: CGPoint) -> (window: Int, pid: pid_t)?
    /// The menu bar's window holding `point`, for the cursor to stack above. Nil when unknown or the bar is hidden.
    func menuBar(at point: CGPoint) -> Int?
    /// The on-screen windows that are part of `window`: untitled windows of the same app that overlap or adjoin it, such as the tab strip and the toolbar a Chromium browser draws as windows of their own in full screen.
    func chrome(of window: Int) -> [(window: Int, bounds: CGRect)]
}

extension ComputerWindows {
    func menuWindows(of pid: pid_t) -> Set<Int> { [] }
    func topmost(at point: CGPoint) -> (window: Int, pid: pid_t)? { nil }
    func menuBar(at point: CGPoint) -> Int? { nil }
    func chrome(of window: Int) -> [(window: Int, bounds: CGRect)] { [] }
}

struct SystemComputerWindows: ComputerWindows {
    /// `kCGDraggingWindowLevel`.
    static let draggingLayer = 500

    func frame(of window: Int) -> ComputerWindowFrame? {
        WindowCatalog.window(id: window).map { ComputerWindowFrame(pid: $0.pid, bounds: $0.bounds, isOnScreen: $0.isOnScreen) }
    }

    func menuWindows(of pid: pid_t) -> Set<Int> {
        Set(WindowCatalog.all(onScreenOnly: true).filter { $0.pid == pid && $0.layer >= KeyFocusGuard.popupMenuLayer && $0.layer != Self.draggingLayer }.map(\.windowID))
    }

    func menuBar(at point: CGPoint) -> Int? { MenuBarWindow.id(at: point, in: WindowCatalog.all(onScreenOnly: true)) }

    func chrome(of window: Int) -> [(window: Int, bounds: CGRect)] { Self.chrome(of: window, in: WindowCatalog.all(onScreenOnly: true)) }

    /// How far apart two windows may be and still adjoin.
    static let adjoinGap: CGFloat = 2

    /// O(windows).
    static func chrome(of window: Int, in windows: [WindowRecord]) -> [(window: Int, bounds: CGRect)] {
        guard let target = windows.first(where: { $0.windowID == window }) else { return [] }
        let reach = target.bounds.insetBy(dx: -adjoinGap, dy: -adjoinGap)
        return windows.filter {
            $0.windowID != window && $0.pid == target.pid && $0.layer == target.layer && $0.title.isEmpty && $0.alpha >= minimumAlpha
                && $0.bounds.width > minimumVisibleSide && $0.bounds.height > minimumVisibleSide && $0.bounds.intersects(reach)
        }.map { ($0.windowID, $0.bounds) }
    }

    /// Windows this small or fainter hold nothing a person could see or click, such as an app's invisible drag handles. Rick's overlay and notch sit above layer 0.
    static let minimumVisibleSide: CGFloat = 2
    static let minimumAlpha = 0.1

    /// WindowServer lists windows front to back. O(windows).
    func topmost(at point: CGPoint) -> (window: Int, pid: pid_t)? {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier
        return Self.topmost(at: point, in: WindowCatalog.all(onScreenOnly: true), ignoring: getpid(), canOcclude: { pid in
            pid == front || NSRunningApplication(processIdentifier: pid)?.activationPolicy == .regular
        })
    }

    /// `canOcclude` says whether an app's windows can cover a click: a background helper's full-screen layer-0 window is not something the user sees.
    static func topmost(at point: CGPoint, in windows: [WindowRecord], ignoring own: pid_t, canOcclude: (pid_t) -> Bool = { _ in true }) -> (window: Int, pid: pid_t)? {
        windows.first {
            $0.pid != own && $0.layer == 0 && $0.alpha >= minimumAlpha && $0.bounds.width > minimumVisibleSide && $0.bounds.height > minimumVisibleSide && $0.bounds.contains(point) && canOcclude($0.pid)
        }.map { ($0.windowID, $0.pid) }
    }
}

/// Runs a blocking call (Accessibility IPC, a sleep-free WindowServer query) on its own thread, so a stuck app cannot hold the cooperative pool.
enum ComputerBlocking {
    static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: work()) }
        }
    }
}
