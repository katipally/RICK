import ApplicationServices
import CoreGraphics
import Foundation

/// Where synthetic events go. The only way out is to one process, so no event can reach the global HID queue, the user's pointer or the front app.
protocol PidEventSink: Sendable {
    func post(_ event: CGEvent, to pid: pid_t, authenticated: Bool) -> EventRoute
}

struct SkyLightEventSink: PidEventSink {
    var skyLight: SkyLightSymbols = .system
    func post(_ event: CGEvent, to pid: pid_t, authenticated: Bool) -> EventRoute { skyLight.post(event, to: pid, authenticated: authenticated) }
}

/// Keys, clicks, scrolls, drags and the pointer, posted to one process without activating it, raising a window or moving the real pointer.
/// What cannot be done that way is refused with a reason; nothing falls back to the foreground.
struct NativeComputerInput: RickComputerInput {
    /// Down to up, and between keys. Chromium drops a key whose up arrives before the page's handler ran.
    static let keyGap = Duration.milliseconds(8)
    static let defaultTypeDelay = 30
    static let maxTypeDelay = 200
    static let maxTypedCharacters = 4000
    /// A run of typing never holds the app longer than this; a longer text is refused with the chunk size that fits.
    static let typingBudget = Duration.seconds(60)
    static let scrollKeyGap = Duration.milliseconds(50)
    static let wheelPrimeGap = Duration.milliseconds(12)
    /// After a pixel click focuses a field and before the first character.
    static let focusSettle = Duration.milliseconds(50)
    static let defaultDragDuration = 500
    static let maxDragDuration = 10_000
    static let defaultDragSteps = 20
    static let defaultScrollAmount = 3
    static let foregroundNext = "the user can allow the app to come forward"

    let sink: any PidEventSink
    let windows: any ComputerWindows
    let priming: any KeyWindowPriming
    let focusGuard: any KeyFocusGuarding
    let cursor: any ComputerCursor
    let skyLight: SkyLightSymbols
    let pause: @Sendable (Duration) async throws -> Void

    init(sink: any PidEventSink = SkyLightEventSink(), windows: any ComputerWindows = SystemComputerWindows(), priming: any KeyWindowPriming = SkyLightKeyPriming(),
         focusGuard: any KeyFocusGuarding = KeyFocusGuard.shared, cursor: any ComputerCursor = NoComputerCursor(), skyLight: SkyLightSymbols = .system,
         pause: @escaping @Sendable (Duration) async throws -> Void = { if $0 > .zero { try await Task.sleep(for: $0) } }) {
        self.sink = sink; self.windows = windows; self.priming = priming; self.focusGuard = focusGuard
        self.cursor = cursor; self.skyLight = skyLight; self.pause = pause
    }

    // MARK: Keys

    func pressKey(_ request: ComputerInputRequest) async throws -> JSONValue {
        try await attempt {
            let args = request.arguments
            guard let key = args.string("key"), !key.isEmpty else { throw ComputerRefusal("invalid_argument", "press_key needs a key.") }
            let chord = try ComputerKeys.chord(key: key, modifiers: args.strings("modifiers") ?? [])
            let sent = try await sendKeys(request, [chord])
            return ComputerReply.action("Pressed \(key) on pid \(sent.pid).", effect: "unverifiable", route: "cgevent", sent.extra)
        }
    }

    func hotkey(_ request: ComputerInputRequest) async throws -> JSONValue {
        try await attempt {
            let chord = try ComputerKeys.chord(keys: request.arguments.strings("keys") ?? [])
            let sent = try await sendKeys(request, [chord])
            let shown = (request.arguments.strings("keys") ?? []).joined(separator: "+")
            return ComputerReply.action("Pressed \(shown) on pid \(sent.pid). Read the window before sending it again.", effect: "unverifiable", route: "cgevent", sent.extra)
        }
    }

