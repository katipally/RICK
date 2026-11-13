import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import RHome

public enum DemoRecordingError: LocalizedError {
    case accessibility
    public var errorDescription: String? { String(localized: "Rick needs Accessibility to watch what you do. Allow it in System Settings, then start again.", bundle: .module) }
}

/// Watches the person do a task so Rick can write it down: apps brought forward, clicks with the control's role and name, menu choices, typed text, shortcuts and addresses.
/// Password fields, password managers and banking apps are skipped, and so is anything that looks like a key or code. Nothing leaves this Mac and nothing is stored until the person saves a skill.
@MainActor
public final class DemoRecorder {
    public nonisolated static let maxSteps = 300

    public private(set) var steps: [DemoStep] = []
    public private(set) var isRecording = false
    public private(set) var reachedLimit = false
    /// Called after every change to `steps` or `isRecording`.
    public var onChange: (@MainActor () -> Void)?

    /// Typing is seen only with Input Monitoring. Without it the demo still records apps, clicks, menus and addresses.
    public var capturesTyping: Bool { CGPreflightListenEventAccess() }

    private let sensitive: SensitiveAppList
    private var monitor: Any?
    private var activation: NSObjectProtocol?
    private var ticker: Task<Void, Never>?
    private var worker: Task<Void, Never>?
    private var feed: AsyncStream<Raw>.Continuation?
    private var nextID = 1
    /// Changes on every start and cancel, so a worker that outlives its recording cannot add to the next one.
    private var generation = 0

    public init(extraSensitiveApps: [String] = []) { sensitive = SensitiveAppList(extra: extraSensitiveApps) }

