import AppKit
import ApplicationServices
import Foundation

/// The control a step is about, found again by app, role and title on every step. No frame is ever stored.
public struct WalkthroughAnchor: Sendable, Equatable {
    public var app: String
    public var role: String
    public var title: String
    public init(app: String, role: String, title: String) { self.app = app; self.role = role; self.title = title }
}

/// What must be true on screen for a step to count as done. Role and title default to the anchor's.
public struct WalkthroughExpect: Sendable, Equatable {
    public enum Condition: String, Sendable, CaseIterable { case appears, gone, focused, valueContains }
    public var condition: Condition
    public var role: String?
    public var title: String?
    public var text: String
    public init(condition: Condition, role: String? = nil, title: String? = nil, text: String = "") { self.condition = condition; self.role = role; self.title = title; self.text = text }
}

public struct WalkthroughStep: Sendable, Equatable {
    public var instruction: String
    public var anchor: WalkthroughAnchor
    public var expect: WalkthroughExpect
    public init(instruction: String, anchor: WalkthroughAnchor, expect: WalkthroughExpect) { self.instruction = instruction; self.anchor = anchor; self.expect = expect }
}

public enum WalkthroughEvent: Sendable, Equatable { case change, next, stop, targetGone }

public enum WalkthroughOutcome: Sendable, Equatable { case finished, stopped, targetGone, cancelled }

/// Everything a walkthrough touches outside itself, so the state machine runs against fakes. None of it can click or type.
@MainActor
public protocol WalkthroughStage: AnyObject {
    func locate(app: String, role: String, title: String) async -> ElementSighting?
    /// Shows `spoken` and points at `sighting`, or only says it when the control is not on screen.
    func present(_ spoken: String, at sighting: ElementSighting?) async
    /// Starts reporting changes in `app`, replacing the watch of the step before.
    func watch(app: String, _ send: @escaping @MainActor @Sendable (WalkthroughEvent) -> Void)
    /// Removes drawings, speech and every observer. Safe to call twice.
    func finish()
}

/// Walks the person through steps they do themselves. A step ends only when its `expect` reads true after a change, or when they say next. O(steps x checks), one anchor read per check.
@MainActor
public final class WalkthroughRunner {
    public static private(set) var active: WalkthroughRunner?
    public static func stopActive() { active?.send(.stop) }

    public let steps: [WalkthroughStep]
    public private(set) var index = 0
    public private(set) var outcome: WalkthroughOutcome?
    private let stage: any WalkthroughStage
    private let events: AsyncStream<WalkthroughEvent>
    private let feed: AsyncStream<WalkthroughEvent>.Continuation
    private var changePending = false

    public init(steps: [WalkthroughStep], stage: any WalkthroughStage) {
        self.steps = steps
        self.stage = stage
        (events, feed) = AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(16))
    }

    /// At most one `.change` waits in the stream, so a flood of them cannot push a `.stop` or `.next` out of the buffer.
    public func send(_ event: WalkthroughEvent) {
        if case .change = event {
            guard !changePending else { return }
            changePending = true
        }
        feed.yield(event)
    }

    public func cancel() { feed.finish() }

    public func run() async -> WalkthroughOutcome {
        Self.active?.cancel()
        Self.active = self
        let result = await withTaskCancellationHandler { await walk() } onCancel: { Task { @MainActor in self.cancel() } }
        stage.finish()
        feed.finish()
        if Self.active === self { Self.active = nil }
        outcome = result
        return result
    }

    private func walk() async -> WalkthroughOutcome {
        for (position, step) in steps.enumerated() {
            index = position
            stage.watch(app: step.anchor.app) { [weak self] in self?.send($0) }
            let sighting = await stage.locate(app: step.anchor.app, role: step.anchor.role, title: step.anchor.title)
            await stage.present(sighting == nil ? Self.fallback(step) : step.instruction, at: sighting)
            var done = false
            wait: for await event in events {
                switch event {
                case .next: done = true
                case .stop: return .stopped
                case .targetGone: return .targetGone
                case .change: changePending = false; done = await holds(step.expect, step.anchor)
                }
                if done { break wait }
            }
            if !done { return .cancelled }
        }
        return .finished
    }

    private func holds(_ expect: WalkthroughExpect, _ anchor: WalkthroughAnchor) async -> Bool {
        let seen = await stage.locate(app: anchor.app, role: expect.role ?? anchor.role, title: expect.title ?? anchor.title)
        switch expect.condition {
        case .appears: return seen != nil
        case .gone: return seen == nil
        case .focused: return seen?.focused == true
        case .valueContains: return seen?.value.folded.contains(expect.text.folded) == true
        }
    }

    static func fallback(_ step: WalkthroughStep) -> String {
        let place = String(localized: "I can't see \(step.anchor.title) in \(step.anchor.app) right now. Look for it there and I'll wait for you.", bundle: .module, comment: "Spoken when a walkthrough step's control is not on screen")
        return step.instruction + " " + place
    }
}

