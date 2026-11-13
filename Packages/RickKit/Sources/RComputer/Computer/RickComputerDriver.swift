import CoreGraphics
import Foundation
import RChat

/// Carries a ready refusal out of a deep call. `RickComputerDriver.call` turns it back into the reply.
struct ComputerRefusal: Error, Sendable {
    let reply: JSONValue
    init(_ code: String, _ message: String, next: String? = nil, _ extra: [String: JSONValue] = [:]) {
        reply = ComputerReply.refusal(code, message, next: next, extra)
    }
    init(reply: JSONValue) { self.reply = reply }
}

/// The parts of the machine a read goes through, so a test can stand in for WindowServer and ScreenCaptureKit.
struct ComputerHost: Sendable {
    var windows: @Sendable () -> [WindowRecord] = { WindowCatalog.all() }
    /// A screenshot of a window, given its id and the longest side wanted (nil for the default, 0 for native).
    var capture: @Sendable (Int, Int?) async throws -> WindowShot = { try await WindowCapture.capture(windowID: $0, maxEdge: $1) }

    /// Rick's own Accessibility and Screen Recording grants.
    var permissions: @Sendable () -> ComputerPermissions = { .current }

    static let live = ComputerHost()
}

/// Computer use inside Rick's own process, serving the computer tool names and reply shapes (`content`, `structuredContent`, `isError`).
/// Reads and accessibility actions live here; synthetic input and browser access go through `input` and `dom`.
///
/// The actor owns the session state and runs in turn. Accessibility calls are synchronous IPC to other apps, so they run on their own
/// threads through `bounded` and never hold the actor, the main actor or the cooperative pool.
actor RickComputerDriver: DesktopDriverCalling {
    static let allowed: Set<String> = ["health_report", "check_permissions", "list_windows", "get_window_state", "launch_app",
        "click", "type_text", "set_value", "press_key", "hotkey", "invoke_menu", "scroll", "drag", "move_cursor", "verify_state", "end_session", "page",
        "get_browser_state", "browser_prepare", "browser_click", "browser_navigate"]

    /// The calls that act on an app, as opposed to reading it.
    private static let acts: Set<String> = ["click", "type_text", "set_value", "press_key", "hotkey", "invoke_menu", "scroll", "drag"]

    let ax: any ComputerAX
    nonisolated let input: any RickComputerInput
    nonisolated let dom: any RickWindowDOM
    let host: ComputerHost
    nonisolated let keyFocus: any KeyFocusGuarding
    var store = ComputerSessionStore()
    private var closed = false
    /// Whether this session paused the chat turn, which the end of the session lets go: unlike a delegated task, no later run would lift it.
    private var heldChat = false

    init(ax: any ComputerAX = SystemComputerAX(), input: any RickComputerInput = UnavailableComputerInput(), dom: any RickWindowDOM = UnavailableWindowDOM(),
         host: ComputerHost = .live, keyFocus: any KeyFocusGuarding = NoKeyFocusGuard()) {
        self.ax = ax; self.input = input; self.dom = dom; self.host = host; self.keyFocus = keyFocus
    }

    func call(_ name: String, _ arguments: [String: JSONValue]) async throws -> JSONValue {
        guard Self.allowed.contains(name) else { throw SoftFailure("This driver operation is not exposed by Rick.") }
        try Task.checkCancellation()
        guard !closed else { throw SoftFailure("Background computer session ended. Start a new turn.") }
        let args = ComputerArguments(arguments)
        TaskControl.shared.note(window: args.int("window_id"), pid: args.pid, for: TaskControl.task)
        let reply: JSONValue
        do { reply = try await dispatch(name, args) }
        catch let refusal as ComputerRefusal { reply = refusal.reply }
        if Self.acts.contains(name), reply["structuredContent"]?["delivery"]?["mode"]?.string == "background" { await input.backgroundActDone() }
        // The person's own hands are on the controls: a delegated task or the chat turn holds still instead of fighting them, and its next call waits for the hand-back.
        guard ComputerRefusal(reply: reply).tookOver, case let task = TaskControl.shared.holdKey(TaskControl.task), TaskControl.shared.pause(task, .hand) else { return reply }
        heldChat = heldChat || task == TaskControl.chat
        Self.resumeWhenQuiet(task)
        let typed = ["delivered_chars", "requested_chars"].compactMap { key in reply["structuredContent"]?[key].map { (key, $0) } }
        return ComputerReply.refusal("user_took_over", "The user used the keyboard or mouse, so this task is paused and nothing more was sent. Do not stop or ask: make your next call (look at the window) and it continues when the user hands control back.",
                                     next: "get_window_state", Dictionary(typed, uniquingKeysWith: { $1 }).merging(["reason": .string("user_took_over")]) { $1 })
    }

    /// Lifts a hold made by the person's hands once they have been off the keyboard and mouse for `TaskControl.handQuiet`. A Take over in the meantime upgrades the hold and ends this.
    private static func resumeWhenQuiet(_ task: TaskID) {
        Task.detached {
            while TaskControl.shared.hold(for: task)?.reason == .hand {
                try? await Task.sleep(for: .seconds(2))
                if HandIdle.current >= TaskControl.handQuiet, TaskControl.shared.hold(for: task)?.reason == .hand { TaskControl.shared.release(task) }
            }
        }
    }

    func close() async {
        closed = true
        store = ComputerSessionStore()
        if heldChat { TaskControl.shared.release(TaskControl.chat) }
        await input.finish()
    }

    private func dispatch(_ name: String, _ args: ComputerArguments) async throws -> JSONValue {
        switch name {
        case "end_session":
            store.end(args.session)
            return ComputerReply.success("Session \(args.session) ended.", ["session": .string(args.session), "active": .bool(false)])
        case "health_report": return try await healthReport(args)
        case "check_permissions": return try await checkPermissions(args)
        case "list_windows": return try await listWindows(args)
        case "get_window_state": return try await windowState(args)
        case "verify_state": return try await verifyState(args)
        case "launch_app": return try await launchApp(args)
        case "click": return try await click(args)
        case "set_value": return try await setValue(args)
        case "type_text": return try await typeText(args)
        case "invoke_menu": return try await invokeMenu(args)
        case "press_key": return try await input.pressKey(try request(name, args))
        case "hotkey":
            if let reply = try await selectAllText(args) { return reply }
            return try await input.hotkey(try request(name, args))
        case "scroll":
            if let reply = try await revealElement(args) { return reply }
            return try await input.scroll(try request(name, args))
        case "drag": return try await input.drag(try request(name, args))
        case "move_cursor": return try await input.moveCursor(try request(name, args))
        case "get_browser_state": return try await dom.browserState(try request(name, args))
        case "browser_prepare": return try await dom.browserPrepare(try request(name, args))
        case "browser_click": return try await dom.browserClick(try request(name, args))
        case "browser_navigate": return try await dom.browserNavigate(try request(name, args))
        case "page": return try await dom.page(try request(name, args))
        default: throw SoftFailure("This driver operation is not exposed by Rick.")
        }
    }

    /// Resolves the call's `element_token` and `capture_id` against this session, so a hook only ever sees a live target.
    /// Throws a refusal for a stale token or an unknown capture.
    func request(_ tool: String, _ args: ComputerArguments) throws -> ComputerInputRequest {
        var resolved: ResolvedElement?
        if let token = args.string("element_token") {
            switch store.resolve(token: token, session: args.session, pid: args.pid, window: args.int("window_id")) {
            case .element(let hit): resolved = hit
            case .refused(let reply): throw ComputerRefusal(reply: reply)
            }
        }
        var capture: ComputerCapture?
        if let id = args.string("capture_id") {
            guard let known = store.capture(id, session: args.session) else {
                throw ComputerRefusal("px_capture_unavailable", "capture_id \(id) is unknown or expired; call get_window_state and use the new capture_id.", next: "get_window_state")
            }
            capture = known
        }
        var target: ComputerInputTarget?
        if let pid = args.pid ?? resolved?.snapshot.pid ?? capture?.pid {
            target = ComputerInputTarget(pid: pid, windowID: args.int("window_id") ?? resolved?.snapshot.windowID ?? capture?.windowID, resolved: resolved, capture: capture)
        }
        return ComputerInputRequest(tool: tool, arguments: args, session: args.session, target: target)
    }
}

extension RickComputerDriver {
    /// The screen frame of a row token from any live read, in global screen points. Nil when the token is stale or its row has no position.
    func frame(ofToken token: String) -> CGRect? {
        guard case .element(let hit) = store.resolve(token: token, session: "") else { return nil }
        return hit.frame
    }

    /// The in-process driver with every route filled: pid-addressed input, DevTools for Rick's own browser, and key-focus protection.
    /// `cursor` is Rick's overlay cursor (`OverlayComputerCursor`, which is also its `motion`); without one nothing is drawn but every action still lands.
    static func native(cursor: any ComputerCursor = NoComputerCursor(), motion: (any ComputerMotion)? = nil, realPointer: @escaping @Sendable () async -> Bool = { ComputerPointerSetting.enabled() }) -> RickComputerDriver {
        RickComputerDriver(input: NativeComputerInput(cursor: cursor, realPointer: realPointer, motion: motion), dom: NativeWindowDOM(), keyFocus: KeyFocusGuard.shared)
    }
}
