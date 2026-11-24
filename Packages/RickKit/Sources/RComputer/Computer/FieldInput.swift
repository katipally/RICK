import AppKit
import CoreGraphics
import Foundation
import os

/// Borrows the pasteboard for one paste and gives it back whole, unless something else was copied in the meantime. Every borrow of the user's pasteboard goes through
/// `system`, one at a time, so two pastes never take each other's text for the clipboard to restore.
final class BorrowedPaste: Sendable {
    /// How long the text stays on the pasteboard after the key press, for an app that reads it late. Not measured; it is off the caller's path, so it errs long.
    static let settle = Duration.milliseconds(500)
    static let system = BorrowedPaste(clipboard: SystemClipboard())
    let clipboard: any ClipboardHost
    private let settling: Duration
    private let gate = Gate()
    /// Gives the pasteboard back and lets the next paste in. Set from the moment the text is on the pasteboard until it is given back, so the end of the app can run it.
    private let owed = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    private let observing = OSAllocatedUnfairLock(initialState: false)

    init(clipboard: any ClipboardHost, settle: Duration = BorrowedPaste.settle) { self.clipboard = clipboard; self.settling = settle }

    /// Runs `press` with `text` on the pasteboard, marked transient and concealed so clipboard managers skip it.
    /// Returns once `press` has, and puts the pasteboard back `settle` later in the background. A failed `press` puts it back at once.
    /// False, with the pasteboard untouched, when what it holds cannot be read back whole.
    func run(_ text: String, settle: Duration? = nil, press: () async throws -> Void) async throws -> Bool {
        observeTermination()
        await gate.enter()
        guard let saved = clipboard.contents() else { gate.leave(); return false }
        let clipboard = clipboard
        // The count `write` returns is the pasteboard's own, taken with the clearing, so a copy made right after it is never taken for ours.
        let mark = clipboard.write([["public.utf8-plain-text": Data(text.utf8), "org.nspasteboard.TransientType": Data(), "org.nspasteboard.ConcealedType": Data()]])
        let giveBack = OSAllocatedUnfairLock(initialState: true)
        let (gate, owed) = (gate, owed)
        let restore: @Sendable () -> Void = {
            guard giveBack.withLock({ let pending = $0; $0 = false; return pending }) else { return }
            if clipboard.changeCount == mark { _ = clipboard.write(saved) }
            owed.withLock { $0 = nil }
            gate.leave()
        }
        owed.withLock { $0 = restore }
        do { try await press() } catch { restore(); throw error }
        let wait = settle ?? settling
        Task { try? await Task.sleep(for: wait); restore() }
        return true
    }

    /// Returns when no pasteboard is waiting to be given back.
    func idle() async {
        await gate.enter()
        gate.leave()
    }

    /// The end of the app does not wait for the settle time, so what is owed goes back now.
    func giveBackNow() { owed.withLock { $0 }?() }

    private func observeTermination() {
        guard observing.withLock({ let first = !$0; $0 = true; return first }) else { return }
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: nil) { [weak self] _ in self?.giveBackNow() }
    }

    /// One holder at a time; the rest wait their turn in order.
    private final class Gate: Sendable {
        private let state = OSAllocatedUnfairLock(initialState: (held: false, waiting: [CheckedContinuation<Void, Never>]()))

        func enter() async {
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                let free = state.withLock { state -> Bool in
                    if state.held { state.waiting.append(continuation); return false }
                    state.held = true
                    return true
                }
                if free { continuation.resume() }
            }
        }

        func leave() {
            let next = state.withLock { state -> CheckedContinuation<Void, Never>? in
                guard !state.waiting.isEmpty else { state.held = false; return nil }
                return state.waiting.removeFirst()
            }
            next?.resume()
        }
    }
}

/// Puts text into the app in front with the real keyboard. Both routes stop at once if `pid` leaves the front.
public enum FieldInput {
    public struct Refused: Error { public let reason: String }

    /// How a run of typing ended: how many of its characters went in, and why it stopped when it did not finish.
    public struct Typed: Sendable, Equatable {
        public let landed: Int
        public let total: Int
        public let stopped: String?
        public var isWhole: Bool { landed == total }
    }

