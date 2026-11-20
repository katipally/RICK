import CoreGraphics
import Foundation

/// The agent cursor's rules, kept apart from AppKit state so each one can be tested alone.

struct StackEntry: Equatable, Sendable {
    let id: Int
    /// `CGWindowLayer`, which is the window's `NSWindow.Level` raw value.
    let layer: Int
    /// Quartz bounds, to tell whether the window covers the cursor's point. `.null` covers nothing.
    var bounds: CGRect = .null
}

/// Where the cursor window sits in the window stack.
enum CursorStacking: Equatable {
    /// Directly above `window`, at that window's own level, so a third window in front of the target stays in front of the cursor.
    /// `raise` when nothing at that level is above the target: an order request relative to a window that is already frontmost can be ignored.
    case above(window: Int, level: Int, raise: Bool)
    /// Above every normal window, for the real pointer (the app is forward and the cursor must stay visible) and when there is no target at all.
    case floating
    /// Not drawn: the target is gone from the screen, or another window at its level covers the cursor's point, and drawing over the person's own app is worse than no cursor.
    case hidden

    /// `windows` are the on-screen windows front to back, without the cursor's own or Rick's. `point` is where the cursor is, in Quartz space. O(windows).
    static func decide(realPointer: Bool, target: Int?, windows: [StackEntry], point: CGPoint? = nil) -> CursorStacking {
        guard !realPointer, let target else { return .floating }
        guard let index = windows.firstIndex(where: { $0.id == target }) else { return .hidden }
        let level = windows[index].layer
        // Only a window at the target's own level can cover it: the cursor sits directly above the target, so a menu bar, Dock or palette in front is above the cursor and hides it where it overlaps.
        if let point, windows[..<index].contains(where: { $0.layer == level && $0.bounds.contains(point) }) { return .hidden }
        return .above(window: target, level: level, raise: !windows[..<index].contains { $0.layer == level })
    }
}

/// The menu bar is a window of its own at `kCGMainMenuWindowLevel`, above every app window, so a cursor stacked above an app's window would hide under it.
/// Stacking above the bar's window shows the cursor on a menu title. O(windows).
enum MenuBarWindow {
    static let layer = 24

    static func id(at point: CGPoint, in windows: [WindowRecord]) -> Int? {
        windows.first { $0.layer == layer && $0.alpha > 0 && $0.bounds.contains(point) }?.windowID
    }
}

/// What the cursor may animate. Reduce Motion drops everything that travels or scales and keeps a short fade.
struct CursorEffects: Equatable {
    var trail: Bool
    var squish: Bool
    var float: Bool
    var ripple: Bool
    var fadeIn: TimeInterval
    var fadeOut: TimeInterval

    static func policy(reduceMotion: Bool) -> CursorEffects {
        reduceMotion ? CursorEffects(trail: false, squish: false, float: false, ripple: false, fadeIn: 0.12, fadeOut: 0.15)
                     : CursorEffects(trail: true, squish: true, float: true, ripple: true, fadeIn: 0.12, fadeOut: 0.4)
    }
}

/// The small label beside the arrow. Typing wins over a key chip, which wins over the name; the name shows only while the real pointer or keyboard is in use.
enum CursorChip: Equatable {
    case rick, typing
    case keys(String)

    static func shown(realInput: Bool, typing: Bool, keys: String? = nil) -> CursorChip? {
        if typing { return .typing }
        if let keys { return .keys(keys) }
        return realInput ? .rick : nil
    }
}

/// A key or chord as the chip writes it: modifiers as their symbols in the order macOS menus use, then the key.
enum KeyChipLabel {
    private static let modifiers: [(names: Set<String>, symbol: String)] = [
        (["ctrl", "control"], "⌃"), (["option", "alt"], "⌥"), (["shift"], "⇧"), (["cmd", "command", "super", "meta", "win"], "⌘"), (["fn"], "fn")
    ]
    private static let keys: [String: String] = [
        "return": "↩", "enter": "↩", "tab": "⇥", "space": "␣", "delete": "⌫", "backspace": "⌫", "escape": "⎋", "esc": "⎋", "del": "⌦",
        "left": "←", "right": "→", "up": "↑", "down": "↓", "pageup": "PgUp", "pagedown": "PgDn", "home": "Home", "end": "End", "capslock": "⇪"
    ]

    /// `names` mixes modifier names and keys in any order, as `hotkey` takes them; the last non-modifier is the key. O(names).
    static func label(_ names: [String]) -> String {
        let held = names.map { $0.lowercased() }
        let symbols = modifiers.filter { entry in held.contains { entry.names.contains($0) } }.map(\.symbol).joined()
        guard let key = names.last(where: { name in !modifiers.contains { $0.names.contains(name.lowercased()) } }) else { return symbols }
        return symbols + (keys[ComputerKeys.canonical(key)] ?? key.uppercased())
    }