    func typeText(_ request: ComputerInputRequest) async throws -> JSONValue {
        try await attempt {
            let args = request.arguments
            guard let text = args.string("text"), !text.isEmpty, text.count <= Self.maxTypedCharacters else {
                throw ComputerRefusal("invalid_argument", "type_text needs text of 1 to \(Self.maxTypedCharacters) characters.")
            }
            let delay = min(max(args.int("delay_ms") ?? Self.defaultTypeDelay, 0), Self.maxTypeDelay)
            try Self.checkTypingBudget(characters: text.count, delay: delay)
            try rejectForeground(args)
            let target = try keyboardTarget(request)
            // A pixel target takes focus with a real click first, the way a person would; an element takes it through Accessibility.
            if args.double("x") != nil, args.double("y") != nil { _ = try await performClick(request) }
            else { try await focusElement(request) }
            try await pause(Self.focusSettle)
            let sent = try await withKeyContext(request, target: target) { poster in
                for character in text {
                    try await typeCharacter(character, poster)
                    try await pause(.milliseconds(delay))
                }
            }
            return ComputerReply.action("Typed \(text.count) character(s) with \(delay)ms delay.", effect: "unverifiable", route: "cgevent",
                                        sent.extra.merging(["delivered_chars": .int(text.count)]) { $1 })
        }
    }

    /// Estimated time of `characters` at `delay`: two key gaps and the pause for each.
    static func checkTypingBudget(characters: Int, delay: Int) throws {
        let perCharacter = keyGap * 2 + .milliseconds(delay)
        guard perCharacter * characters > typingBudget else { return }
        let chunk = max(Int(typingBudget / perCharacter), 1)
        throw ComputerRefusal("invalid_argument", "Typing \(characters) characters at \(delay)ms each would hold the app longer than \(typingBudget.components.seconds) seconds. Retry in chunks of at most \(chunk) characters.",
                              ["max_chunk_chars": .int(chunk), "delivered_chars": .int(0)])
    }

    private func typeCharacter(_ character: Character, _ poster: EventPoster) async throws {
        let control = ComputerKeys.controlKey(for: character)
        // A character is a Unicode payload on key code 0, with no flags: Chrome reads the flags to infer modifier state, and an uppercase letter
        // would otherwise arrive as shift-e and leak the modifier into the next one.
        try await tap(code: control ?? 0, flags: [], text: control == nil ? String(character) : nil, poster)
    }

    private func tap(code: CGKeyCode, flags: CGEventFlags, text: String? = nil, _ poster: EventPoster) async throws {
        try poster.key(code, down: true, flags: flags, text: text)
        do { try await pause(Self.keyGap) } catch {
            try? poster.key(code, down: false, flags: flags, text: text)
            throw error
        }
        try poster.key(code, down: false, flags: flags, text: text)
        try await pause(Self.keyGap)
    }

    private struct KeysSent { var pid: pid_t; var extra: [String: JSONValue] }

    private func sendKeys(_ request: ComputerInputRequest, _ chords: [ComputerKeyChord]) async throws -> KeysSent {
        try rejectForeground(request.arguments)
        let target = try keyboardTarget(request)
        try await focusElement(request)
        return try await withKeyContext(request, target: target) { poster in
            for chord in chords { try await tap(code: chord.code, flags: chord.flags, poster) }
        }
    }

    /// Runs `body` with the target app's key status proven for the exact window, and the user's key focus guarded against a menu the keys open.
    private func withKeyContext(_ request: ComputerInputRequest, target: ComputerInputTarget, _ body: (EventPoster) async throws -> Void) async throws -> KeysSent {
        let frame = try target.windowID.map { try liveFrame(of: $0, pid: target.pid) }
        if let frame { await cursor.glide(to: request.target?.resolved?.frame.map { CGPoint(x: $0.midX, y: $0.midY) } ?? CGPoint(x: frame.bounds.midX, y: frame.bounds.midY)) }
        let lease = await focusGuard.protect(target.pid)
        defer { lease?.end() }
        var scope = KeyWindowScope.none
        if let window = target.windowID {
            switch await priming.primeForKeys(pid: target.pid, window: window) {
            case .ready(let primed): scope = primed
            case .refused(let refusal): throw refusal
            }
        }
        let poster = try EventPoster(sink: sink, skyLight: skyLight, pid: target.pid, window: target.windowID ?? 0)
        try await scope.around { try await body(poster) }
        return KeysSent(pid: target.pid, extra: poster.evidence)
    }

    private func keyboardTarget(_ request: ComputerInputRequest) throws -> ComputerInputTarget {
        guard let target = request.target else { throw ComputerRefusal("invalid_argument", "\(request.tool) needs a pid or an element_token.") }
        return target
    }