    /// At human speed 4,000 characters would hold the keyboard for minutes.
    static let typingBase = 0.012
    static let typingChunk = 8
    static let maxTypedCharacters = 4_000

    private static let systemHost = SystemRealPointerHost()

    /// Command-V. Throws only before the chord is posted. Returns false when the pasteboard could not be borrowed or the V key is unknown, so the caller can type instead.
    public static func paste(_ text: String, into pid: pid_t) async throws -> Bool {
        try await paste(text, into: pid, host: systemHost, pasteboard: .system)
    }

    static func paste(_ text: String, into pid: pid_t, host: any RealPointerHost, pasteboard: BorrowedPaste) async throws -> Bool {
        guard let chord = ComputerKeys.command("v", layout: await SystemKeyboardLayouts().keymap()) else { return false }
        return try await pasteboard.run(text) { try await press(chord, into: pid, host: host) }
    }

    /// Presses `chord` once, modifiers held around it. Throws `Refused` before posting anything if `pid` is not in front.
    static func press(_ chord: ComputerKeyChord, into pid: pid_t) async throws {
        try await press(chord, into: pid, host: systemHost)
    }

    static func press(_ chord: ComputerKeyChord, into pid: pid_t, host: any RealPointerHost) async throws {
        try await requireFront(pid, host)
        for modifier in chord.modifiers { post(modifier.code, down: true, flags: chord.flags, host: host) }
        defer {
            post(chord.code, down: false, flags: chord.flags, host: host)
            for modifier in chord.modifiers.reversed() { post(modifier.code, down: false, flags: [], host: host) }
        }
        post(chord.code, down: true, flags: chord.flags, host: host)
        try? await Task.sleep(for: .milliseconds(30))
    }

    /// Types `text` as Unicode payloads at a fast human rhythm. Line breaks become spaces: typing never presses Return.
    /// Throws only before the first key. Once typing has begun, a run that stops (the app left the front, the task was cancelled) says how far it got.
    public static func type(_ text: String, into pid: pid_t) async throws -> Typed {
        try await type(text, into: pid, host: systemHost, seed: .random(in: .min ... .max))
    }

    static func type(_ text: String, into pid: pid_t, host: any RealPointerHost, seed: UInt64) async throws -> Typed {
        let flat = text.map { $0.isNewline ? " " : String($0) }.joined()
        guard flat.count <= maxTypedCharacters else { throw Refused(reason: "Too long to type") }
        let keys = flat.map { TypedKey.resolve($0) }
        return await play(HumanTyping.plan(keys, seed: seed, base: typingBase), characters: keys.count, into: pid, host: host)
    }

    /// Plays `events` at their times. Whatever is down when it stops, for any reason, is let go.
    static func play(_ events: [KeyEvent], characters: Int, into pid: pid_t, host: any RealPointerHost) async -> Typed {
        let origin = ContinuousClock.now
        var held = HeldKeys()
        var landed = 0, checked = -1
        defer { for up in held.releases { post(up.code, down: false, flags: [], text: up.text, host: host) } }
        do {
            for event in events {
                if event.index - checked >= typingChunk { checked = event.index; try await requireFront(pid, host) }
                try await Task.sleep(until: origin + .seconds(event.at))
                post(event.code, down: event.down, flags: event.flags, text: event.text, host: host)
                held.note(event)
                if event.down, !event.isModifier { landed = event.index + 1 }
            }
            return Typed(landed: characters, total: characters, stopped: nil)
        } catch {
            return Typed(landed: landed, total: characters, stopped: (error as? Refused)?.reason ?? "The typing was cancelled")
        }
    }

    private static func requireFront(_ pid: pid_t, _ host: any RealPointerHost) async throws {
        guard await host.isFrontmost(pid: pid) else { throw Refused(reason: "The app lost the front") }
    }

    private static func post(_ code: CGKeyCode, down: Bool, flags: CGEventFlags, text: String? = nil, host: any RealPointerHost) {
        guard let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down) else { return }
        event.flags = flags
        event.setIntegerValueField(.eventSourceUserData, value: RickInputTag.value)
        if let text { let units = Array(text.utf16); event.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units) }
        host.post(event)
    }
}
