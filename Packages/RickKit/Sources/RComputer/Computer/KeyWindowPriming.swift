import AppKit
import ApplicationServices
import Foundation
import os

struct ComputerWindowFrame: Equatable, Sendable {
    let pid: pid_t
    let bounds: CGRect
    let isOnScreen: Bool
}

protocol ComputerWindows: Sendable {
    func frame(of window: Int) -> ComputerWindowFrame?
    /// Windows of `pid` at the dragging level, where AppKit draws the image of a live drag-and-drop session.
    func draggingWindows(of pid: pid_t) -> Set<Int>
    /// The frontmost visible normal window holding `point`, Rick's own windows included. Nil when unknown, which does not stop a gesture.
    func topmost(at point: CGPoint) -> (window: Int, pid: pid_t)?
}

extension ComputerWindows {
    func topmost(at point: CGPoint) -> (window: Int, pid: pid_t)? { nil }
}

struct SystemComputerWindows: ComputerWindows {
    /// `kCGDraggingWindowLevel`.
    static let draggingLayer = 500

    func frame(of window: Int) -> ComputerWindowFrame? {
        WindowCatalog.window(id: window).map { ComputerWindowFrame(pid: $0.pid, bounds: $0.bounds, isOnScreen: $0.isOnScreen) }
    }

    func draggingWindows(of pid: pid_t) -> Set<Int> {
        Set(WindowCatalog.all(onScreenOnly: true).filter { $0.pid == pid && $0.layer == Self.draggingLayer }.map(\.windowID))
    }

    /// Windows this small or fainter hold nothing a person could see or click, such as an app's invisible drag handles. Rick's overlay and notch sit above layer 0.
    static let minimumVisibleSide: CGFloat = 2

