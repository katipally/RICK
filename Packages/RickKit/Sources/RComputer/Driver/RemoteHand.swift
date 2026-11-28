import AppKit
import Carbon.HIToolbox
import RChat

/// The iPhone's hand on this Mac. Every call runs through the driver after the checks that keep it out of a locked screen, a secure field, a sensitive app and Rick's own windows,
/// and marks the screen changed, so a turn that read it earlier reads it again before it acts. Points are global, in points, from the top left of the main display.
@MainActor
public enum RemoteHand {
    public enum Target: Sendable, Equatable {
        /// A task's window: input goes to its process and stays out of the real pointer and focus unless a modifier needs the window in front.
        case window(TaskControl.Target)
        /// The display: input moves the real pointer and goes to the frontmost app.
        case display
    }

    public enum Refusal: Error, Sendable {
        case locked, secureInput, sensitive, gone, outside, failed

        public var reason: String {
            switch self {
            case .locked: String(localized: "The Mac is locked.", bundle: .module)
            case .secureInput: String(localized: "A password field has the keyboard, so Rick will not type.", bundle: .module)
            case .sensitive: String(localized: "That app is private, so Rick will not touch it.", bundle: .module)
            case .gone: String(localized: "That window is gone.", bundle: .module)
            case .outside: String(localized: "That point is outside the window.", bundle: .module)
            case .failed: String(localized: "That did not land.", bundle: .module)
            }
        }
    }

    /// The driver keeps pixel input to a window tied to the session that last read it (`snapshot_store.rs` `screenshot_context`), so the phone has a session of its own.
    /// The driver never revives an ended session name, so each end takes a new label (as `AgentPointer` does).
    private static var episode = 0
    private static var sessionUsed = false
    private static var session: String { episode == 0 ? "iphone" : "iphone-\(episode)" }

    /// What the last screenshot of a window said: its size in points, the pixels the driver delivered, and the display's backing scale. A window-local pixel is `points * pixels / size`.
    private struct Frame {
        let target: TaskControl.Target
        let points: CGSize, pixels: CGSize
        let backing: Double
    }

    private static var primed: Frame?