    /// The element named by `element_token` takes keyboard focus first. Web content can acknowledge the write without moving the page's real
    /// first responder, so focus is read back and a key is only sent if it landed.
    private func focusElement(_ request: ComputerInputRequest) async throws {
        guard let element = request.target?.element else { return }
        let focused = await ComputerBlocking.run {
            element.write(kAXFocusedAttribute, flag: true) == .done && element.text(kAXFocusedAttribute) == "1"
        }
        guard focused else {
            throw ComputerRefusal("target_focus_unconfirmed", "The element did not confirm keyboard focus, so no keys were sent: they could have gone to another control. Read the window again, or click the field first.", next: "get_window_state")
        }
    }

    // MARK: Pointer

    func click(_ request: ComputerInputRequest) async throws -> JSONValue { try await attempt { try await performClick(request) } }

    private func performClick(_ request: ComputerInputRequest) async throws -> JSONValue {
        try rejectForeground(request.arguments)
        let aim = try aimAtPoint(request)
        let count = min(max(request.arguments.int("count") ?? 1, 1), PointerPlans.maxClickPairs)
        let modifiers = try request.arguments.strings("modifier").map { try Self.modifiers($0) } ?? []
        await cursor.glide(to: aim.point)
        await cursor.pulse()
        let poster = try EventPoster(sink: sink, skyLight: skyLight, pid: aim.pid, window: aim.window)
        try await withPointerContext(aim) { try await hold(modifiers, poster) { try await play(PointerPlans.click(at: aim.point, count: count), poster) } }
        let label = count > 1 ? "double click" : "click"
        return ComputerReply.action("Posted \(label) to pid \(aim.pid) window \(aim.window) at screen (\(Int(aim.point.x)), \(Int(aim.point.y))) (background: routed to the window's pid, pointer not moved, window not raised; not driver-verified, confirm with a screenshot).",
                                    effect: "unverifiable", route: "cgevent", poster.evidence.merging(["path": .string("cgevent"), "verified": .bool(false)]) { $1 })
    }

    func drag(_ request: ComputerInputRequest) async throws -> JSONValue {
        try await attempt {
            let args = request.arguments
            try rejectForeground(args)
            guard let fromX = args.double("from_x"), let fromY = args.double("from_y"), let toX = args.double("to_x"), let toY = args.double("to_y") else {
                throw ComputerRefusal("invalid_argument", "drag needs from_x, from_y, to_x and to_y in window pixels.")
            }
            guard (args.string("button") ?? "left") == "left" else { throw ComputerRefusal("invalid_argument", "Only the left button can drag in the background.") }
            let window = try resolveWindow(request)
            let pixels = try pixelFrame(request, window)
            let start = pixels.screenPoint(x: fromX, y: fromY), end = pixels.screenPoint(x: toX, y: toY)
            for point in [start, end] where !window.frame.bounds.contains(point) {
                throw ComputerRefusal("point_outside_window", "The drag leaves window \(window.id), so nothing was sent.", next: "get_window_state")
            }
            let duration = min(max(args.int("duration_ms") ?? Self.defaultDragDuration, 0), Self.maxDragDuration)
            let steps = args.int("steps") ?? Self.defaultDragSteps
            let modifiers = try args.strings("modifier").map { try Self.modifiers($0) } ?? []
            let aim = PointerAim(pid: window.pid, window: window.id, frame: window.frame, point: start)
            await cursor.glide(to: start)
            await cursor.pulse()
            let poster = try EventPoster(sink: sink, skyLight: skyLight, pid: aim.pid, window: aim.window)
            let before = windows.draggingWindows(of: aim.pid)
            var session = false
            try await withPointerContext(aim) {
                try await hold(modifiers, poster) {
                    session = try await play(PointerPlans.drag(from: start, to: end, steps: steps, duration: .milliseconds(duration)), poster, observe: { step in
                        await cursor.place(at: step.point)
                    }, shouldStop: {
                        !windows.draggingWindows(of: aim.pid).isSubset(of: before)
                    })
                }
            }
            await cursor.pulse()
            if session {
                // macOS tracks drag and drop with the hardware pointer, so a background drop cannot land where it was aimed.
                return ComputerReply.failure("The background drag in pid \(aim.pid) window \(aim.window) started a macOS drag-and-drop session (reordering a list, moving a file, dragging page content). macOS tracks those with the real pointer, so the drop did not land at the requested point and the gesture was released at once. Look for a route that is not a drag, such as a Move Up button, a menu item, a keyboard shortcut or cut and paste.",
                                             ["code": .string("background_unavailable"), "reason": .string("drag_and_drop_session"), "effect": .string("no_drop"), "event_kind": .string("mouse_drag")])
            }
            return ComputerReply.action("Posted drag to pid \(aim.pid) window \(aim.window) from screen (\(Int(start.x)), \(Int(start.y))) to (\(Int(end.x)), \(Int(end.y))) in \(duration)ms / \(steps) steps (background: pointer not moved, window not raised; not driver-verified, confirm with a screenshot).",
                                        effect: "unverifiable", route: "cgevent", poster.evidence.merging(["path": .string("cgevent"), "verified": .bool(false)]) { $1 })
        }
    }

