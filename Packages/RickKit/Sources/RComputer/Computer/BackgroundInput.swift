import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import RChat

/// Where synthetic events go. The only way out is to one process, so no event can reach the global HID queue, the user's pointer or the front app.
protocol PidEventSink: Sendable {
    func post(_ event: CGEvent, to pid: pid_t, authenticated: Bool) -> EventRoute
}

struct SkyLightEventSink: PidEventSink {
    var skyLight: SkyLightSymbols = .system
    func post(_ event: CGEvent, to pid: pid_t, authenticated: Bool) -> EventRoute { skyLight.post(event, to: pid, authenticated: authenticated) }
}

/// Keys, clicks, scrolls, drags and the pointer, posted to one process without activating it, raising a window or moving the real pointer.
/// A call whose `delivery_mode` is `foreground` instead brings the target forward and drives it with the user's own pointer and keyboard, when the setting allows,
/// and leaves the pointer where it ended. What cannot be done either way is refused with a reason; the caller decides when to ask for the foreground.
struct NativeComputerInput: RickComputerInput {
    /// Down to up, and between keys. Chromium drops a key whose up arrives before the page's handler ran.
    static let keyGap = Duration.milliseconds(8)
    static let defaultTypeDelay = 30
    static let maxTypeDelay = 200
    static let maxTypedCharacters = 4000
    /// A run of typing never holds the app longer than this; a longer text is refused with the chunk size that fits. At about 150 words a minute that is
    /// roughly 1,200 characters.
    static let typingBudget = Duration.seconds(120)
    /// Most characters typed between checks that the app is still in front. The first character of each word is checked too.
    static let typingChunk = 8
    /// A wait longer than this is cut into slices, so the user taking over is noticed within a slice.
    static let watchSlice = Duration.milliseconds(100)
    /// Modifier down to its key, when the key is a chord's.
    static let modifierLead = Duration.milliseconds(30)
    static let chordHold = Duration.milliseconds(50)
    static let scrollKeyGap = Duration.milliseconds(50)
    static let wheelPrimeGap = Duration.milliseconds(12)
    /// After a pixel click focuses a field and before the first character.
    static let focusSettle = Duration.milliseconds(50)
    static let defaultDragDuration = 500
    static let maxDragDuration = 10_000
    static let defaultDragSteps = 20
    static let defaultScrollAmount = 3
    /// Text of at least this many characters is pasted when the real keyboard types it, since a long run of keys holds the user's app for seconds.
    static let pasteThreshold = 40
    /// After Command-V and before the pasteboard is given back, so the app has read it.
    static let pasteSettle = Duration.milliseconds(150)

    let sink: any PidEventSink
    let windows: any ComputerWindows
    let priming: any KeyWindowPriming
    let focusGuard: any KeyFocusGuarding
    let cursor: any ComputerCursor
    let skyLight: SkyLightSymbols
    let real: any RealPointerHost
    let realPointer: @Sendable () async -> Bool
    let layouts: any KeyboardLayoutProvider
    /// The takeover watch of the whole session, shared by every real gesture and run of keys.
    let session: TakeoverSession
    let clipboard: any ClipboardHost
    let menus: any MenuKeyPressing
    /// Shows the agent cursor along each planned path. Defaults to placing `cursor` sample by sample.
    let motion: any ComputerMotion
    let trail = CursorTrail()
    let pause: @Sendable (Duration) async throws -> Void

    init(sink: any PidEventSink = SkyLightEventSink(), windows: any ComputerWindows = SystemComputerWindows(), priming: any KeyWindowPriming = SkyLightKeyPriming(),
         focusGuard: any KeyFocusGuarding = KeyFocusGuard.shared, cursor: any ComputerCursor = NoComputerCursor(), skyLight: SkyLightSymbols = .system,
         real: any RealPointerHost = SystemRealPointerHost(), realPointer: @escaping @Sendable () async -> Bool = { ComputerPointerSetting.enabled() },
         layouts: any KeyboardLayoutProvider = SystemKeyboardLayouts(), takeover: any UserInputMonitor = SystemUserInputMonitor(), clipboard: any ClipboardHost = SystemClipboard(), menus: any MenuKeyPressing = AXMenuKeyPress(),
         motion: (any ComputerMotion)? = nil, pause: @escaping @Sendable (Duration) async throws -> Void = { if $0 > .zero { try await Task.sleep(for: $0) } }) {
        self.sink = sink; self.windows = windows; self.priming = priming; self.focusGuard = focusGuard
        self.cursor = cursor; self.skyLight = skyLight; self.real = real; self.realPointer = realPointer; self.pause = pause
        self.layouts = layouts; self.session = TakeoverSession(monitor: takeover); self.clipboard = clipboard; self.menus = menus
        self.motion = motion ?? CursorPlacingMotion(cursor: cursor, pause: pause)
    }

    // MARK: Keys

