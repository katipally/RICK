import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import RChat

/// Keys, clicks, scrolls, drags and the pointer, all as real input: the target comes to the front, the user's own mouse moves along a path and clicks through the HID tap,
/// and text goes in on the user's own keyboard. Nothing is handed back afterwards, so the pointer and the front stay where the task put them. What cannot be done is refused with a reason.
struct NativeComputerInput: RickComputerInput {
    /// Down to up, and between keys. Chromium drops a key whose up arrives before the page's handler ran.
    static let keyGap = Duration.milliseconds(8)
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
    /// After the last key of a typed text and before the call returns, so the app has read its queue before a click or key of the next action reaches it.
    static let deliverySettle = Duration.milliseconds(80)
    /// After a pixel click focuses a field and before the first character.
    static let focusSettle = Duration.milliseconds(50)
    static let maxDragDuration = 10_000
    static let defaultScrollAmount = 3
    /// How long the real pointer rests on a hover target, long enough for a hover state or a menu to open.
    static let hoverDwell = Duration.milliseconds(600)
    /// Before a window found on top of the target is believed. Not measured.
    static let occlusionSettle = Duration.milliseconds(150)

    let windows: any ComputerWindows
    let cursor: any ComputerCursor
    let real: any RealPointerHost
    let realPointer: @Sendable () async -> Bool
    let layouts: any KeyboardLayoutProvider
    /// The takeover watch of the whole session, shared by every gesture and run of keys.
    let session: TakeoverSession
    let menus: any OpenMenuFinding
    let pause: @Sendable (Duration) async throws -> Void

    init(windows: any ComputerWindows = SystemComputerWindows(), cursor: any ComputerCursor = NoComputerCursor(), real: any RealPointerHost = SystemRealPointerHost(),
         realPointer: @escaping @Sendable () async -> Bool = { ComputerPointerSetting.enabled() }, layouts: any KeyboardLayoutProvider = SystemKeyboardLayouts(),
         takeover: any UserInputMonitor = SystemUserInputMonitor(), menus: any OpenMenuFinding = AXOpenMenu(),
         pause: @escaping @Sendable (Duration) async throws -> Void = { if $0 > .zero { try await Task.sleep(for: $0) } }) {
        self.windows = windows; self.cursor = cursor; self.real = real; self.realPointer = realPointer; self.pause = pause
        self.layouts = layouts; self.session = TakeoverSession(monitor: takeover); self.menus = menus
    }

    // MARK: Keys

    func pressKey(_ request: ComputerInputRequest) async throws -> JSONValue {
        try await attempt {
            let args = request.arguments
            guard let key = args.string("key"), !key.isEmpty else { throw ComputerRefusal("invalid_argument", "press_key needs a key.") }
            let layout = await layouts.keymap(ascii: true)
            let chord = try ComputerKeys.chord(key: key, modifiers: args.strings("modifiers") ?? [], layout: layout)
            await cursor.show(.keys(KeyChipLabel.label(key: key, modifiers: args.strings("modifiers") ?? [])), at: nil)
            let sent = try await sendKeys(request, [chord])
            return ComputerReply.action("Pressed \(key) on pid \(sent.pid).", effect: "unverifiable", route: sent.route, sent.extra)
        }
    }

    func hotkey(_ request: ComputerInputRequest) async throws -> JSONValue {
        try await attempt {
            let chord = try ComputerKeys.chord(keys: request.arguments.strings("keys") ?? [], layout: await layouts.keymap(ascii: true))
            await cursor.show(.keys(KeyChipLabel.label(request.arguments.strings("keys") ?? [])), at: nil)
            let sent = try await sendKeys(request, [chord])
            let shown = (request.arguments.strings("keys") ?? []).joined(separator: "+")
            return ComputerReply.action("Pressed \(shown) on pid \(sent.pid). Read the window before sending it again.", effect: "unverifiable", route: sent.route, sent.extra)
        }
    }