    func scroll(_ request: ComputerInputRequest) async throws -> JSONValue {
        try await attempt {
            let args = request.arguments
            try rejectForeground(args)
            let direction = (args.string("direction") ?? "").lowercased()
            let page = args.string("by") == "page"
            guard let wheel = PointerPlans.wheel(direction: direction, page: page) else {
                throw ComputerRefusal("invalid_argument", "scroll needs a direction: up, down, left or right.")
            }
            let amount = min(max(args.int("amount") ?? Self.defaultScrollAmount, 1), PointerPlans.maxNotches)
            let by = page ? "page" : "line"
            if args.double("x") != nil || request.target?.resolved != nil {
                let aim = try aimAtPoint(request)
                await cursor.glide(to: aim.point)
                let poster = try EventPoster(sink: sink, skyLight: skyLight, pid: aim.pid, window: aim.window)
                try await withPointerContext(aim) { try await wheelNotches(wheel, amount, at: aim.point, poster) }
                return ComputerReply.action("Sent \(direction) scroll by \(by) × \(amount) via pixel wheel at screen (\(Int(aim.point.x)), \(Int(aim.point.y))) (background; not driver-verified, confirm with a screenshot).",
                                            effect: "unverifiable", route: "cgevent", poster.evidence.merging(["path": .string("cgevent"), "verified": .bool(false)]) { $1 })
            }
            // Without a point there is no wheel target; the focused scroller takes arrow or page keys, as a person would use them.
            let key = ["down": page ? "pagedown" : "down", "up": page ? "pageup" : "up", "left": "left", "right": "right"][direction] ?? "down"
            let chord = try ComputerKeys.chord(key: key, modifiers: [])
            let target = try keyboardTarget(request)
            let sent = try await withKeyContext(request, target: target) { poster in
                for _ in 0..<amount {
                    try await tap(code: chord.code, flags: chord.flags, poster)
                    try await pause(Self.scrollKeyGap)
                }
            }
            return ComputerReply.action("Sent \(direction) scroll by \(by) × \(amount) via keystroke (background; not driver-verified, confirm with a screenshot).",
                                        effect: "unverifiable", route: "key_events", sent.extra.merging(["path": .string("key_events"), "verified": .bool(false)]) { $1 })
        }
    }

    func moveCursor(_ request: ComputerInputRequest) async throws -> JSONValue {
        try await attempt {
            let args = request.arguments
            guard args.string("scope") != "desktop" else {
                throw ComputerRefusal("background_unavailable", "Moving the real pointer is not available: Rick leaves the user's pointer alone. The agent cursor moves with a window target or screen points.",
                                      ["reason": .string("real_pointer_not_moved")])
            }
            guard let x = args.double("x"), let y = args.double("y") else { throw ComputerRefusal("invalid_argument", "move_cursor needs x and y.") }
            guard request.target != nil else {
                let point = CGPoint(x: x, y: y)
                await cursor.glide(to: point)
                return ComputerReply.success("Agent cursor moved to (\(Int(x)), \(Int(y))).", ["x": .number(x), "y": .number(y), "effect": .string("unverifiable")])
            }
            let window = try resolveWindow(request)
            let point = try pixelFrame(request, window).screenPoint(x: x, y: y)
            guard window.frame.bounds.contains(point) else { throw ComputerRefusal("point_outside_window", "(\(Int(x)), \(Int(y))) is outside window \(window.id), so nothing was sent.", next: "get_window_state") }
            await cursor.glide(to: point)
            // A mouse move to the one process: hover states update in apps that track the event stream, and the real pointer stays put.
            let poster = try EventPoster(sink: sink, skyLight: skyLight, pid: window.pid, window: window.id)
            try poster.mouse(PointerStep(kind: .move, point: point, phase: 2, clickState: 0))
            return ComputerReply.action("Moved the agent cursor to window pixel (\(Int(x)), \(Int(y))) in window \(window.id) and posted a mouse move to pid \(window.pid).",
                                        effect: "unverifiable", route: "cgevent", poster.evidence)
        }
    }