/// The live stage: the board for pointing, `say` for speech, and a `WalkthroughWatch` for changes.
@MainActor
public final class ScreenWalkthrough: WalkthroughStage {
    /// Latest to speak, so a run that ends late never silences the run that replaced it.
    private static var speaker: ScreenWalkthrough?
    private let inkID = "walkthrough-" + UUID().uuidString
    private let say: (@MainActor @Sendable (String) async -> Void)?
    private let stopSpeech: (@MainActor @Sendable () -> Void)?
    private var watcher: WalkthroughWatch?

    public init(say: (@MainActor @Sendable (String) async -> Void)? = nil, stopSpeech: (@MainActor @Sendable () -> Void)? = nil) { self.say = say; self.stopSpeech = stopSpeech }

    public func locate(app: String, role: String, title: String) async -> ElementSighting? { await ScreenLocator.locate(app: app, role: role, title: title) }

    public func present(_ spoken: String, at sighting: ElementSighting?) async {
        let ink = sighting.map { BoardItem(id: inkID, kind: .arrow, anchor: .rect($0.frame), text: spoken) } ?? BoardItem(id: inkID, kind: .label, anchor: .screen, text: spoken)
        _ = Board.shared.draw([ink])
        Self.speaker = self
        await say?(spoken)
    }

    public func watch(app: String, _ send: @escaping @MainActor @Sendable (WalkthroughEvent) -> Void) {
        watcher?.stop()
        watcher = WalkthroughWatch(app: app, send: send)
    }

    public func finish() {
        watcher?.stop()
        watcher = nil
        Board.shared.clear([inkID])
        if Self.speaker === self { Self.speaker = nil; stopSpeech?() }
    }
}

/// Reports that something in an app may have changed, by every route there is. It says nothing about what changed: the runner checks `expect`.
@MainActor
final class WalkthroughWatch {
    static let pollInterval = Duration.milliseconds(500)
    static let clickSettle = Duration.milliseconds(250)
    private static let notifications = [kAXValueChangedNotification, kAXFocusedUIElementChangedNotification, kAXMenuItemSelectedNotification, kAXWindowCreatedNotification, kAXSelectedChildrenChangedNotification]
    private let send: @MainActor @Sendable (WalkthroughEvent) -> Void
    private var observer: AXObserver?
    private var monitor: Any?
    private var poll: Task<Void, Never>?
    private var cleanups: [() -> Void] = []

    init(app: String, send: @escaping @MainActor @Sendable (WalkthroughEvent) -> Void) {
        self.send = send
        let running = NSWorkspace.shared.runningApplications.first { $0.localizedName?.folded == app.folded && !$0.isTerminated }
        var observed = false
        if let running { observed = attach(running.processIdentifier) }
        // Chromium and Electron answer an accessibility observer for little or nothing, so they are polled.
        if !observed || running.map(Self.isWebShell) == true {
            poll = Task { [send] in
                while !Task.isCancelled {
                    try? await Task.sleep(for: Self.pollInterval)
                    if !Task.isCancelled { send(.change) }
                }
            }
        }
        monitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [send] _ in
            Task { @MainActor in
                try? await Task.sleep(for: Self.clickSettle)
                send(.change)
            }
        }
        if let running { watchQuit(of: running.processIdentifier) }
        let center = NotificationCenter.default
        let quit = center.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [send] _ in MainActor.assumeIsolated { send(.stop) } }
        cleanups.append { center.removeObserver(quit) }
    }

    func stop() {
        poll?.cancel()
        poll = nil
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        if let observer { CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes) }
        observer = nil
        cleanups.forEach { $0() }
        cleanups = []
    }

    private func attach(_ pid: pid_t) -> Bool {
        var created: AXObserver?
        guard AXObserverCreate(pid, Self.callback, &created) == .success, let made = created else { return false }
        let element = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(element, 0.5)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        let added = Self.notifications.map { AXObserverAddNotification(made, element, $0 as CFString, refcon) }
        guard added.contains(.success) else { return false }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(made), .commonModes)
        observer = made
        return true
    }

    private func watchQuit(of pid: pid_t) {
        let center = NSWorkspace.shared.notificationCenter
        let token = center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [send] note in
            guard (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier == pid else { return }
            MainActor.assumeIsolated { send(.targetGone) }
        }
        cleanups.append { center.removeObserver(token) }
    }

    private static let callback: AXObserverCallback = { _, _, _, refcon in
        guard let refcon else { return }
        let watch = Unmanaged<WalkthroughWatch>.fromOpaque(refcon).takeUnretainedValue()
        MainActor.assumeIsolated { watch.send(.change) }
    }

    private static func isWebShell(_ app: NSRunningApplication) -> Bool {
        guard let frameworks = app.bundleURL?.appendingPathComponent("Contents/Frameworks"),
              let names = try? FileManager.default.contentsOfDirectory(atPath: frameworks.path) else { return false }
        return names.contains { $0.hasPrefix("Electron Framework") || $0.contains("Chrome") || $0.contains("Chromium") }
    }
}