    func pressKey(_ request: ComputerInputRequest) async throws -> JSONValue {
        try await attempt {
            let args = request.arguments
            guard let key = args.string("key"), !key.isEmpty else { throw ComputerRefusal("invalid_argument", "press_key needs a key.") }
            let layout = await layouts.keymap(ascii: true)
            let chord = try ComputerKeys.chord(key: key, modifiers: args.strings("modifiers") ?? [], layout: layout)
            let sent = try await sendKeys(request, [chord], equivalent: MenuKeyEquivalent(key: key, modifiers: args.strings("modifiers") ?? []))
            return ComputerReply.action("Pressed \(key) on pid \(sent.pid).", effect: "unverifiable", route: sent.route, sent.extra)
        }
    }

    func hotkey(_ request: ComputerInputRequest) async throws -> JSONValue {
        try await attempt {
            let chord = try ComputerKeys.chord(keys: request.arguments.strings("keys") ?? [], layout: await layouts.keymap(ascii: true))
            let sent = try await sendKeys(request, [chord], equivalent: MenuKeyEquivalent(keys: request.arguments.strings("keys") ?? []))
            let shown = (request.arguments.strings("keys") ?? []).joined(separator: "+")
            return ComputerReply.action("Pressed \(shown) on pid \(sent.pid). Read the window before sending it again.", effect: "unverifiable", route: sent.route, sent.extra)
        }
    }

    func typeText(_ request: ComputerInputRequest) async throws -> JSONValue {
        try await attempt {
            let args = request.arguments
            guard let text = args.string("text"), !text.isEmpty, text.count <= Self.maxTypedCharacters else {
                throw ComputerRefusal("invalid_argument", "type_text needs text of 1 to \(Self.maxTypedCharacters) characters.")
            }
            // A delay_ms stretches the press-to-press time of the human rhythm: its old default of 30 ms is the 80 ms base.
            let base = args.int("delay_ms").map { Double(min(max($0, 0), Self.maxTypeDelay) + 50) / 1000 } ?? HumanTyping.baseInterval
            try Self.checkTypingBudget(characters: text.count, base: base)
            let foreground = try await wantsForeground(args)
            let target = try keyboardTarget(request)
            let pixelTarget = args.double("x") != nil && args.double("y") != nil
            if foreground, !pixelTarget { try await bringForward(pid: target.pid, window: target.windowID) }
            // A pixel target takes focus with a real click first, the way a person would; an element takes it through Accessibility.
            if pixelTarget { _ = try await performClick(request) }
            else { try await focusElement(request) }
            try await pause(Self.focusSettle)
            let delivery = foreground ? "foreground" : "background"
            // `keys_only` is for a terminal, where a paste is not the text the approval showed.
            // A clipboard that cannot be read back whole is not borrowed: the text is typed instead.
            if foreground, text.count >= Self.pasteThreshold, args.bool("keys_only") != true, let saved = clipboard.contents() {
                let sent = try await withKeyContext(request, target: target, real: true) { poster in try await paste(text, saved: saved, poster, pid: target.pid) }
                return ComputerReply.action("Pasted \(text.count) character(s) through the clipboard, which was put back.", effect: "unverifiable", route: "cgevent", delivery: delivery,
                                            sent.extra.merging(["delivered_chars": .int(text.count), "pasted": .bool(true)]) { $1 })
            }
            let keymap = foreground ? await layouts.keymap(ascii: false) : nil
            let keys = text.map { TypedKey.resolve($0, keymap: keymap) }
            let sent = try await withKeyContext(request, target: target, real: foreground) { poster in
                try await showing(.typing) { try await typeKeys(keys, base: base, poster, pid: target.pid) }
            }
            return ComputerReply.action("Typed \(text.count) character(s) at about \(Int(60 / (base * 5))) words per minute.", effect: "unverifiable", route: "cgevent", delivery: delivery,
                                        sent.extra.merging(["delivered_chars": .int(text.count)]) { $1 })
        }
    }