    public func start() throws {
        guard !isRecording else { return }
        guard AXIsProcessTrusted() else { throw DemoRecordingError.accessibility }
        steps = []; reachedLimit = false; nextID = 1; generation += 1
        let current = generation
        let (events, feed) = AsyncStream.makeStream(of: Raw.self, bufferingPolicy: .bufferingNewest(256))
        self.feed = feed
        monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .keyDown], handler: Self.handler(feed))
        activation = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
            feed.yield(.activated(DemoApp(note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)))
        }
        ticker = Task { while !Task.isCancelled { try? await Task.sleep(for: .seconds(1)); feed.yield(.tick(DemoApp(NSWorkspace.shared.frontmostApplication))) } }
        let (policy, own) = (sensitive, Bundle.main.bundleIdentifier ?? "")
        worker = Task.detached(priority: .utility) { [weak self] in
            let recorder = self
            await Self.consume(events, sensitive: policy, own: own) { kind in await recorder?.append(kind, generation: current) }
        }
        feed.yield(.activated(DemoApp(NSWorkspace.shared.frontmostApplication)))
        isRecording = true
        onChange?()
    }

    /// Ends the recording and returns what it saw, after the last typed text has been closed.
    @discardableResult
    public func stop() async -> [DemoStep] {
        guard isRecording else { return steps }
        detach()
        await worker?.value
        worker = nil
        isRecording = false
        onChange?()
        return steps
    }

    /// Ends the recording and throws away what it saw. Safe at any moment, including when nothing records.
    public func cancel() {
        detach()
        worker?.cancel()
        worker = nil
        generation += 1
        steps = []
        isRecording = false
        onChange?()
    }

    private func detach() {
        monitor.map(NSEvent.removeMonitor)
        monitor = nil
        activation.map(NSWorkspace.shared.notificationCenter.removeObserver)
        activation = nil
        ticker?.cancel()
        ticker = nil
        feed?.finish()
        feed = nil
    }

    private func append(_ kind: DemoStep.Kind, generation: Int) {
        guard generation == self.generation, isRecording, !reachedLimit, steps.last?.kind != kind else { return }
        steps.append(DemoStep(id: nextID, kind: kind))
        nextID += 1
        if steps.count >= Self.maxSteps { reachedLimit = true; detach() }
        onChange?()
    }

    // MARK: Events

    struct Press: Sendable {
        let characters: String
        let base: String
        let code: UInt16
        let flags: NSEvent.ModifierFlags
    }

    enum Raw: Sendable {
        case activated(DemoApp?)
        case click(CGPoint, DemoApp?)
        case key(Press, DemoApp?)
        case tick(DemoApp?)
    }

    private nonisolated static func handler(_ feed: AsyncStream<Raw>.Continuation) -> @Sendable (NSEvent) -> Void {
        { event in
            let front = DemoApp(NSWorkspace.shared.frontmostApplication)
            switch event.type {
            case .keyDown:
                feed.yield(.key(Press(characters: event.characters ?? "", base: event.charactersIgnoringModifiers ?? "", code: event.keyCode, flags: event.modifierFlags), front))
            default:
                // The pointer in the same top-left coordinates Accessibility uses.
                if let point = CGEvent(source: nil)?.location { feed.yield(.click(point, front)) }
            }
        }
    }

    private struct Run {
        var app: String
        var field: String
        var capture: Bool
        var text = ""
        var lastKey = Date.now
        var checked = Date.now
    }

    private nonisolated static let keyNames: [UInt16: String] = [36: "Return", 76: "Return", 48: "Tab", 53: "Escape", 49: "Space", 51: "Delete", 117: "Forward Delete"]

    /// Turns raw events into steps, in order, off the main actor. O(events); Accessibility calls are bounded at half a second each.
    nonisolated static func consume(_ events: AsyncStream<Raw>, sensitive: SensitiveAppList, own: String, reads: DemoReads = .system, emit: @Sendable (DemoStep.Kind) async -> Void) async {
        var run: Run?
        var lastApp = "", lastURL = ""
        /// Whether the front browser page's host names a bank, wallet or password manager; nil while the page is unknown, which fails closed for typing.
        var pageSensitive: Bool?

        func hides(_ app: DemoApp?) -> Bool {
            guard let app else { return false }
            return app.bundleID == own || sensitive.covers(bundleID: app.bundleID, name: app.name) || (DemoAX.isBrowser(app.bundleID) && pageSensitive == true)
        }
        func flush() async {
            guard let finished = run else { return }
            run = nil
            if !finished.capture { await emit(.uncaptured(app: finished.app, field: finished.field)) }
            else if SecretGuard.looksSecret(finished.text) { await emit(.secret(app: finished.app, field: finished.field)) }
            else if !finished.text.isEmpty { await emit(.type(app: finished.app, text: String(finished.text.prefix(500)), field: finished.field)) }
        }

        for await event in events {
            switch event {
            case .activated(let app):
                await flush()
                pageSensitive = nil
                guard let app, !hides(app), app.name != lastApp else { continue }
                lastApp = app.name
                await emit(.open(app: app.name))
            case .click(let point, _):
                await flush()
                guard let hit = try? await bounded(0.5, { reads.hit(point) }), let app = hit.app, !hides(app) else { continue }
                switch hit.landed {
                case .nothing: continue
                case .control(let role, let title): await emit(.click(app: app.name, role: role, title: title))
                case .menu(let path): await emit(.menu(app: app.name, path: path))
                }
            case .key(let press, let app):
                guard let app, !hides(app) else { await flush(); continue }
                let held = press.flags.intersection([.command, .control])
                if !held.isEmpty || keyNames[press.code].map({ $0 != "Space" && $0 != "Delete" }) == true {
                    await flush()
                    let combo = Self.combo(press)
                    if combo != "⌘Escape" { await emit(.key(app: app.name, combo: combo)) }
                    continue
                }
                if press.code == 51 {
                    if run?.capture == true, run?.text.isEmpty == false { run?.text.removeLast() }
                    continue
                }
                guard let scalar = press.characters.unicodeScalars.first, scalar.value >= 32, !(0xF700...0xF8FF).contains(scalar.value) else { await flush(); continue }
                if run?.app != app.name { await flush() }
                if run == nil || Date.now.timeIntervalSince(run?.checked ?? .now) > 0.5 {
                    let focus = (try? await bounded(0.5, { reads.focus() })) ?? DemoFocus(capturable: false, label: "")
                    let capture = focus.capturable && (!DemoAX.isBrowser(app.bundleID) || pageSensitive != nil)
                    if run == nil { run = Run(app: app.name, field: focus.label, capture: capture) } else { run?.capture = capture; run?.checked = .now }
                }
                if run?.capture == true { run?.text += press.characters }
                run?.lastKey = .now
            case .tick(let app):
                if let open = run, Date.now.timeIntervalSince(open.lastKey) > 1.5 { await flush() }
                guard let app, DemoAX.isBrowser(app.bundleID), !sensitive.covers(bundleID: app.bundleID, name: app.name), app.bundleID != own else { pageSensitive = nil; continue }
                let address = (try? await bounded(0.5, { reads.pageAddress(app.pid) })) ?? nil
                pageSensitive = address.flatMap { URL(string: $0)?.host }.map { sensitive.covers(bundleID: "", name: $0) }
                guard let address, !hides(app), address != lastURL else { continue }
                lastURL = address
                await emit(.visit(app: app.name, url: address))
            }
        }
        await flush()
    }

    private nonisolated static func combo(_ press: Press) -> String {
        let flags = press.flags
        let key = keyNames[press.code] ?? press.base.uppercased()
        return (flags.contains(.control) ? "⌃" : "") + (flags.contains(.option) ? "⌥" : "") + (flags.contains(.shift) ? "⇧" : "") + (flags.contains(.command) ? "⌘" : "") + key
    }
}