    // MARK: Gestures

    private func withPointerContext(_ aim: PointerAim, _ body: () async throws -> Void) async throws {
        let lease = await focusGuard.protect(aim.pid)
        defer { lease?.end() }
        switch await priming.primeForPointer(pid: aim.pid, window: aim.window) {
        case .refused(let refusal): throw refusal
        case .ready(let scope): try await scope.around(body)
        }
    }

    /// Posts `steps` in order. The release always follows a press, even when the task is cancelled halfway, so the target never keeps a button held.
    /// Returns whether `shouldStop` ended the gesture early, in which case the release went out where the gesture stood.
    @discardableResult
    private func play(_ steps: [PointerStep], _ poster: EventPoster, observe: (PointerStep) async -> Void = { _ in },
                      shouldStop: () -> Bool = { false }) async throws -> Bool {
        var held: PointerStep?
        var stoppedAt: CGPoint?
        do {
            for var step in steps {
                if let stoppedAt {
                    if step.kind == .drag { continue }
                    if step.kind == .up, !step.primer { step.point = stoppedAt }
                }
                try poster.mouse(step)
                if step.kind == .down, !step.primer { held = step }
                if step.kind == .up, !step.primer { held = nil }
                if (step.kind == .down || step.kind == .drag), !step.primer { await observe(step) }
                try await pause(step.delayAfter)
                if step.kind == .drag, stoppedAt == nil, shouldStop() { stoppedAt = step.point }
            }
        } catch {
            if var release = held {
                release.kind = .up
                try? poster.mouse(release)
            }
            throw error
        }
        return stoppedAt != nil
    }

    private func wheelNotches(_ wheel: (vertical: Int32, horizontal: Int32), _ amount: Int, at point: CGPoint, _ poster: EventPoster) async throws {
        // A stamped move first: a background window keeps a stale hit-test location, and a nested scroller would get the wheel nowhere.
        try poster.mouse(PointerStep(kind: .move, point: point, phase: 2, clickState: 0))
        try await pause(Self.wheelPrimeGap)
        for _ in 0..<amount {
            try poster.wheel(vertical: wheel.vertical, horizontal: wheel.horizontal, at: point)
            try await pause(PointerPlans.wheelGap)
        }
    }

    /// Holds modifier keys, in order, around a gesture and releases them in reverse even when it fails. Mouse flags alone are not a modifier state
    /// every AppKit host reads (Finder's collection views), so the real key transitions go to the same process.
    private func hold(_ modifiers: [ComputerModifier], _ poster: EventPoster, _ gesture: () async throws -> Void) async throws {
        var flags = CGEventFlags()
        var pressed: [ComputerModifier] = []
        func release() { for modifier in pressed.reversed() { flags.remove(modifier.flag); try? poster.key(modifier.code, down: false, flags: flags, text: nil) } }
        do {
            for modifier in modifiers where !pressed.contains(modifier) {
                flags.insert(modifier.flag)
                try poster.key(modifier.code, down: true, flags: flags, text: nil)
                pressed.append(modifier)
                try await pause(Self.keyGap)
            }
            poster.flags = flags
            try await gesture()
        } catch {
            release()
            throw error
        }
        release()
    }

    static func modifiers(_ names: [String]) throws -> [ComputerModifier] {
        try names.map { name in
            guard let modifier = ComputerKeys.modifier(name) else { throw ComputerRefusal("invalid_argument", "Unknown modifier \"\(name)\". Use cmd, shift, option, ctrl or fn.") }
            return modifier
        }
    }

    // MARK: Aim

    struct PointerAim: Sendable {
        let pid: pid_t
        let window: Int
        let frame: ComputerWindowFrame
        let point: CGPoint
    }

    struct ResolvedWindow: Sendable {
        let pid: pid_t
        let id: Int
        let frame: ComputerWindowFrame
    }

    /// The live window a call is addressed to. A window that closed, belongs to another process (a sandboxed app's panel service) or is not on screen
    /// is refused, because the point would land on whatever is there now.
    private func resolveWindow(_ request: ComputerInputRequest) throws -> ResolvedWindow {
        guard let target = request.target else { throw ComputerRefusal("invalid_argument", "\(request.tool) needs a pid and window_id, or an element_token.") }
        guard let window = target.windowID else {
            throw ComputerRefusal("window_id_required", "A background \(request.tool) is addressed to one exact window. Read window_id from list_windows or get_window_state and retry.", next: "list_windows")
        }
        return ResolvedWindow(pid: target.pid, id: window, frame: try liveFrame(of: window, pid: target.pid))
    }