    /// WindowServer lists windows front to back. O(windows).
    func topmost(at point: CGPoint) -> (window: Int, pid: pid_t)? {
        WindowCatalog.all(onScreenOnly: true).first {
            $0.layer == 0 && $0.alpha > 0 && $0.bounds.width > Self.minimumVisibleSide && $0.bounds.height > Self.minimumVisibleSide && $0.bounds.contains(point)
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

/// Hands key status back when a gesture or a run of keys is done. Ending twice does nothing the second time.
final class KeyWindowScope: Sendable {
    static let none = KeyWindowScope(handback: nil)
    private let handback: (@Sendable () async -> Void)?
    private let spent = OSAllocatedUnfairLock(initialState: false)

    init(handback: (@Sendable () async -> Void)?) { self.handback = handback }

    func end() async {
        guard let handback, !spent.withLock({ (was: inout Bool) -> Bool in let before = was; was = true; return before }) else { return }
        await handback()
    }

    /// Runs `body`, then hands key back whether it returned or threw.
    func around<T: Sendable>(_ body: () async throws -> T) async throws -> T {
        do {
            let value = try await body()
            await end()
            return value
        } catch {
            await end()
            throw error
        }
    }
}

enum KeyPrimeResult: Sendable {
    case ready(KeyWindowScope)
    case refused(ComputerRefusal)
}

/// Makes one exact window its app's key window without activating the app, raising a window or touching the pointer. Every record goes to the
/// target process only; the user's front app receives nothing, so it keeps key focus.
protocol KeyWindowPriming: Sendable {
    /// Best effort before a pointer gesture: a hit-test on a background window needs AppKit to think the window is key. Never blocks a gesture on proof.
    func primeForPointer(pid: pid_t, window: Int) async -> KeyPrimeResult
    /// Before keys: they go to whichever window of the app is key, so the exact window must be proven key first, or nothing is sent.
    func primeForKeys(pid: pid_t, window: Int) async -> KeyPrimeResult
}

struct KeyFocusReading: Equatable, Sendable {
    var window: Int?
    var elementWindow: Int?

    func routes(to target: Int) -> Bool { window == target }

    /// A focused window with no focused element is an app that has never been active; it drops every key until primed.
    func settled(on target: Int) -> Bool { routes(to: target) && elementWindow != nil }
}

struct SkyLightKeyPriming: KeyWindowPriming {
    /// The app handles the records on its main thread, so a defocus needs time before the focus record or it is dropped (measured on LibreOffice).
    static let recordSettle = Duration.milliseconds(120)
    /// Longest wait for the app's focus to follow the records.
    static let focusWait = Duration.milliseconds(400)
    static let focusPoll = Duration.milliseconds(40)
    /// AppKit updates its active-window routing in this time after a focus record.
    static let pointerSettle = Duration.milliseconds(50)
    /// The records go out at most twice: the second pass catches an app that was still handling the first.
    static let keyAttempts = 2

    let ax: any ComputerAX
    let skyLight: SkyLightSymbols
    let windows: any ComputerWindows

    init(ax: any ComputerAX = SystemComputerAX(), skyLight: SkyLightSymbols = .system, windows: any ComputerWindows = SystemComputerWindows()) {
        self.ax = ax; self.skyLight = skyLight; self.windows = windows
    }

    func primeForPointer(pid: pid_t, window: Int) async -> KeyPrimeResult {
        guard skyLight.canPrimeKeyWindow, let target = UInt32(exactly: window) else { return .ready(.none) }
        let previous = await previousKeyWindow(excluding: pid)
        // Only the focus record: a defocus to the user's app would make their key window resign and drop their typing.
        guard let status = post([WindowServerRecord.focus(window: target, gaining: true)], window: target, pid: pid) else { return .ready(.none) }
        if status == WindowServerHealth.invalidConnection { return .refused(Self.invalidConnectionRefusal(pid: pid, window: window)) }
        try? await Task.sleep(for: Self.pointerSettle)
        return .ready(KeyWindowScope { [self] in
            _ = post([WindowServerRecord.focus(window: target, gaining: false)], window: target, pid: pid)
            guard let previous, let window = UInt32(exactly: previous.window) else { return }
            _ = post([WindowServerRecord.focus(window: window, gaining: true)], window: window, pid: previous.pid)
        })
    }

    func primeForKeys(pid: pid_t, window: Int) async -> KeyPrimeResult {
        let app = await ComputerBlocking.run { [ax] in ax.application(pid: pid) }
        var reading = await read(app)
        if reading.settled(on: window) { return .ready(.none) }
        guard skyLight.canPrimeKeyWindow, let target = UInt32(exactly: window) else { return .refused(Self.notKeyRefusal(window: window, reading: reading)) }
        let original = reading.window
        for _ in 0..<Self.keyAttempts {
            guard await postKeyRecords(pid: pid, current: reading.window.flatMap { UInt32(exactly: $0) }, target: target) else { break }
            reading = await waitForFocus(app, window: window)
            if reading.routes(to: window) {
                return .ready(KeyWindowScope { [self] in
                    guard let original, original != window, windows.frame(of: original)?.isOnScreen == true, let previous = UInt32(exactly: original) else { return }
                    _ = await postKeyRecords(pid: pid, current: target, target: previous)
                })
            }
        }
        return .refused(Self.notKeyRefusal(window: window, reading: reading))
    }

    // MARK: Pieces

    private func read(_ app: any ComputerElement) async -> KeyFocusReading {
        await ComputerBlocking.run {
            KeyFocusReading(window: app.element(kAXFocusedWindowAttribute)?.windowID,
                                   elementWindow: app.element(kAXFocusedUIElementAttribute)?.element(kAXWindowAttribute)?.windowID)
        }
    }

    private func waitForFocus(_ app: any ComputerElement, window: Int) async -> KeyFocusReading {
        try? await Task.sleep(for: Self.recordSettle)
        let deadline = ContinuousClock.now + Self.focusWait
        var reading = await read(app)
        while !reading.settled(on: window), ContinuousClock.now < deadline, !Task.isCancelled {
            try? await Task.sleep(for: Self.focusPoll)
            reading = await read(app)
        }
        return reading
    }

    /// Defocus the current key window, focus the target, then the make-key pair. Each record waits for the app to take the one before.
    private func postKeyRecords(pid: pid_t, current: UInt32?, target: UInt32) async -> Bool {
        var ok = true
        if let current {
            ok = post([WindowServerRecord.focus(window: current, gaining: false)], window: target, pid: pid) == 0
            try? await Task.sleep(for: Self.recordSettle)
        }
        ok = (post([WindowServerRecord.focus(window: target, gaining: true)], window: target, pid: pid) == 0) && ok
        try? await Task.sleep(for: Self.recordSettle)
        let pair = WindowServerRecord.makeKeyKinds.map { WindowServerRecord.makeKey(window: target, kind: $0) }
        return (post(pair, window: target, pid: pid) == 0) && ok
    }

    /// The last status, or nil when the process serial number or the SPI is missing.
    private func post(_ records: [[UInt8]], window: UInt32, pid: pid_t) -> Int32? {
        Self.send(records, window: window, pid: pid, skyLight: skyLight)
    }

    private static func send(_ records: [[UInt8]], window: UInt32, pid: pid_t, skyLight: SkyLightSymbols) -> Int32? {
        guard let psn = skyLight.serialNumber(window: window, pid: pid) else { return nil }
        var status: Int32?
        for record in records {
            status = skyLight.post(record: record, to: psn)
            if status != 0 { break }
        }
        return status
    }

    /// The key window of the app the user is in, so it can get key back. Nil when that is the target itself or cannot be read.
    private func previousKeyWindow(excluding pid: pid_t) async -> (pid: pid_t, window: Int)? {
        guard let front = skyLight.frontProcessPID() ?? NSWorkspace.shared.frontmostApplication?.processIdentifier, front != pid else { return nil }
        let ax = ax
        return await ComputerBlocking.run {
            ax.application(pid: front).element(kAXFocusedWindowAttribute)?.windowID.map { (front, $0) }
        }
    }

    static func notKeyRefusal(window: Int, reading: KeyFocusReading) -> ComputerRefusal {
        ComputerRefusal("window_not_key", "Window \(window) could not be confirmed as the app's key window (its focused window is \(reading.window.map(String.init) ?? "unknown"), "
            + "its focused element is in window \(reading.elementWindow.map(String.init) ?? "unknown")), so no keys were sent: they could have gone to another window of the same app. "
            + "Close the other window, or ask the user to bring this one forward.", next: "get_window_state")
    }

    static func invalidConnectionRefusal(pid: pid_t, window: Int) -> ComputerRefusal {
        ComputerRefusal("background_unavailable", "Background input is not available for pid \(pid): Rick's process has no valid WindowServer connection (status \(WindowServerHealth.invalidConnection)), so no-raise focus cannot work. Nothing was sent.",
                        ["reason": .string("windowserver_connection_invalid"), "pid": .int(Int(pid)), "window_id": .int(window)])
    }
}