    /// Refuses a text whose estimated typing time (`HumanTyping.estimate`) is over the budget, naming the chunk that fits.
    static func checkTypingBudget(characters: Int, base: TimeInterval) throws {
        let perCharacter = HumanTyping.estimate(characters: 1, base: base)
        let budget = Double(typingBudget.components.seconds)
        guard perCharacter * Double(characters) > budget else { return }
        let chunk = max(Int(budget / perCharacter), 1)
        throw ComputerRefusal("invalid_argument", "Typing \(characters) characters at about \(Int(60 / (base * 5))) words per minute would hold the app longer than \(Int(budget)) seconds. Retry in chunks of at most \(chunk) characters.",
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
        do {
            try await pause(poster.isReal ? Self.chordHold : Self.keyGap)
            try poster.key(code, down: false, flags: flags, text: text)
        } catch {
            try? poster.key(code, down: false, flags: flags, text: text, checked: false)
            throw error
        }
        try await pause(Self.keyGap)
    }

    /// Plays the planned key events at their wall-clock times, checking before each that the user has not taken over and, before each chunk, that
    /// the app is still in front. Whatever is held when it stops, for any reason, is released.
    private func typeKeys(_ keys: [TypedKey], base: TimeInterval, _ poster: EventPoster, pid: pid_t) async throws {
        let events = HumanTyping.plan(keys, seed: Self.freshSeed(), base: base)
        var origin = ContinuousClock.now
        var pressed: [CGKeyCode: KeyEvent] = [:]
        var typed = 0, checked = -1
        do {
            for event in events {
                if event.index > checked, checked < 0 || event.index - checked >= Self.typingChunk || keys[event.index - 1].character.isWhitespace {
                    checked = event.index
                    let asked = ContinuousClock.now
                    try await requireFront(pid, typed: typed, of: keys.count, poster)
                    origin += ContinuousClock.now - asked
                }
                try await wait(until: origin + .seconds(event.at), poster)
                try poster.key(event.code, down: event.down, flags: event.flags, text: event.text)
                pressed[event.code] = event.down ? event : nil
                if event.down, !event.isModifier, event.code != HumanTyping.backspace { typed = event.index + 1 }
            }
        } catch let refusal as ComputerRefusal where refusal.tookOver {
            release(pressed, poster)
            throw ComputerRefusal.userTookOver(["delivered_chars": .int(typed), "requested_chars": .int(keys.count)])
        } catch {
            release(pressed, poster)
            throw error
        }
    }

    /// Command-V over the pasteboard, which holds `text` only for the paste: whatever the user had copied, of every type, is written back unless something else has been copied since.
    /// The item is marked transient and concealed, so clipboard managers do not keep text that may be private.
    private func paste(_ text: String, saved: [[String: Data]], _ poster: EventPoster, pid: pid_t) async throws {
        let mark = clipboard.write([["public.utf8-plain-text": Data(text.utf8), "org.nspasteboard.TransientType": Data(), "org.nspasteboard.ConcealedType": Data()]])
        defer { if clipboard.changeCount == mark { _ = clipboard.write(saved) } }
        let chord = try ComputerKeys.chord(keys: ["cmd", "v"], layout: await layouts.keymap(ascii: true))
        try await requireFront(pid, poster)
        try await hold(chord.modifiers, poster) { try await tap(code: chord.code, flags: chord.flags, poster) }
        try await pause(Self.pasteSettle)
    }

    /// Keys before modifiers, so a held Shift does not leak into the last key's release.
    private func release(_ pressed: [CGKeyCode: KeyEvent], _ poster: EventPoster) {
        for held in pressed.values.sorted(by: { !$0.isModifier && $1.isModifier }) {
            try? poster.key(held.code, down: false, flags: [], text: held.text, checked: false)
        }
    }

    /// Sleeps until `due` in slices of at most `watchSlice`, so a user who takes over mid-wait is noticed within a slice.
    private func wait(until due: ContinuousClock.Instant, _ poster: EventPoster) async throws {
        var left = due - .now
        while left > .zero {
            let slice = min(left, Self.watchSlice)
            try await pause(slice)
            try poster.takeover?.check()
            left -= slice
        }
    }

    /// A real burst of keys only goes to the app it was aimed at.
    private func requireFront(_ pid: pid_t, typed: Int = 0, of requested: Int = 0, _ poster: EventPoster) async throws {
        guard poster.isReal, !(await real.isFrontmost(pid: pid)) else { return }
        throw ComputerRefusal("foreground_unavailable", "The app (pid \(pid)) lost the front while keys were being sent, so the rest was not sent.",
                              ["reason": .string("activation_lost"), "delivered_chars": .int(typed), "requested_chars": .int(requested)])
    }

    static func freshSeed() -> UInt64 { .random(in: .min ... .max) }

    private struct KeysSent { var pid: pid_t; var extra: [String: JSONValue]; var route = "cgevent" }

    /// A background Command chord of a native app presses the menu item it stands for, when the menu has one; otherwise the keys go out.
    private func sendKeys(_ request: ComputerInputRequest, _ chords: [ComputerKeyChord], equivalent: MenuKeyEquivalent? = nil) async throws -> KeysSent {
        let foreground = try await wantsForeground(request.arguments)
        let target = try keyboardTarget(request)
        if foreground { try await bringForward(pid: target.pid, window: target.windowID) }
        try await focusElement(request)
        if !foreground, chords.count == 1, let equivalent, !SystemComputerBackend.isChromium(pid: target.pid) {
            let watch = FrontWatch(target: target.pid)
            if await menus.press(equivalent, pid: target.pid) {
                var extra: [String: JSONValue] = ["event_route": .string("ax_menu_item")]
                if await watch.finish() { extra["focus_changed"] = .bool(true) }
                return KeysSent(pid: target.pid, extra: extra, route: "ax_menu_item")
            }
        }
        return try await withKeyContext(request, target: target, real: foreground) { poster in
            for chord in chords {
                try await requireFront(target.pid, poster)
                try await hold(poster.isReal ? chord.modifiers : [], poster) { try await tap(code: chord.code, flags: chord.flags, poster) }
            }
        }
    }

    /// Runs `body` with the target app's key status proven for the exact window, and the user's key focus guarded against a menu the keys open.
    private func withKeyContext(_ request: ComputerInputRequest, target: ComputerInputTarget, real foreground: Bool, _ body: (EventPoster) async throws -> Void) async throws -> KeysSent {
        let frame = try target.windowID.map { try liveFrame(of: $0, pid: target.pid) }
        if let frame, !foreground {
            let element = request.target?.resolved?.frame
            await moveAgentCursor(to: element.map { CGPoint(x: $0.midX, y: $0.midY) } ?? CGPoint(x: frame.bounds.midX, y: frame.bounds.midY),
                                  width: element.map { min($0.width, $0.height) } ?? HumanMotion.defaultTargetWidth, window: target.windowID)
        }
        let lease = await focusGuard.protect(target.pid)
        defer { lease?.end() }
        var scope = KeyWindowScope.none
        if let window = target.windowID {
            switch await priming.primeForKeys(pid: target.pid, window: window) {
            case .ready(let primed): scope = primed
            case .refused(let refusal): throw refusal
            }
        }
        let poster = try EventPoster(sink: sink, skyLight: skyLight, pid: target.pid, window: target.windowID ?? 0, real: foreground ? real : nil)
        let check = foreground ? session.check(pointer: { [real] in real.location }) : nil
        poster.takeover = check
        var tookOver = false
        defer {
            poster.takeover = nil
            if tookOver { session.reset() } else { session.left(at: check?.resting) }
        }
        do { try await showing(foreground ? .realInput : nil) { try await scope.around { try await body(poster) } } }
        catch let refusal as ComputerRefusal where refusal.tookOver { tookOver = true; throw refusal }
        return KeysSent(pid: target.pid, extra: poster.evidence)
    }

    private func keyboardTarget(_ request: ComputerInputRequest) throws -> ComputerInputTarget {
        guard let target = request.target else { throw ComputerRefusal("invalid_argument", "\(request.tool) needs a pid or an element_token.") }
        return target
    }

    /// The element named by `element_token` takes keyboard focus first, by a background click on it: writing AXFocused can activate the whole app.
    /// Web content can acknowledge a click without moving the page's real first responder, so focus is read back and a key is only sent if it landed.
    private func focusElement(_ request: ComputerInputRequest) async throws {
        guard let element = request.target?.element else { return }
        let isFocused = { await ComputerBlocking.run { element.node().focused } }
        if await !isFocused() {
            _ = try await performClick(request)
            try await pause(Self.focusSettle)
        }
        guard await isFocused() else {
            throw ComputerRefusal("target_focus_unconfirmed", "The element did not confirm keyboard focus, so no keys were sent: they could have gone to another control. Read the window again, or click the field first.", next: "get_window_state")
        }
    }

    // MARK: Pointer

    func click(_ request: ComputerInputRequest) async throws -> JSONValue { try await attempt { try await performClick(request) } }

    private func performClick(_ request: ComputerInputRequest) async throws -> JSONValue {
        let foreground = try await wantsForeground(request.arguments)
        let aim = try await aimAtPoint(request)
        let count = min(max(request.arguments.int("count") ?? 1, 1), PointerPlans.maxClickPairs)
        let modifiers = try request.arguments.strings("modifier").map { try Self.modifiers($0) } ?? []
        let poster = try EventPoster(sink: sink, skyLight: skyLight, pid: aim.pid, window: aim.window, origin: aim.frame.bounds.origin, real: foreground ? real : nil)
        if !foreground {
            await moveAgentCursor(to: aim.point, width: aim.width, window: aim.window)
            await cursor.pulse()
        }
        try await withGesture(aim, real: foreground, poster) { home in
            try await hold(modifiers, poster) {
                if !foreground {
                    try await play(PointerPlans.click(at: aim.point, count: count), poster)
                    return
                }
                try await approach(from: home, aim, poster)
                await cursor.pulse()
                let timing = ClickTiming.make(count: count, seed: Self.freshSeed(), doubleClickInterval: NSEvent.doubleClickInterval)
                try await pause(timing.reaction)
                try await play(PointerPlans.realClick(at: aim.point, count: count, timing: timing), poster)
            }
        }
        let label = count > 1 ? "double click" : "click"
        let how = foreground ? "real pointer, app brought forward, left where it ended" : "background: routed to the window's pid, pointer not moved, window not raised"
        return ComputerReply.action("Posted \(label) to pid \(aim.pid) window \(aim.window) at screen (\(Int(aim.point.x)), \(Int(aim.point.y))) (\(how); not driver-verified, confirm with a screenshot).",
                                    effect: "unverifiable", route: "cgevent", delivery: foreground ? "foreground" : "background",
                                    poster.evidence.merging(["path": .string("cgevent"), "verified": .bool(false)]) { $1 })
    }

    func drag(_ request: ComputerInputRequest) async throws -> JSONValue {
        try await attempt {
            let args = request.arguments
            let foreground = try await wantsForeground(args)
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
            let poster = try EventPoster(sink: sink, skyLight: skyLight, pid: aim.pid, window: aim.window, origin: aim.frame.bounds.origin, real: foreground ? real : nil)
            if !foreground {
                await moveAgentCursor(to: start, window: window.id)
                await cursor.pulse()
            }
            let before = windows.draggingWindows(of: aim.pid)
            var session = false
            try await withGesture(aim, real: foreground, poster) { home in
                try await hold(modifiers, poster) {
                    guard foreground else {
                        session = try await play(PointerPlans.drag(from: start, to: end, steps: steps, duration: .milliseconds(duration)), poster, observe: { step in
                            await cursor.place(at: step.point)
                        }, shouldStop: { !windows.draggingWindows(of: aim.pid).isSubset(of: before) })
                        return
                    }
                    // The real pointer carries a drag-and-drop session to the drop, so only a background drag has to give up.
                    try await approach(from: home, aim, poster)
                    await cursor.pulse()
                    try await realDrag(from: start, to: end, duration: args.int("duration_ms").map { .seconds(Double(min(max($0, 0), Self.maxDragDuration)) / 1000) }, poster)
                    trail.point = end
                }
            }
            await cursor.pulse()
            if session {
                // macOS tracks drag and drop with the hardware pointer, so a background drop cannot land where it was aimed.
                return ComputerReply.failure("The background drag in pid \(aim.pid) window \(aim.window) started a macOS drag-and-drop session (reordering a list, moving a file, dragging page content). macOS tracks those with the real pointer, so the drop did not land at the requested point and the gesture was released at once. Look for a route that is not a drag, such as a Move Up button, a menu item, a keyboard shortcut or cut and paste.",
                                             ["code": .string("background_unavailable"), "reason": .string("drag_and_drop_session"), "effect": .string("no_drop"), "event_kind": .string("mouse_drag")])
            }
            let how = foreground ? "real pointer, app brought forward" : "background: pointer not moved, window not raised"
            return ComputerReply.action("Posted drag to pid \(aim.pid) window \(aim.window) from screen (\(Int(start.x)), \(Int(start.y))) to (\(Int(end.x)), \(Int(end.y))) in \(duration)ms / \(steps) steps (\(how); not driver-verified, confirm with a screenshot).",
                                        effect: "unverifiable", route: "cgevent", delivery: foreground ? "foreground" : "background",
                                        poster.evidence.merging(["path": .string("cgevent"), "verified": .bool(false)]) { $1 })
        }
    }

    func scroll(_ request: ComputerInputRequest) async throws -> JSONValue {
        try await attempt {
            let args = request.arguments
            let foreground = try await wantsForeground(args)
            let direction = (args.string("direction") ?? "").lowercased()
            let page = args.string("by") == "page"
            guard let wheel = PointerPlans.wheel(direction: direction, page: page) else {
                throw ComputerRefusal("invalid_argument", "scroll needs a direction: up, down, left or right.")
            }
            let amount = min(max(args.int("amount") ?? Self.defaultScrollAmount, 1), PointerPlans.maxNotches)
            let by = page ? "page" : "line"
            if args.double("x") != nil || request.target?.resolved != nil {
                let aim = try await aimAtPoint(request)
                let poster = try EventPoster(sink: sink, skyLight: skyLight, pid: aim.pid, window: aim.window, origin: aim.frame.bounds.origin, real: foreground ? real : nil)
                if !foreground { await moveAgentCursor(to: aim.point, width: aim.width, window: aim.window) }
                try await withGesture(aim, real: foreground, poster) { home in
                    if foreground { try await approach(from: home, aim, poster) }
                    try await wheelNotches(wheel, amount, at: aim.point, poster)
                }
                return ComputerReply.action("Sent \(direction) scroll by \(by) × \(amount) via pixel wheel at screen (\(Int(aim.point.x)), \(Int(aim.point.y))) (\(foreground ? "real pointer, app brought forward" : "background"); not driver-verified, confirm with a screenshot).",
                                            effect: "unverifiable", route: "cgevent", delivery: foreground ? "foreground" : "background",
                                            poster.evidence.merging(["path": .string("cgevent"), "verified": .bool(false)]) { $1 })
            }
            // Without a point there is no wheel target; the focused scroller takes arrow or page keys, as a person would use them.
            let key = ["down": page ? "pagedown" : "down", "up": page ? "pageup" : "up", "left": "left", "right": "right"][direction] ?? "down"
            let chord = try ComputerKeys.chord(key: key, modifiers: [])
            let target = try keyboardTarget(request)
            if foreground { try await bringForward(pid: target.pid, window: target.windowID) }
            let sent = try await withKeyContext(request, target: target, real: foreground) { poster in
                try await requireFront(target.pid, poster)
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
                await moveAgentCursor(to: point)
                return ComputerReply.success("Agent cursor moved to (\(Int(x)), \(Int(y))).", ["x": .number(x), "y": .number(y), "effect": .string("unverifiable")])
            }
            let window = try resolveWindow(request)
            let point = try pixelFrame(request, window).screenPoint(x: x, y: y)
            guard window.frame.bounds.contains(point) else { throw ComputerRefusal("point_outside_window", "(\(Int(x)), \(Int(y))) is outside window \(window.id), so nothing was sent.", next: "get_window_state") }
            await moveAgentCursor(to: point, window: window.id)
            // A mouse move to the one process: hover states update in apps that track the event stream, and the real pointer stays put.
            let poster = try EventPoster(sink: sink, skyLight: skyLight, pid: window.pid, window: window.id, origin: window.frame.bounds.origin)
            try poster.mouse(PointerStep(kind: .move, point: point, phase: 2, clickState: 0))
            return ComputerReply.action("Moved the agent cursor to window pixel (\(Int(x)), \(Int(y))) in window \(window.id) and posted a mouse move to pid \(window.pid).",
                                        effect: "unverifiable", route: "cgevent", poster.evidence)
        }
    }

    // MARK: Gestures

    /// A background gesture runs with the target's key status primed and nothing else touched. A real one brings the target forward, checks that its
    /// window is what the gesture's first point lands on and that the app is still in front, and watches for the user taking over, which the session-long watch
    /// also sees between gestures. The user's pointer stays where the gesture ends. `body` gets where the pointer was, which a real gesture starts from.
    private func withGesture(_ aim: PointerAim, real foreground: Bool, _ poster: EventPoster, _ body: (CGPoint) async throws -> Void) async throws {
        guard foreground else { return try await withPointerContext(aim) { try await body(aim.point) } }
        try await showing(.realInput) { try await realGesture(aim, poster, body) }
    }

    private func realGesture(_ aim: PointerAim, _ poster: EventPoster, _ body: (CGPoint) async throws -> Void) async throws {
        try await bringForward(pid: aim.pid, window: aim.window)
        if !aim.anywhere, let top = windows.topmost(at: aim.point), top.window != aim.window {
            let owner = top.pid == aim.pid ? "Another window of this app" : "Another app's window (pid \(top.pid))"
            throw ComputerRefusal("target_occluded", "\(owner) (window \(top.window)) is on top of that point even with the app forward, so nothing was clicked.", next: "get_window_state")
        }
        guard await real.isFrontmost(pid: aim.pid) else {
            throw ComputerRefusal("foreground_unavailable", "The app (pid \(aim.pid)) lost the front before the pointer was used, so nothing was sent.", ["reason": .string("activation_lost")])
        }
        let home = real.location
        let check = session.check(pointer: { [real] in real.location })
        poster.takeover = check
        var tookOver = false
        defer {
            poster.takeover = nil
            if tookOver { session.reset() } else { session.left(at: check.resting) }
        }
        do { try await body(home) }
        catch let refusal as ComputerRefusal where refusal.tookOver { tookOver = true; throw refusal }
    }

    /// Runs `body` with `activity` shown beside the cursor, and takes it down again however `body` ends.
    private func showing<T>(_ activity: CursorActivity?, _ body: () async throws -> T) async throws -> T {
        guard let activity else { return try await body() }
        await cursor.begin(activity)
        do {
            let value = try await body()
            await cursor.end(activity)
            return value
        } catch {
            await cursor.end(activity)
            throw error
        }
    }

    /// Shows Rick's cursor travelling to `point` along the path a hand would take, and returns when it has arrived. Only the cursor moves, and the
    /// action waits for it, so the trip is squeezed to `MotionPlan.backgroundBudget`.
    private func moveAgentCursor(to point: CGPoint, width: CGFloat = HumanMotion.defaultTargetWidth, window: Int? = nil) async {
        let plan = HumanMotion.plan(from: trail.point ?? point, to: point, targetWidth: width, seed: Self.freshSeed())
        await motion.play(plan.capped(at: MotionPlan.backgroundBudget), window: window)
        trail.point = point
    }

    /// The real pointer to the aim point, as `moveAgentCursor` does for the agent cursor.
    private func approach(from home: CGPoint, _ aim: PointerAim, _ poster: EventPoster) async throws {
        try await movePointer(HumanMotion.plan(from: home, to: aim.point, targetWidth: aim.width, seed: Self.freshSeed()), poster, kind: .move, clickState: 0)
        trail.point = aim.point
    }

    /// Posts the plan's samples as events at their wall-clock times. The pointer's first sample is where it already is, so it is not posted. The agent cursor does not
    /// play along: the user's own pointer is the one on screen, and the overlay shows only a chip beside it.
    private func movePointer(_ plan: MotionPlan, _ poster: EventPoster, kind: PointerStep.Kind, clickState: Int64) async throws {
        let start = ContinuousClock.now
        for sample in plan.samples.dropFirst() {
            try await wait(until: start + .seconds(sample.t), poster)
            try poster.mouse(PointerStep(kind: kind, point: sample.point, phase: 2, clickState: clickState))
        }
    }

    /// Press, a short hold, the planned path as drags, a settle, release. The release goes out even when the gesture is cut short.
    private func realDrag(from start: CGPoint, to end: CGPoint, duration: Duration?, _ poster: EventPoster) async throws {
        let timing = DragTiming.make(seed: Self.freshSeed())
        var path = HumanMotion.plan(from: start, to: end, seed: Self.freshSeed(), overshoot: false)
        if let duration { path = path.retimed(to: Double(duration.components.seconds) + Double(duration.components.attoseconds) * 1e-18) }
        try await pause(ClickTiming.make(count: 1, seed: Self.freshSeed(), doubleClickInterval: NSEvent.doubleClickInterval).reaction)
        try poster.mouse(PointerStep(kind: .down, point: start, phase: 3, clickState: 1))
        do {
            try await pause(timing.preHold)
            try await movePointer(path, poster, kind: .drag, clickState: 1)
            try await pause(timing.settle)
            try poster.mouse(PointerStep(kind: .up, point: end, phase: 3, clickState: 1))
        } catch {
            try? poster.mouse(PointerStep(kind: .up, point: end, phase: 3, clickState: 1), checked: false)
            throw error
        }
    }

    /// Refuses before the app is taken to the front when the user's hands have moved since Rick last used them, so the screen is not pulled from under them.
    private func bringForward(pid: pid_t, window: Int?) async throws {
        do { try session.check(pointer: { [real] in real.location }).check() }
        catch let refusal as ComputerRefusal where refusal.tookOver { session.reset(); throw refusal }
        guard await real.bringForward(pid: pid, window: window) else {
            throw ComputerRefusal("foreground_unavailable", "The app (pid \(pid)) did not come to the front, so nothing was sent.", ["reason": .string("activation_refused")])
        }
    }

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
                try? poster.mouse(release, checked: false)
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
        func release() { poster.flags = CGEventFlags(); for modifier in pressed.reversed() { flags.remove(modifier.flag); try? poster.key(modifier.code, down: false, flags: flags, text: nil, checked: false) } }
        do {
            for modifier in modifiers where !pressed.contains(modifier) {
                flags.insert(modifier.flag)
                try poster.key(modifier.code, down: true, flags: flags, text: nil)
                pressed.append(modifier)
                try await pause(poster.isReal ? Self.modifierLead : Self.keyGap)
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
        /// The smaller side of what is aimed at, which sets how long a hand takes to get there.
        var width = HumanMotion.defaultTargetWidth
        /// A point of the screen outside the window, such as the menu bar, which no window is expected to be on top of.
        var anywhere = false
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
            throw ComputerRefusal("window_id_required", "A background \(request.tool) is addressed to one exact window. Call windows for its id, or look, and retry.", next: "list_windows")
        }
        return ResolvedWindow(pid: target.pid, id: window, frame: try liveFrame(of: window, pid: target.pid))
    }

    private func liveFrame(of window: Int, pid: pid_t) throws -> ComputerWindowFrame {
        guard let frame = windows.frame(of: window), frame.bounds.width > 0, frame.bounds.height > 0 else {
            throw ComputerRefusal("px_window_not_found", "Window \(window) has no live frame, so nothing was sent. Call windows for the current window, then look at it again.", next: "list_windows")
        }
        guard frame.pid == pid else {
            throw ComputerRefusal("window_target_not_found", "window_id \(window) belongs to another process than pid \(pid) (a panel service, for a sandboxed app's Open or Save panel), so nothing was sent.", next: "list_windows")
        }
        guard frame.isOnScreen else {
            throw ComputerRefusal("background_unavailable", "Window \(window) is not on screen (minimized, hidden or on another Space), so input cannot reach it without bringing the app forward. Nothing was sent, and Rick never acts on a different app in its place.", next: "bring_forward", ["reason": .string("window_not_on_screen")])
        }
        return frame
    }

    private func pixelFrame(_ request: ComputerInputRequest, _ window: ResolvedWindow) throws -> PixelFrame {
        guard let capture = request.target?.capture else {
            throw ComputerRefusal("px_capture_unavailable", "A pixel \(request.tool) needs a screenshot of this window first: look with pixels=true, then use its x and y.", next: "get_window_state")
        }
        guard capture.windowID == window.id else {
            throw ComputerRefusal("px_capture_unavailable", "That screenshot is of window \(capture.windowID), not window \(window.id). Look at this window first.", next: "get_window_state")
        }
        do { return try PixelFrame(live: window.frame.bounds, capture: capture.pixelSize, captured: capture.bounds) }
        catch PixelFrame.Failure.resized(let captured, let now) {
            throw ComputerRefusal("px_frame_mismatch", "window_id \(window.id) is \(Int(now.width))x\(Int(now.height)) points now but its screenshot was taken at \(Int(captured.width))x\(Int(captured.height)). The pixels no longer describe one frame, so nothing was sent.", next: "get_window_state")
        }
        catch { throw ComputerRefusal("px_window_not_found", "window_id \(window.id) has no usable frame, so nothing was sent.", next: "list_windows") }
    }

    /// An element's center, a screen point, or a screenshot pixel mapped to screen points. An element's frame is read again from the app, since the one saved at look
    /// time is wrong once the window has scrolled or moved, and one that cannot be read is refused rather than aimed at from the saved frame. An element outside the window is asked to scroll itself into view, and refused if it still is.
    private func aimAtPoint(_ request: ComputerInputRequest) async throws -> PointerAim {
        let window = try resolveWindow(request)
        if let x = request.arguments.double("screen_x"), let y = request.arguments.double("screen_y") {
            return PointerAim(pid: window.pid, window: window.id, frame: window.frame, point: CGPoint(x: x, y: y),
                              width: request.arguments.double("screen_width").map { CGFloat($0) } ?? HumanMotion.defaultTargetWidth, anywhere: true)
        }
        if let resolved = request.target?.resolved {
            let element = resolved.element
            var rect = await ComputerBlocking.run { element.node().frame }
            if let found = rect, !window.frame.bounds.contains(CGPoint(x: found.midX, y: found.midY)) {
                rect = await ComputerBlocking.run { element.actions().contains("AXScrollToVisible") && element.perform("AXScrollToVisible") == .done ? element.node().frame : nil } ?? found
            }
            guard let rect, rect.width > 0, rect.height > 0 else {
                throw ComputerRefusal("element_bounds_unavailable", "The element has no on-screen bounds, so it cannot be clicked in the background.", next: "get_window_state")
            }
            let point = CGPoint(x: rect.midX, y: rect.midY)
            guard window.frame.bounds.contains(point) else {
                throw ComputerRefusal("element_not_visible", "The element is outside window \(window.id), so nothing was sent.", next: "get_window_state")
            }
            return PointerAim(pid: window.pid, window: window.id, frame: window.frame, point: point, width: min(rect.width, rect.height))
        }
        guard let x = request.arguments.double("x"), let y = request.arguments.double("y") else {
            throw ComputerRefusal("invalid_argument", "\(request.tool) needs a token, or x and y from a screenshot.")
        }
        let point = try pixelFrame(request, window).screenPoint(x: x, y: y)
        guard window.frame.bounds.contains(point) else {
            throw ComputerRefusal("point_outside_window", "(\(Int(x)), \(Int(y))) is outside window \(window.id), so nothing was sent.", next: "get_window_state")
        }
        return PointerAim(pid: window.pid, window: window.id, frame: window.frame, point: point)
    }

    /// The takeover watch stops and the pointer's place is forgotten, so what the user does during background-only steps is not held against the next real act.
    func backgroundActDone() async { session.reset() }

    func showAction(at point: CGPoint, width: CGFloat, window: Int?) async {
        await moveAgentCursor(to: point, width: width, window: window)
        await cursor.pulse()
    }

    /// The session ended: the takeover watch stops and the pointer's place is forgotten.
    func finish() async { session.reset() }

    // MARK: Refusals

    /// Whether the call asks for the foreground, which is refused while the real pointer is switched off.
    private func wantsForeground(_ args: ComputerArguments) async throws -> Bool {
        guard args.string("delivery_mode") == "foreground" else { return false }
        guard await realPointer() else {
            throw ComputerRefusal("foreground_unavailable", "Bringing an app forward and using the real pointer and keyboard is switched off (app_control in settings.json), so a foreground delivery is not available. Nothing was sent. Use the app's accessibility route, a keyboard route, or ask the user to do this step.",
                                  ["reason": .string("real_pointer_disabled")])
        }
        return true
    }

    /// Refusals become the reply the driver's tool returns; cancellation and other errors pass through.
    private func attempt(_ body: () async throws -> JSONValue) async throws -> JSONValue {
        do { return try await body() }
        catch let refusal as ComputerRefusal { return refusal.reply }
        catch let error as ComputerKeyError { return ComputerRefusal("invalid_argument", error.message).reply }
    }
}
