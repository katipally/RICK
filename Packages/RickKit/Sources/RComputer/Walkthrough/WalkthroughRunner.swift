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

/// `click` is a real mouse press by the person, at a point in global Quartz coordinates.
public enum WalkthroughEvent: Sendable, Equatable { case change, next, stop, targetGone, click(CGPoint) }

/// `anchorNotFound`: a step's control is not in its app at all, so the run stopped before pointing at nothing.
public enum WalkthroughOutcome: Sendable, Equatable { case finished, stopped, targetGone, cancelled, anchorNotFound }

/// Everything a walkthrough touches outside itself, so the state machine runs against fakes. None of it can click or type.
@MainActor
public protocol WalkthroughStage: AnyObject {
    func locate(app: String, role: String, title: String) async -> ElementSighting?
    /// Whether the control is in the app's windows or menus, drawn or not, as a closed menu's items are. False only when it can be told that it is not there.
    func exists(app: String, role: String, title: String) async -> Bool
    /// Shows `spoken` and points at `sighting`, or only says it when the control is not on screen.
    func present(_ spoken: String, at sighting: ElementSighting?) async
    /// Starts reporting changes in `app`, replacing the watch of the step before.
    func watch(app: String, _ send: @escaping @MainActor @Sendable (WalkthroughEvent) -> Void)
    /// Removes drawings, speech and every observer. Safe to call twice.
    func finish()
}

extension WalkthroughStage {
    public func exists(app: String, role: String, title: String) async -> Bool { await locate(app: app, role: role, title: title) != nil }
}

/// Walks the person through steps they do themselves. A step ends only when its `expect` reads true after a change, or when they say next. O(steps x checks), one anchor read per check.
@MainActor
public final class WalkthroughRunner {
    public static private(set) var active: WalkthroughRunner?
    /// The step that ended the last run with `anchorNotFound`, until the next run starts.
    public static private(set) var lastMiss: (position: Int, step: WalkthroughStep)?
    /// The tool result for a step whose control is not in its app: a code, why nothing was pointed at, and the read that finds a real control.
    public static func anchorNotFound(_ step: WalkthroughStep) -> String {
        let role = step.anchor.role.isEmpty ? "control" : step.anchor.role
        return "anchor_not_found: no \(role) \"\(step.anchor.title.brief(60))\" is in \(step.anchor.app) or its menus, so Rick did not point at anything. Next: read the app's window with get_window_state, then plan the step from a control that is listed there."
    }
    /// `anchorNotFound` for the first step when its control is not in its app now, else nil: what a tool says before it starts a run. Later steps are left to the run, since the step before may open them.
    public static func preflight(_ steps: [WalkthroughStep], stage: any WalkthroughStage = ScreenWalkthrough()) async -> String? {
        guard let first = steps.first else { return nil }
        let anchor = first.anchor
        if await stage.locate(app: anchor.app, role: anchor.role, title: anchor.title) != nil { return nil }
        return await stage.exists(app: anchor.app, role: anchor.role, title: anchor.title) ? nil : anchorNotFound(first)
    }
    /// Longest a step after the first waits for its control to show, for the window the step before opened, and the gap between looks.
    static let anchorChecks = 4
    static let anchorPause = Duration.milliseconds(250)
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
        Self.lastMiss = nil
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
            let (sighting, exists) = await resolve(step.anchor, waiting: position > 0)
            guard sighting != nil || exists else {
                Self.lastMiss = (position, step)
                await stage.present(Self.missing(step), at: nil)
                return .anchorNotFound
            }
            await stage.present(sighting == nil ? Self.fallback(step) : step.instruction, at: sighting)
            // An expectation on the step's own control can already hold when the step is shown, so it counts only after a real action: it lapses and returns, or the control's value or focus changes.
            let start = Self.targetsAnchor(step) ? sighting : nil
            var armed = start == nil || !Self.satisfied(step.expect, start)
            var done = false
            wait: for await event in events {
                switch event {
                case .next: done = true
                case .stop: return .stopped
                case .targetGone: return .targetGone
                case .change, .click:
                    var pressed = false
                    if case .click(let point) = event {
                        // Pressing the step's own control is doing the step, whatever the model expected of it; the press lands before the next step is drawn.
                        if Self.pressDoesStep(step, start: sighting) {
                            let live = await stage.locate(app: step.anchor.app, role: step.anchor.role, title: step.anchor.title)
                            pressed = [sighting?.frame, live?.frame].contains { $0?.contains(point) == true }
                        }
                        try? await Task.sleep(for: WalkthroughWatch.clickSettle)
                    } else { changePending = false }
                    if pressed { done = true; break }
                    let seen = await observe(step.expect, step.anchor)
                    guard Self.satisfied(step.expect, seen) else { armed = true; break }
                    done = armed || seen?.value != start?.value || seen?.focused != start?.focused
                }
                if done { break wait }
            }
            if !done { return .cancelled }
        }
        return .finished
    }

    /// The control as it shows now, and whether it is in the app at all. With `waiting` it is looked for a few times, since the step before may be opening it.
    /// A control that is in the app but not drawn, such as a closed menu's item, is `exists` with no sighting.
    func resolve(_ anchor: WalkthroughAnchor, waiting: Bool) async -> (sighting: ElementSighting?, exists: Bool) {
        var looks = waiting ? Self.anchorChecks : 1
        while true {
            if let sighting = await stage.locate(app: anchor.app, role: anchor.role, title: anchor.title) { return (sighting, true) }
            let exists = await stage.exists(app: anchor.app, role: anchor.role, title: anchor.title)
            looks -= 1
            if exists || looks <= 0 { return (nil, exists) }
            try? await Task.sleep(for: Self.anchorPause)
        }
    }

    private func observe(_ expect: WalkthroughExpect, _ anchor: WalkthroughAnchor) async -> ElementSighting? {
        await stage.locate(app: anchor.app, role: expect.role ?? anchor.role, title: expect.title ?? anchor.title)
    }

    static func satisfied(_ expect: WalkthroughExpect, _ seen: ElementSighting?) -> Bool {
        switch expect.condition {
        case .appears: return seen != nil
        case .gone: return seen == nil
        case .focused: return seen?.focused == true
        case .valueContains: return seen?.value.folded.contains(expect.text.folded) == true
        }
    }

    /// A press on the anchor finishes a step that is about the anchor, except one waiting for a value the press alone cannot type into a text field.
    private static func pressDoesStep(_ step: WalkthroughStep, start: ElementSighting?) -> Bool {
        targetsAnchor(step) && (step.expect.condition != .valueContains || satisfied(step.expect, start) || !takesText(step.anchor.role))
    }

    private static func takesText(_ role: String) -> Bool {
        ["text", "field", "combo", "search"].contains { role.folded.contains($0) }
    }

    private static func targetsAnchor(_ step: WalkthroughStep) -> Bool {
        (step.expect.role ?? step.anchor.role) == step.anchor.role && (step.expect.title ?? step.anchor.title) == step.anchor.title
    }

    static func missing(_ step: WalkthroughStep) -> String {
        String(localized: "I can't find \(step.anchor.title) in \(step.anchor.app), so I'm stopping here.", bundle: .module, comment: "Spoken when a walkthrough step's control is not in its app at all and the walkthrough ends")
    }

    static func fallback(_ step: WalkthroughStep) -> String {
        let place = String(localized: "I can't see \(step.anchor.title) in \(step.anchor.app) right now. Look for it there and I'll wait for you.", bundle: .module, comment: "Spoken when a walkthrough step's control is not on screen")
        return step.instruction + " " + place
    }
}