    public static var isLocked: Bool { (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false }

    /// While the iPhone holds control, the person's own keyboard or mouse calls `onHand`. False without Input Monitoring, when nothing can watch.
    @discardableResult
    public static func watchHand(_ onHand: @escaping @Sendable () -> Void) -> Bool { Takeover.shared.watchRemote(onHand) }

    public static func stopWatchingHand() { Takeover.shared.unwatchRemote() }

    /// The iPhone let go: its driver session ends, which hides its cursor and returns the focus a modified click took, and its screenshot is forgotten.
    public static func end() {
        primed = nil
        guard sessionUsed else { return }
        sessionUsed = false
        let ended = session
        episode += 1
        Task { _ = try? await DriverHost.shared.call(name: "end_session", arguments: .object(["session": .string(ended)])) }
    }

    /// `button` is "left" or "right". A modified click needs the window in front, so it goes foreground.
    public static func click(at point: CGPoint, button: String, count: Int, modifiers: [String], in target: Target) async throws {
        try await call("click", target, [("x", "y", point)], foreground: !modifiers.isEmpty,
                       ["button": .string(button), "count": .number(Double(count)), "modifier": .array(modifiers.map(JSONValue.string))])
    }

    public static func drag(from start: CGPoint, to end: CGPoint, modifiers: [String], in target: Target) async throws {
        try await call("drag", target, [("from_x", "from_y", start), ("to_x", "to_y", end)], foreground: !modifiers.isEmpty, ["modifier": .array(modifiers.map(JSONValue.string))])
    }

    /// `direction` is up, down, left or right; `amount` is wheel notches.
    public static func scroll(at point: CGPoint, direction: String, amount: Int, in target: Target) async throws {
        try await call("scroll", target, [("x", "y", point)], ["direction": .string(direction), "amount": .number(Double(amount))])
    }

    public static func type(_ text: String, in target: Target) async throws {
        try await call("type_text", target, [], ["text": .string(text)])
    }

    public static func press(_ key: String, modifiers: [String], in target: Target) async throws {
        try await call("press_key", target, [], ["key": .string(key), "modifiers": .array(modifiers.map(JSONValue.string))])
    }

    /// `keys` are the modifiers then one key.
    public static func hotkey(_ keys: [String], in target: Target) async throws {
        try await call("hotkey", target, [], ["keys": .array(keys.map(JSONValue.string))])
    }

    /// Sends one driver call. `points` are global; a window target gets them as pixels of the screenshot the driver last delivered for that window to the phone's session (`prime`), the display
    /// as pixels of the main display's capture (points times its backing scale). A call with no points is keyboard input.
    private static func call(_ tool: String, _ target: Target, _ points: [(x: String, y: String, at: CGPoint)], foreground: Bool = false, _ extra: [String: JSONValue]) async throws {
        var bounds: CGRect?
        if points.isEmpty { bounds = try vet(target, at: nil) } else { for point in points { bounds = try vet(target, at: point.at) } }
        var result: JSONValue
        switch target {
        case .window(let task):
            var frame: Frame?
            if let bounds, !points.isEmpty { frame = try await primedFrame(of: task, bounds) }
            func send() async throws -> JSONValue {
                var arguments = extra
                arguments["pid"] = .number(Double(task.pid))
                arguments["window_id"] = .number(Double(task.windowID))
                arguments["delivery_mode"] = .string(foreground ? "foreground" : "background")
                arguments["session"] = .string(session)
                sessionUsed = true
                if let frame, let origin = bounds?.origin {
                    for point in points {
                        arguments[point.x] = .number((point.at.x - origin.x) * frame.pixels.width / frame.points.width)
                        arguments[point.y] = .number((point.at.y - origin.y) * frame.pixels.height / frame.points.height)
                    }
                }
                return try await DriverHost.shared.call(name: tool, arguments: .object(arguments))
            }
            result = try await send()
            if frame != nil, DriverRender.fields(of: result)["error_code"]?.string == "screenshot_context_missing" {
                frame = try await prime(task)
                result = try await send()
            }
        case .display:
            var arguments = extra
            arguments["scope"] = .string("desktop")
            arguments["delivery_mode"] = .string("foreground")
            let scale = pixelsPerPoint(of: CGMainDisplayID())
            for point in points {
                arguments[point.x] = .number(point.at.x * scale)
                arguments[point.y] = .number(point.at.y * scale)
            }
            result = try await DriverHost.shared.call(name: tool, arguments: .object(arguments))
        }
        Takeover.shared.noteRemoteInput()
        guard DriverRender.succeeded(result) else { throw Refusal.failed }
    }

    /// The last screenshot's frame when it still fits the window's live size and display, else a fresh one.
    private static func primedFrame(of task: TaskControl.Target, _ bounds: CGRect) async throws -> Frame {
        if let primed, primed.target == task, abs(primed.points.width - bounds.width) < 0.5, abs(primed.points.height - bounds.height) < 0.5,
           primed.backing == max(1, pixelsPerPoint(at: CGPoint(x: bounds.midX, y: bounds.midY)).rounded()) { return primed }
        return try await prime(task)
    }

    /// Reads the window's screenshot into the phone's session, as the agent's own read does: the driver refuses window pixels until its session has one (`snapshot_store.rs` `screenshot_scale`),
    /// and reads the pixels it is then given as that image's, scaled back to native by the image's downscale. `include_accessibility_tree: false` leaves any tokens alone, and no `display_only`,
    /// which would leave the frame unset (`get_window_state.rs`).
    private static func prime(_ task: TaskControl.Target) async throws -> Frame {
        sessionUsed = true
        let result = try await DriverHost.shared.call(name: "get_window_state", arguments: .object([
            "pid": .number(Double(task.pid)), "window_id": .number(Double(task.windowID)), "include_accessibility_tree": .bool(false), "session": .string(session),
        ]))
        func number(_ value: JSONValue?) -> Double? { if case .number(let number)? = value, number > 0 { number } else { nil } }
        guard DriverRender.succeeded(result), let state = result["structuredContent"], let pixelsWide = number(state["screenshot_width"]), let pixelsHigh = number(state["screenshot_height"]),
              let width = number(state["window_bounds"]?["width"]), let height = number(state["window_bounds"]?["height"]), let backing = number(state["screenshot_scale"]) else { throw Refusal.failed }
        let frame = Frame(target: task, points: CGSize(width: width, height: height), pixels: CGSize(width: pixelsWide, height: pixelsHigh), backing: backing)
        primed = frame
        return frame
    }

    /// Throws unless input may go to `target` at `point`, or to its keyboard focus when nil. Returns a window target's live bounds. O(windows).
    private static func vet(_ target: Target, at point: CGPoint?) throws -> CGRect? {
        guard !isLocked else { throw Refusal.locked }
        if point == nil, IsSecureEventInputEnabled() { throw Refusal.secureInput }
        let record: WindowRecord?
        switch target {
        case .window(let task):
            guard let found = WindowCatalog.window(id: task.windowID), found.pid == task.pid else { throw Refusal.gone }
            guard point.map(found.bounds.contains) ?? true else { throw Refusal.outside }
            record = found
        case .display:
            record = point.flatMap { point in WindowCatalog.all(onScreenOnly: true).filter { $0.layer == 0 && $0.bounds.contains(point) }.max { $0.zIndex < $1.zIndex } }
        }
        let owner: (pid: pid_t, name: String, title: String?)? = if let record {
            (record.pid, record.appName, record.title.isEmpty ? nil : record.title)
        } else if point == nil {
            NSWorkspace.shared.frontmostApplication.map { ($0.processIdentifier, $0.localizedName ?? "", nil) }
        } else {
            nil
        }
        if let owner, LiveWindow.refusal(pid: owner.pid, ownPID: ProcessInfo.processInfo.processIdentifier, bundleID: NSRunningApplication(processIdentifier: owner.pid)?.bundleIdentifier ?? "", name: owner.name, title: owner.title) != nil {
            throw Refusal.sensitive
        }
        return record?.bounds
    }

    private static func pixelsPerPoint(at point: CGPoint) -> Double {
        var display = CGDirectDisplayID(), count: UInt32 = 0
        return pixelsPerPoint(of: CGGetDisplaysWithPoint(point, 1, &display, &count) == .success && count > 0 ? display : CGMainDisplayID())
    }

    private static func pixelsPerPoint(of display: CGDirectDisplayID) -> Double {
        guard let mode = CGDisplayCopyDisplayMode(display), mode.width > 0 else { return 1 }
        return Double(mode.pixelWidth) / Double(mode.width)
    }
}