    static func label(key: String, modifiers names: [String]) -> String { label(names + [key]) }
}

enum CursorLook {
    static let glowOpacity: (light: Float, dark: Float) = (0.5, 0.75)
    static let edgeOpacity: (light: Float, dark: Float) = (0.3, 0.45)
    /// Share of the arrow's size the click press shrinks it to.
    static let squishScale: CGFloat = 0.88
    static let press: TimeInterval = 0.09
    static let ripple: TimeInterval = 0.5
    static let ripplePeak: Float = 0.2
    /// A stalled turn's safety net, not a per-action fade: the cursor stays through the model's thinking between actions and is cleared when the turn ends (`DesktopOverlay.hide`).
    static let idleDelay: Duration = .seconds(30)
    /// How long a `CursorCue` stays beside the cursor.
    static let cue: Duration = .milliseconds(900)
}

/// The cursor window: the arrow tip, its glow, the click ripple and the tail all stay within `reach` of the tip; the chip hangs below and to the right.
enum CursorSurface {
    static let reach: CGFloat = 32
    /// From the tip to the chip's top-left corner, rightwards and downwards.
    static let chipGap = CGPoint(x: 12, y: 14)
    static let margin: CGFloat = 2

    /// Window size and where the tip sits in it, in AppKit's bottom-left space.
    static func layout(chip: CGSize) -> (size: CGSize, tip: CGPoint) {
        let below = max(reach, chipGap.y + chip.height + margin)
        let right = max(reach, chipGap.x + chip.width + margin)
        return (CGSize(width: reach + right, height: reach + below), CGPoint(x: reach, y: below))
    }

    static func chipOrigin(tip: CGPoint, chip: CGSize) -> CGPoint { CGPoint(x: tip.x + chipGap.x, y: tip.y - chipGap.y - chip.height) }
}

/// Follows a `MotionPlan` by the clock, not by counting frames: each tick asks the plan where the cursor is at the time that frame will be shown,
/// so a slow frame skips ahead and the plan still ends on time. The caller supplies the ticks (a display link); tests supply a clock.
@MainActor
final class MotionPlayer {
    private struct Run {
        let id: Int
        let plan: MotionPlan
        let began: TimeInterval
        let frame: (CGPoint, TimeInterval) -> Void
        let finished: () -> Void
    }

    /// How long past a plan's arrival a run waits for display frames before it is ended anyway.
    static let frameGrace: TimeInterval = 0.25

    private let clock: () -> TimeInterval
    private let sleep: @Sendable (TimeInterval) async throws -> Void
    private var run: Run?
    private var counter = 0

    var isPlaying: Bool { run != nil }

    init(clock: @escaping () -> TimeInterval, sleep: @escaping @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.clock = clock; self.sleep = sleep
    }

    /// Begins `plan` and shows its first point now. A plan already running is finished at once.
    func start(_ plan: MotionPlan, frame: @escaping (CGPoint, TimeInterval) -> Void, finished: @escaping () -> Void) {
        stop()
        counter += 1
        let now = clock()
        run = Run(id: counter, plan: plan, began: now, frame: frame, finished: finished)
        frame(plan.start, now)
    }

    /// Shows where the plan is at `time`. Ends the run on the frame at or past the plan's arrival, which always shows the end point.
    func tick(_ time: TimeInterval) {
        guard let run else { return }
        let t = time - run.began
        run.frame(run.plan.point(at: t), time)
        if t >= run.plan.arrival { stop() }
    }

    /// Finishes the run, if it is `id` (or any run when nil), where it stands.
    func stop(_ id: Int? = nil) {
        guard let current = run, id == nil || id == current.id else { return }
        run = nil
        current.finished()
    }

    /// Returns when the plan has arrived or the task is cancelled, whichever is first. A display that is asleep or locked sends no frames, so a watchdog ends
    /// this run, and only this one, `frameGrace` after the plan should have arrived.
    func play(_ plan: MotionPlan, frame: @escaping (CGPoint, TimeInterval) -> Void) async {
        guard !Task.isCancelled else { return }
        let id = counter + 1
        let watchdog = Task { [weak self, sleep = self.sleep] in
            guard (try? await sleep(plan.arrival + Self.frameGrace)) != nil, !Task.isCancelled else { return }
            self?.stop(id)
        }
        defer { watchdog.cancel() }
        await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<Void, Never>) in
                start(plan, frame: frame) { done.resume() }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.stop(id) }
        }
    }
}