    private func liveFrame(of window: Int, pid: pid_t) throws -> ComputerWindowFrame {
        guard let frame = windows.frame(of: window), frame.bounds.width > 0, frame.bounds.height > 0 else {
            throw ComputerRefusal("px_window_not_found", "window_id \(window) has no live frame, so nothing was sent. Call list_windows for a current window_id, then read it again with get_window_state.", next: "list_windows")
        }
        guard frame.pid == pid else {
            throw ComputerRefusal("window_target_not_found", "window_id \(window) belongs to another process than pid \(pid) (a panel service, for a sandboxed app's Open or Save panel), so nothing was sent.", next: "list_windows")
        }
        guard frame.isOnScreen else {
            throw ComputerRefusal("background_unavailable", "window_id \(window) is not on screen (minimized, hidden or on another Space), so input cannot reach it without bringing it forward.", ["reason": .string("window_not_on_screen")])
        }
        return frame
    }

    private func pixelFrame(_ request: ComputerInputRequest, _ window: ResolvedWindow) throws -> PixelFrame {
        guard let capture = request.target?.capture else {
            throw ComputerRefusal("px_capture_unavailable", "A pixel \(request.tool) needs the capture_id of a screenshot of this window: call get_window_state with a screenshot and use its capture_id.", next: "get_window_state")
        }
        guard capture.windowID == window.id else {
            throw ComputerRefusal("px_capture_unavailable", "capture_id belongs to window \(capture.windowID), not window \(window.id).", next: "get_window_state")
        }
        do { return try PixelFrame(live: window.frame.bounds, capture: capture.pixelSize, captured: capture.bounds) }
        catch PixelFrame.Failure.resized(let captured, let now) {
            throw ComputerRefusal("px_frame_mismatch", "window_id \(window.id) is \(Int(now.width))x\(Int(now.height)) points now but its screenshot was taken at \(Int(captured.width))x\(Int(captured.height)). The pixels no longer describe one frame, so nothing was sent.", next: "get_window_state")
        }
        catch { throw ComputerRefusal("px_window_not_found", "window_id \(window.id) has no usable frame, so nothing was sent.", next: "list_windows") }
    }

    /// An element's center, or a screenshot pixel mapped to screen points.
    private func aimAtPoint(_ request: ComputerInputRequest) throws -> PointerAim {
        let window = try resolveWindow(request)
        if let resolved = request.target?.resolved {
            guard let rect = resolved.frame, rect.width > 0, rect.height > 0 else {
                throw ComputerRefusal("element_bounds_unavailable", "The element has no on-screen bounds, so it cannot be clicked in the background.", next: "get_window_state")
            }
            return PointerAim(pid: window.pid, window: window.id, frame: window.frame, point: CGPoint(x: rect.midX, y: rect.midY))
        }
        guard let x = request.arguments.double("x"), let y = request.arguments.double("y") else {
            throw ComputerRefusal("invalid_argument", "\(request.tool) needs an element_token, or x and y with a capture_id.")
        }
        let point = try pixelFrame(request, window).screenPoint(x: x, y: y)
        guard window.frame.bounds.contains(point) else {
            throw ComputerRefusal("point_outside_window", "(\(Int(x)), \(Int(y))) is outside window \(window.id), so nothing was sent.", next: "get_window_state")
        }
        return PointerAim(pid: window.pid, window: window.id, frame: window.frame, point: point)
    }

    // MARK: Refusals

    private func rejectForeground(_ args: ComputerArguments) throws {
        guard args.string("delivery_mode") == "foreground" else { return }
        throw ComputerRefusal("foreground_unavailable", "Rick's computer driver never brings an app forward or moves the real pointer, so a foreground delivery is not available. Nothing was sent. Use the app's accessibility route, a keyboard route, or ask the user to do this step.",
                              ["reason": .string("foreground_not_supported")])
    }

    /// Refusals become the reply a call to the helper would have returned; cancellation and other errors pass through.
    private func attempt(_ body: () async throws -> JSONValue) async throws -> JSONValue {
        do { return try await body() }
        catch let refusal as ComputerRefusal { return refusal.reply }
        catch let error as ComputerKeyError { return ComputerRefusal("invalid_argument", error.message).reply }
    }
}