    func typeText(_ request: ComputerInputRequest) async throws -> JSONValue {
        try await attempt {
            let args = request.arguments
            guard let text = args.string("text").map(LeakedTags.stripped), !text.isEmpty, text.count <= Self.maxTypedCharacters else {
                throw ComputerRefusal("invalid_argument", "type_text needs text of 1 to \(Self.maxTypedCharacters) characters.")
            }
            // A delay_ms stretches the press-to-press time of the human rhythm: its old default of 30 ms is the 80 ms base.
            let delay = args.int("delay_ms")
            let base = delay.map { Double(min(max($0, 0), Self.maxTypeDelay) + 50) / 1000 } ?? HumanTyping.baseInterval
            try await requireRealInput()
            let target = try keyboardTarget(request)
            // Text goes in as Unicode payloads of a few characters a key event unless an explicit delay asks for a person's rhythm or the app is known to drop keys.
            let burst = delay == nil && !(NSRunningApplication(processIdentifier: target.pid)?.bundleIdentifier.map { KnownApps.slowTypers.contains($0.lowercased()) } ?? false)
            try Self.checkTypingBudget(characters: text.count, base: burst ? BurstTyping.perCharacter / 1.25 : base)
            let pixelTarget = args.double("x") != nil && args.double("y") != nil
            if !pixelTarget { try await bringForward(pid: target.pid, window: target.windowID) }
            // A pixel target takes focus with a real click first, the way a person would; an element takes it through Accessibility.
            if pixelTarget { _ = try await performClick(request) }
            else { try await focusElement(request) }
            try await pause(Self.focusSettle)
            let sent = try await withKeys(target) { poster in
                let keymap = await layouts.keymap(ascii: false)
                let keys = burst ? BurstTyping.resolve(text, keymap: keymap) : text.map { TypedKey.resolve($0, keymap: keymap) }
                try await ComputerPhase.measure("computer.type", "\(keys.count) keys") { try await typeKeys(keys, events: burst ? BurstTyping.plan(keys) : HumanTyping.plan(keys, seed: Self.freshSeed(), base: base), poster, pid: target.pid) }
            }
            // The keys are posted by now; the app reads them from its own queue, and the next action must not overtake them.
            try await pause(Self.deliverySettle)
            return ComputerReply.action("Typed \(text.count) character(s)\(burst ? "" : " at about \(Int(60 / (base * 5))) words per minute").", effect: "unverifiable", route: "cgevent",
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

    /// Return and keypad Enter carry their character as well as their code: Chromium's address bar submits on the character.
    static let enterCharacters: [CGKeyCode: String] = [36: "\r", 76: "\u{3}"]

    private func tap(code: CGKeyCode, flags: CGEventFlags, _ poster: EventPoster) async throws {
        let text = Self.enterCharacters[code]
        try poster.key(code, down: true, flags: flags, text: text)
        do {
            try await pause(Self.chordHold)
            try poster.key(code, down: false, flags: flags, text: text)
        } catch {
            try? poster.key(code, down: false, flags: flags, text: text, checked: false)
            throw error
        }
        try await pause(Self.keyGap)
    }

    /// Plays the planned key events at their wall-clock times, checking before each that the user has not taken over and, before each chunk, that
    /// the app is still in front. Whatever is held when it stops, for any reason, is released.
    private func typeKeys(_ keys: [TypedKey], events: [KeyEvent], _ poster: EventPoster, pid: pid_t) async throws {
        var origin = ContinuousClock.now
        var pressed = HeldKeys()
        var typed = 0, checked = -1
        do {
            for event in events {
                if event.index > checked, checked < 0 || event.index - checked >= Self.typingChunk || keys[event.index - 1].character.isWhitespace {
                    checked = event.index
                    let asked = ContinuousClock.now
                    await cursor.show(.typing, at: nil)
                    try await requireFront(pid, typed: typed, of: keys.count)
                    origin += ContinuousClock.now - asked
                }
                try await wait(until: origin + .seconds(event.at), poster)
                try poster.key(event.code, down: event.down, flags: event.flags, text: event.text)
                pressed.note(event)
                if event.down, !event.isModifier, event.code != HumanTyping.backspace { typed = event.index + event.span }
            }
        } catch let refusal as ComputerRefusal where refusal.tookOver {
            release(pressed, poster)
            throw ComputerRefusal.userTookOver(["delivered_chars": .int(typed), "requested_chars": .int(keys.count)])
        } catch {
            release(pressed, poster)
            throw error
        }
    }

    private func release(_ pressed: HeldKeys, _ poster: EventPoster) {
        for up in pressed.releases { try? poster.key(up.code, down: false, flags: [], text: up.text, checked: false) }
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

    /// A burst of keys only goes to the app it was aimed at.
    private func requireFront(_ pid: pid_t, typed: Int = 0, of requested: Int = 0) async throws {
        guard !(await real.isFrontmost(pid: pid)) else { return }
        throw ComputerRefusal("foreground_unavailable", "The app (pid \(pid)) lost the front while keys were being sent, so the rest was not sent.",
                              ["reason": .string("activation_lost"), "delivered_chars": .int(typed), "requested_chars": .int(requested)])
    }

    static func freshSeed() -> UInt64 { .random(in: .min ... .max) }

    private struct KeysSent { var pid: pid_t; var extra: [String: JSONValue]; var route = "cgevent" }

    private func sendKeys(_ request: ComputerInputRequest, _ chords: [ComputerKeyChord]) async throws -> KeysSent {
        try await requireRealInput()
        let target = try keyboardTarget(request)
        try await bringForward(pid: target.pid, window: target.windowID)
        if chords.count == 1, let sent = try await sendToOpenMenu(chords[0], target: target) { return sent }
        try await focusElement(request)
        return try await withKeys(target) { poster in
            for chord in chords {
                try await requireFront(target.pid)
                try await hold(chord.modifiers, poster) { try await tap(code: chord.code, flags: chord.flags, poster) }
            }
        }
    }

    /// Escape, Return, Enter and the arrows, which move or end a menu that is open.
    private static let menuKeys: Set<CGKeyCode> = [53, 36, 76, 123, 124, 125, 126]

    /// An app in menu tracking takes keys for its menu, so a menu key aimed at an app with a menu open goes to the menu: Escape cancels it and Return presses its
    /// highlighted item through Accessibility, and the arrows go out as key events with no window check. Nil when the app has no menu open or the key is not a menu key.
    private func sendToOpenMenu(_ chord: ComputerKeyChord, target: ComputerInputTarget) async throws -> KeysSent? {
        guard chord.modifiers.isEmpty, Self.menuKeys.contains(chord.code) else { return nil }
        let menu = await menus.openMenu(pid: target.pid)
        guard menu != nil || !windows.menuWindows(of: target.pid).isEmpty else { return nil }
        if let menu, await ComputerBlocking.run({ Self.answer(chord.code, menu) }) {
            return KeysSent(pid: target.pid, extra: ["event_route": .string("ax_menu")], route: "ax_menu")
        }
        return try await withKeys(target, checkingWindow: false) { poster in
            try await requireFront(target.pid)
            try await tap(code: chord.code, flags: chord.flags, poster)
        }
    }

    private static func answer(_ code: CGKeyCode, _ menu: any ComputerElement) -> Bool {
        switch code {
        case 53: menu.perform("AXCancel") == .done
        case 36, 76: menu.elements(kAXSelectedChildrenAttribute).first?.perform("AXPress") == .done
        default: false
        }
    }

    /// Runs `body` on the user's keyboard, under the session's takeover watch. The target's window must be live (not when `checkingWindow` is false, for keys a menu takes).
    private func withKeys(_ target: ComputerInputTarget, checkingWindow: Bool = true, _ body: (EventPoster) async throws -> Void) async throws -> KeysSent {
        if checkingWindow, let window = target.windowID { _ = try liveFrame(of: window, pid: target.pid) }
        let poster = try EventPoster(real: real)
        let check = session.check(pointer: { [real] in real.location })
        poster.takeover = check
        var tookOver = false
        defer {
            poster.takeover = nil
            if tookOver { session.reset() } else { session.left(at: check.resting) }
        }
        do { try await body(poster) }
        catch let refusal as ComputerRefusal where refusal.tookOver { tookOver = true; throw refusal }
        return KeysSent(pid: target.pid, extra: poster.evidence)
    }

    private func keyboardTarget(_ request: ComputerInputRequest) throws -> ComputerInputTarget {
        guard let target = request.target else { throw ComputerRefusal("invalid_argument", "\(request.tool) needs a pid or an element_token.") }
        return target
    }

    /// The element named by `element_token` takes keyboard focus first, by a real click on it. A canvas (a spreadsheet grid, a document body) never reports focus, and the keys go where a person's would.
    private func focusElement(_ request: ComputerInputRequest) async throws {
        guard let element = request.target?.element else { return }
        if await !ComputerBlocking.run({ element.node().focused }) {
            _ = try await performClick(request)
            try await pause(Self.focusSettle)
        }
    }

    // MARK: Pointer

    func click(_ request: ComputerInputRequest) async throws -> JSONValue { try await attempt { try await performClick(request) } }

    private func performClick(_ request: ComputerInputRequest) async throws -> JSONValue {
        try await requireRealInput()
        let aim = try await aimAtPoint(request)
        let count = min(max(request.arguments.int("count") ?? 1, 1), PointerPlans.maxClickPairs)
        let right = request.arguments.string("button") == "right", button: Int64 = right ? 1 : 0
        let modifiers = try request.arguments.strings("modifier").map { try Self.modifiers($0) } ?? []
        let poster = try EventPoster(real: real, pointer: true)
        try await withGesture(aim, poster) { home in
            try await hold(modifiers, poster) {
                try await approach(from: home, aim, poster)
                await cursor.show(.click, at: aim.point)
                let timing = ClickTiming.make(count: count, seed: Self.freshSeed(), doubleClickInterval: NSEvent.doubleClickInterval)
                try await pause(timing.reaction)
                try await play(PointerPlans.realClick(at: aim.point, count: count, timing: timing, button: button), poster)
            }
        }
        let label = (right ? "right " : "") + ["click", "double click", "triple click"][count - 1]
        return ComputerReply.action("Posted \(label) to pid \(aim.pid) window \(aim.window) at screen (\(Int(aim.point.x)), \(Int(aim.point.y))) (real pointer, app brought forward; not driver-verified, confirm with a screenshot).",
                                    effect: "unverifiable", route: "cgevent", poster.evidence.merging(["path": .string("cgevent"), "verified": .bool(false)]) { $1 })
    }

    func drag(_ request: ComputerInputRequest) async throws -> JSONValue {
        try await attempt {
            let args = request.arguments
            try await requireRealInput()
            guard (args.string("button") ?? "left") == "left" else { throw ComputerRefusal("invalid_argument", "Only the left button can drag.") }
            let window = try resolveWindow(request)
            let start: CGPoint, end: CGPoint
            if let from = request.target?.resolved { start = try await aimed(at: from, in: window).point }
            else if let fromX = args.double("from_x"), let fromY = args.double("from_y") { start = try pixelFrame(request, window).screenPoint(x: fromX, y: fromY) }
            else { throw ComputerRefusal("invalid_argument", "drag needs from_x and from_y in window pixels, or an element_token to drag.") }
            if let to = request.end { end = try await liveCenter(of: to) }
            else if let toX = args.double("to_x"), let toY = args.double("to_y") {
                // The drop may be anywhere on screen: another window, another app, the Dock or the Trash. Only where the drag starts is held to the window.
                end = try args.bool("end_screen") == true ? CGPoint(x: toX, y: toY) : pixelFrame(request, window).screenPoint(x: toX, y: toY)
            } else { throw ComputerRefusal("invalid_argument", "drag needs to_x and to_y (window pixels, or screen points with end_screen), or an end_element_token.") }
            guard within(window, start) else {
                throw ComputerRefusal("point_outside_window", "The drag starts outside window \(window.id), so nothing was sent. Start inside the window; the drop may be anywhere. To move or resize the window itself, use the window action.", next: "get_window_state")
            }
            let modifiers = try args.strings("modifier").map { try Self.modifiers($0) } ?? []
            let aim = PointerAim(pid: window.pid, window: window.id, frame: window.frame, point: start)
            let poster = try EventPoster(real: real, pointer: true)
            try await withGesture(aim, poster) { home in
                try await hold(modifiers, poster) {
                    try await approach(from: home, aim, poster)
                    await cursor.show(.drag, at: start)
                    try await realDrag(from: start, to: end, duration: args.int("duration_ms").map { .seconds(Double(min(max($0, 0), Self.maxDragDuration)) / 1000) }, poster)
                }
            }
            await cursor.show(.drag, at: end)
            return ComputerReply.action("Posted drag to pid \(aim.pid) window \(aim.window) from screen (\(Int(start.x)), \(Int(start.y))) to (\(Int(end.x)), \(Int(end.y))) (real pointer, app brought forward; not driver-verified, confirm with a screenshot).",
                                        effect: "unverifiable", route: "cgevent", poster.evidence.merging(["path": .string("cgevent"), "verified": .bool(false)]) { $1 })
        }
    }

    func scroll(_ request: ComputerInputRequest) async throws -> JSONValue {
        try await attempt {
            let args = request.arguments
            try await requireRealInput()
            let direction = (args.string("direction") ?? "").lowercased()
            let page = args.string("by") == "page"
            guard let wheel = PointerPlans.wheel(direction: direction, page: page) else {
                throw ComputerRefusal("invalid_argument", "scroll needs a direction: up, down, left or right.")
            }
            let amount = min(max(args.int("amount") ?? Self.defaultScrollAmount, 1), PointerPlans.maxNotches)
            let by = page ? "page" : "line"
            let cueDirection = CursorCue.Direction(rawValue: direction) ?? .down
            if args.double("x") != nil || args.double("screen_x") != nil || request.target?.resolved != nil {
                let aim = try await aimAtPoint(request)
                let poster = try EventPoster(real: real, pointer: true)
                await cursor.show(.scroll(cueDirection), at: aim.point)
                try await withGesture(aim, poster) { home in
                    try await approach(from: home, aim, poster)
                    try await wheelNotches(wheel, amount, at: aim.point, poster)
                }
                return ComputerReply.action("Sent \(direction) scroll by \(by) × \(amount) via pixel wheel at screen (\(Int(aim.point.x)), \(Int(aim.point.y))) (real pointer, app brought forward; not driver-verified, confirm with a screenshot).",
                                            effect: "unverifiable", route: "cgevent", poster.evidence.merging(["path": .string("cgevent"), "verified": .bool(false)]) { $1 })
            }
            // Without a point there is no wheel target; the focused scroller takes arrow or page keys, as a person would use them.
            let key = ["down": page ? "pagedown" : "down", "up": page ? "pageup" : "up", "left": "left", "right": "right"][direction] ?? "down"
            let chord = try ComputerKeys.chord(key: key, modifiers: [])
            let target = try keyboardTarget(request)
            try await bringForward(pid: target.pid, window: target.windowID)
            await cursor.show(.scroll(cueDirection), at: nil)
            let sent = try await withKeys(target) { poster in
                try await requireFront(target.pid)
                for _ in 0..<amount {
                    try await tap(code: chord.code, flags: chord.flags, poster)
                    try await pause(Self.scrollKeyGap)
                }
            }
            return ComputerReply.action("Sent \(direction) scroll by \(by) × \(amount) via keystroke (real keyboard, app brought forward; not driver-verified, confirm with a screenshot).",
                                        effect: "unverifiable", route: "key_events", sent.extra.merging(["path": .string("key_events"), "verified": .bool(false)]) { $1 })
        }
    }

    func moveCursor(_ request: ComputerInputRequest) async throws -> JSONValue {
        try await attempt {
            let args = request.arguments
            guard request.target != nil else {
                guard let x = args.double("x"), let y = args.double("y") else { throw ComputerRefusal("invalid_argument", "move_cursor needs x and y.") }
                await cursor.show(.hover, at: CGPoint(x: x, y: y))
                return ComputerReply.success("Agent cursor moved to (\(Int(x)), \(Int(y))).", ["x": .number(x), "y": .number(y), "effect": .string("unverifiable")])
            }
            try await requireRealInput()
            let aim = try await aimAtPoint(request)
            let poster = try EventPoster(real: real, pointer: true)
            try await withGesture(aim, poster) { home in
                try await approach(from: home, aim, poster)
                await cursor.show(.hover, at: aim.point)
                try await pause(Self.hoverDwell)
            }
            return ComputerReply.action("Moved the real pointer to screen (\(Int(aim.point.x)), \(Int(aim.point.y))) in window \(aim.window) and held it there briefly.", effect: "unverifiable", route: "cgevent", poster.evidence)
        }
    }

    // MARK: Gestures

    /// Brings the target forward, checks that its window is what the gesture's first point lands on and that the app is still in front, then runs `body` under the session's takeover watch,
    /// which also sees the user between gestures. `body` gets where the pointer was, which the gesture starts from, and the pointer is left where the gesture ended.
    private func withGesture(_ aim: PointerAim, _ poster: EventPoster, _ body: (CGPoint) async throws -> Void) async throws {
        try await surface(aim)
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

    /// The window on top of the aim point when another app owns it. The app's own windows there (a sheet, popover, panel or its chrome) are the target.
    private func blocker(_ aim: PointerAim) -> (window: Int, pid: pid_t)? {
        guard !aim.anywhere, let top = windows.topmost(at: aim.point), top.pid != aim.pid else { return nil }
        return top
    }

    /// A blocker is read again after `occlusionSettle`, because the window list trails an app that is opening or replacing a window (an update dialog, then a first-run window).
    /// One that is still there and belongs to a background app is raised past once before the point is refused.
    private func surface(_ aim: PointerAim) async throws {
        try await bringForward(pid: aim.pid, window: aim.routed)
        if blocker(aim) != nil {
            try await pause(Self.occlusionSettle)
            if let top = blocker(aim), await real.isFrontmost(pid: aim.pid), !(await real.isFrontmost(pid: top.pid)) {
                try await bringForward(pid: aim.pid, window: aim.routed)
                try await pause(Self.occlusionSettle)
            }
            if let top = blocker(aim) {
                let owner = "Another app's window (pid \(top.pid))"
                throw ComputerRefusal("target_occluded", "\(owner) (window \(top.window)) is on top of that point even with the app forward, so nothing was clicked.", next: "get_window_state")
            }
        }
        guard await real.isFrontmost(pid: aim.pid) else {
            throw ComputerRefusal("foreground_unavailable", "The app (pid \(aim.pid)) lost the front before the input was sent, so nothing was sent.", ["reason": .string("activation_lost")])
        }
    }

    /// The real pointer to the aim point along the path a hand would take, squeezed to `MotionPlan.pointerBudget`.
    private func approach(from home: CGPoint, _ aim: PointerAim, _ poster: EventPoster) async throws {
        try await movePointer(HumanMotion.plan(from: home, to: aim.point, targetWidth: aim.width, seed: Self.freshSeed()).capped(at: MotionPlan.pointerBudget), poster, kind: .move, clickState: 0)
    }

    /// Posts the plan's samples as events at their wall-clock times. The pointer's first sample is where it already is, so it is not posted. A drag shows its path on the cursor.
    private func movePointer(_ plan: MotionPlan, _ poster: EventPoster, kind: PointerStep.Kind, clickState: Int64) async throws {
        let start = ContinuousClock.now
        for sample in plan.samples.dropFirst() {
            try await wait(until: start + .seconds(sample.t), poster)
            try poster.mouse(PointerStep(kind: kind, point: sample.point, clickState: clickState))
            if kind == .drag { await cursor.show(.drag, at: sample.point) }
        }
    }

    /// Press, a short hold, the planned path as drags, a settle, release. The release goes out even when the gesture is cut short.
    private func realDrag(from start: CGPoint, to end: CGPoint, duration: Duration?, _ poster: EventPoster) async throws {
        let timing = DragTiming.make(seed: Self.freshSeed())
        var path = HumanMotion.plan(from: start, to: end, seed: Self.freshSeed(), overshoot: false)
        if let duration { path = path.retimed(to: Double(duration.components.seconds) + Double(duration.components.attoseconds) * 1e-18) }
        try await pause(ClickTiming.make(count: 1, seed: Self.freshSeed(), doubleClickInterval: NSEvent.doubleClickInterval).reaction)
        try poster.mouse(PointerStep(kind: .down, point: start, clickState: 1))
        do {
            try await pause(timing.preHold)
            try await movePointer(path, poster, kind: .drag, clickState: 1)
            try await pause(timing.settle)
            try poster.mouse(PointerStep(kind: .up, point: end, clickState: 1))
        } catch {
            try? poster.mouse(PointerStep(kind: .up, point: end, clickState: 1), checked: false)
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

    /// Posts `steps` in order. The release always follows a press, even when the task is cancelled halfway, so the target never keeps a button held.
    private func play(_ steps: [PointerStep], _ poster: EventPoster) async throws {
        var held: PointerStep?
        do {
            for step in steps {
                try poster.mouse(step)
                if step.kind == .down { held = step }
                if step.kind == .up { held = nil }
                try await pause(step.delayAfter)
            }
        } catch {
            if var release = held {
                release.kind = .up
                try? poster.mouse(release, checked: false)
            }
            throw error
        }
    }

    private func wheelNotches(_ wheel: (vertical: Int32, horizontal: Int32), _ amount: Int, at point: CGPoint, _ poster: EventPoster) async throws {
        try poster.mouse(PointerStep(kind: .move, point: point, clickState: 0))
        try await pause(Self.wheelPrimeGap)
        for _ in 0..<amount {
            try poster.wheel(vertical: wheel.vertical, horizontal: wheel.horizontal, at: point)
            try await pause(PointerPlans.wheelGap)
        }
    }

    /// Holds modifier keys, in order, around a gesture and releases them in reverse even when it fails. Mouse flags alone are not a modifier state
    /// every AppKit host reads (Finder's collection views), so the real key transitions go out too.
    private func hold(_ modifiers: [ComputerModifier], _ poster: EventPoster, _ gesture: () async throws -> Void) async throws {
        var flags = CGEventFlags()
        var pressed: [ComputerModifier] = []
        func release() { poster.flags = CGEventFlags(); for modifier in pressed.reversed() { flags.remove(modifier.flag); try? poster.key(modifier.code, down: false, flags: flags, text: nil, checked: false) } }
        do {
            for modifier in modifiers where !pressed.contains(modifier) {
                flags.insert(modifier.flag)
                try poster.key(modifier.code, down: true, flags: flags, text: nil)
                pressed.append(modifier)
                try await pause(Self.modifierLead)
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
        /// The window id for the front, which a windowless aim has none of.
        var routed: Int? { window == 0 ? nil : window }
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
    private func resolveWindow(_ request: ComputerInputRequest, windowless: Bool = false) throws -> ResolvedWindow {
        guard let target = request.target else { throw ComputerRefusal("invalid_argument", "\(request.tool) needs a pid and window_id, or an element_token.") }
        guard let window = target.windowID else {
            // A point on the menu bar belongs to the app, which may have no window at all.
            if windowless { return ResolvedWindow(pid: target.pid, id: 0, frame: ComputerWindowFrame(pid: target.pid, bounds: .zero, isOnScreen: true)) }
            throw ComputerRefusal("window_id_required", "A \(request.tool) is addressed to one exact window. Call windows for its id, then get_window_state, and retry.", next: "list_windows")
        }
        return ResolvedWindow(pid: target.pid, id: window, frame: try liveFrame(of: window, pid: target.pid))
    }

    private func liveFrame(of window: Int, pid: pid_t) throws -> ComputerWindowFrame {
        guard let frame = windows.frame(of: window), frame.bounds.width > 0, frame.bounds.height > 0 else {
            throw ComputerRefusal("px_window_not_found", "Window \(window) has no live frame, so nothing was sent. Call windows for the current window, then get_window_state on it.", next: "list_windows")
        }
        guard frame.pid == pid else {
            throw ComputerRefusal("window_target_not_found", "window_id \(window) belongs to another process than pid \(pid) (a panel service, for a sandboxed app's Open or Save panel), so nothing was sent.", next: "list_windows")
        }
        guard frame.isOnScreen else {
            throw ComputerRefusal("background_unavailable", "Window \(window) is not on screen (minimized, hidden or on another Space), so input cannot reach it. Nothing was sent, and Rick never acts on a different app in its place.", ["reason": .string("window_not_on_screen")])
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

    /// Whether a point is in the window or in a part of it drawn as a window of its own (see `ComputerWindows.chrome`), where a browser's tab strip and toolbar are in full screen.
    private func within(_ window: ResolvedWindow, _ point: CGPoint) -> Bool {
        window.frame.bounds.contains(point) || windows.chrome(of: window.id).contains { $0.bounds.contains(point) }
    }

    /// The center of an element read live, as an aim: the saved frame is wrong once the window has scrolled or moved.
    private func aimed(at resolved: ResolvedElement, in window: ResolvedWindow) async throws -> PointerAim {
        let element = resolved.element
        var rect = await ComputerBlocking.run { element.node().frame }
        if let found = rect, !within(window, CGPoint(x: found.midX, y: found.midY)) {
            rect = await ComputerBlocking.run { element.actions().contains("AXScrollToVisible") && element.perform("AXScrollToVisible") == .done ? element.node().frame : nil } ?? found
        }
        guard let rect, rect.width > 0, rect.height > 0 else {
            throw ComputerRefusal("element_bounds_unavailable", "The element has no on-screen bounds, so it cannot be clicked.", next: "get_window_state")
        }
        let point = CGPoint(x: rect.midX, y: rect.midY)
        guard within(window, point) else {
            throw ComputerRefusal("element_not_visible", "The element is outside window \(window.id), so nothing was sent.", next: "get_window_state")
        }
        return PointerAim(pid: window.pid, window: window.id, frame: window.frame, point: point, width: min(rect.width, rect.height))
    }

    /// The center of an element read live, wherever its window is: where a drag is dropped.
    private func liveCenter(of resolved: ResolvedElement) async throws -> CGPoint {
        let element = resolved.element
        guard let rect = await ComputerBlocking.run({ element.node().frame }), rect.width > 0, rect.height > 0 else {
            throw ComputerRefusal("element_bounds_unavailable", "The element to drop on has no on-screen bounds, so nothing was sent.", next: "get_window_state")
        }
        return CGPoint(x: rect.midX, y: rect.midY)
    }

    /// An element's center, a screen point, or a screenshot pixel mapped to screen points. An element's frame is read again from the app, since the one saved at look
    /// time is wrong once the window has scrolled or moved, and one that cannot be read is refused rather than aimed at from the saved frame. An element outside the window is asked to scroll itself into view, and refused if it still is.
    private func aimAtPoint(_ request: ComputerInputRequest) async throws -> PointerAim {
        let screen = request.arguments.double("screen_x").flatMap { x in request.arguments.double("screen_y").map { CGPoint(x: x, y: $0) } }
        let window = try resolveWindow(request, windowless: screen != nil)
        if let screen {
            return PointerAim(pid: window.pid, window: window.id, frame: window.frame, point: screen,
                              width: request.arguments.double("screen_width").map { CGFloat($0) } ?? HumanMotion.defaultTargetWidth, anywhere: true)
        }
        if let resolved = request.target?.resolved { return try await aimed(at: resolved, in: window) }
        guard let x = request.arguments.double("x"), let y = request.arguments.double("y") else {
            throw ComputerRefusal("invalid_argument", "\(request.tool) needs a token, or x and y from a screenshot.")
        }
        let point = try pixelFrame(request, window).screenPoint(x: x, y: y)
        guard window.frame.bounds.contains(point) else {
            throw ComputerRefusal("point_outside_window", "(\(Int(x)), \(Int(y))) is outside window \(window.id), so nothing was sent.", next: "get_window_state")
        }
        return PointerAim(pid: window.pid, window: window.id, frame: window.frame, point: point)
    }

    func show(_ action: CursorAction, at point: CGPoint?) async { await cursor.show(action, at: point) }

    /// The session ended: the takeover watch stops and the pointer's place is forgotten. The app Rick worked in stays in front.
    func finish() async { session.reset() }

    // MARK: Refusals

    /// Refused while the real pointer is switched off, since every gesture and key is real input.
    private func requireRealInput() async throws {
        guard await realPointer() else {
            throw ComputerRefusal("foreground_unavailable", "Bringing an app forward and using the real pointer and keyboard is switched off (app_control in settings.json), so clicks, typing and keys are not available. Nothing was sent. Use set_value, menu or window, or ask the user to do this step.",
                                  ["reason": .string("real_pointer_disabled")])
        }
    }

    /// Refusals become the reply the driver's tool returns; cancellation and other errors pass through.
    private func attempt(_ body: () async throws -> JSONValue) async throws -> JSONValue {
        do { return try await body() }
        catch let refusal as ComputerRefusal { return refusal.reply }
        catch let error as ComputerKeyError { return ComputerRefusal("invalid_argument", error.message).reply }
    }
}