/// The live stage: the board and Rick's agent cursor for pointing, `say` for speech, and a `WalkthroughWatch` for changes.
@MainActor
public final class ScreenWalkthrough: WalkthroughStage {
    /// Latest to speak, so a run that ends late never silences the run that replaced it.
    private static var speaker: ScreenWalkthrough?
    /// Longest step text drawn; the whole step is still spoken.
    static let inkLimit = 160
    private let inkID = "walkthrough-" + UUID().uuidString
    private let say: (@MainActor @Sendable (String) async -> Void)?
    private let stopSpeech: (@MainActor @Sendable () -> Void)?
    private let draw: @MainActor ([BoardItem]) -> Void
    private let glide: @MainActor (CGPoint) -> Void
    private var watcher: WalkthroughWatch?
    private var linesSpeaking = 0

    public convenience init(say: (@MainActor @Sendable (String) async -> Void)? = nil, stopSpeech: (@MainActor @Sendable () -> Void)? = nil) {
        self.init(say: say, stopSpeech: stopSpeech, draw: { Board.shared.draw($0) }, glide: { AgentPointer.shared.glide(to: $0) })
    }

    init(say: (@MainActor @Sendable (String) async -> Void)?, stopSpeech: (@MainActor @Sendable () -> Void)?, draw: @escaping @MainActor ([BoardItem]) -> Void, glide: @escaping @MainActor (CGPoint) -> Void) {
        self.say = say; self.stopSpeech = stopSpeech; self.draw = draw; self.glide = glide
    }

    public func locate(app: String, role: String, title: String) async -> ElementSighting? { await ScreenLocator.locate(app: app, role: role, title: title) }

    public func exists(app: String, role: String, title: String) async -> Bool { await ScreenLocator.exists(app: app, role: role, title: title) }

    public func present(_ spoken: String, at sighting: ElementSighting?) async {
        let shown = spoken.brief(Self.inkLimit)
        let ink = sighting.map { BoardItem(id: inkID, kind: .box, anchor: Self.anchor(of: $0), text: shown) } ?? BoardItem(id: inkID, kind: .label, anchor: .screen, text: shown)
        ShowTell.eraseInk()
        draw([ink])
        if let frame = sighting?.frame { glide(CGPoint(x: frame.midX, y: frame.midY)) }
        Self.speaker = self
        // Speech runs beside the walk: a press during a long step must advance it at once, not after the last word.
        if linesSpeaking > 0 { stopSpeech?() }
        if let say {
            linesSpeaking += 1
            Task { await say(spoken); linesSpeaking -= 1 }
        }
    }

    /// Follows the control when it came from the accessibility tree, so a moved or resized window keeps the box on it; a fixed rect otherwise.
    private static func anchor(of sighting: ElementSighting) -> BoardAnchor {
        guard let element = sighting.element else { return .rect(sighting.frame) }
        let read: @Sendable () async -> CGRect? = { ((try? await bounded(0.3) { element.node().frame }) ?? nil).flatMap { $0.isEmpty ? nil : $0 } }
        return .element(ElementFollow(frame: sighting.frame, locate: read))
    }

    public func watch(app: String, _ send: @escaping @MainActor @Sendable (WalkthroughEvent) -> Void) {
        watcher?.stop()
        watcher = WalkthroughWatch(app: app, send: send)
    }

    public func finish() {
        watcher?.stop()
        watcher = nil
        Board.shared.clear([inkID])
        ShowTell.eraseInk()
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
        let own = ProcessInfo.processInfo.processIdentifier
        monitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { [send] event in
            // Rick's own driver posts clicks too; only the person's presses count.
            if event.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID) == Int64(own) { return }
            let point = event.cgEvent?.location ?? .zero
            Task { @MainActor in send(.click(point)) }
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
