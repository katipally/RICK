import AppKit
import Observation
import RComputer

/// Modifier keys that can be held to talk. `flagsChanged` reports which physical key moved through its key code,
/// so the two Option and two Control keys are distinguishable; there is one Fn key.
enum PushToTalkKey: String, CaseIterable, Identifiable {
    case option, rightOption, control, fn
    var id: String { rawValue }

    var label: String {
        switch self { case .option: String(localized: "Option", comment: "Keyboard key name"); case .rightOption: String(localized: "Right Option", comment: "Keyboard key name"); case .control: String(localized: "Control", comment: "Keyboard key name"); case .fn: String(localized: "Fn", comment: "Keyboard key name") }
    }
    var keyCodes: Set<UInt16> {
        switch self { case .option: [58, 61]; case .rightOption: [61]; case .control: [59, 62]; case .fn: [63] }
    }
    var flag: NSEvent.ModifierFlags {
        switch self { case .option, .rightOption: .option; case .control: .control; case .fn: .function }
    }
}

/// Hold the chosen modifier alone for `holdDelay` to start listening, release to send, Esc to cancel.
/// The microphone opens once the key has stood alone for `listenAheadGrace`, so the first words are kept and a shortcut that starts with this key never opens it. It is let go, with what it heard thrown away unheard, the moment the press turns out to be a tap or a shortcut.
/// It opens with voice processing while Rick speaks or a spoken reply is under way, so Rick's own voice never reaches the transcript, and plain otherwise (`SpeechAnalyzerEngine.listenAhead`).
/// Keys the system swallows never reach the monitors, so before listening the live modifier state must still be this key alone and no key may have gone down since the press.
/// Any other key or a mouse click during the hold abandons it, so Option+letter shortcuts keep working.
/// A release before `holdDelay` with no other key is a tap: it never listens, and calls `onTap`.
/// The composer's mic button starts the same session by a click instead of a hold: it listens at once and runs on until the pill's Stop, a pause or `VoiceController.maxListen` sends it.
/// The global monitor needs Accessibility; without it the gesture works only while Rick is frontmost.
@MainActor
final class PushToTalkMonitor {
    static let escapeKeyCode: UInt16 = 53
    /// Long enough for the other modifier of a chord to land after this one; chords pressed slower than this are caught by the checks before listening.
    static let listenAheadGrace = Duration.milliseconds(70)
    private static let tracked: NSEvent.ModifierFlags = [.shift, .control, .option, .command, .function]

    private let voice: VoiceController
    private let holdDelay: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private let heldModifiers: () -> NSEvent.ModifierFlags
    private let keyDownCount: () -> UInt32
    private let pollInterval: Duration
    private(set) var key = PushToTalkKey.option
    /// The key standing alone in an idle session, before the hold is decided, or a click on the mic button, so what the reply needs, the speech output and the memory, can warm up meanwhile.
    var onPress: (() -> Void)?
    /// A clean tap: the key went down and up before the hold was decided, and no other key, click or modifier came between.
    var onTap: (() -> Void)?
    /// Modifier changes only; they are always heard.
    private var monitors: [Any] = []
    /// Keys and clicks, heard only while a hold is open or a voice session runs, so typing and clicking elsewhere never wake the app.
    private var detailMonitors: [Any] = []
    private var following: Task<Void, Never>?
    private var holding = false
    private var listeningByHold = false
    private var holdTask: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?

    init(voice: VoiceController, holdDelay: Duration = .milliseconds(200), pollInterval: Duration = .milliseconds(100),
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         heldModifiers: @escaping () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags },
         keyDownCount: @escaping () -> UInt32 = { CGEventSource.counterForEventType(.combinedSessionState, eventType: .keyDown) }) {
        self.voice = voice; self.holdDelay = holdDelay; self.pollInterval = pollInterval
        self.sleep = sleep; self.heldModifiers = heldModifiers; self.keyDownCount = keyDownCount
    }

    /// Installs or removes the event monitors to match the setting; changing the key mid-hold abandons the hold.
    func apply(enabled: Bool, key: PushToTalkKey) {
        abandon()
        self.key = key
        if enabled { install() } else { uninstall() }
    }

    func flagsChanged(keyCode: UInt16, flags: NSEvent.ModifierFlags) {
        let flags = flags.intersection(Self.tracked)
        if flags == key.flag, key.keyCodes.contains(keyCode) { press() }
        else if flags.contains(key.flag) { abandon() }
        else { release() }
    }

    /// Returns true when the key was consumed, so a local Esc does not also close the notch.
    @discardableResult
    func keyDown(keyCode: UInt16) -> Bool {
        if keyCode == Self.escapeKeyCode, voice.isActive {
            abandon()
            voice.cancel()
            return true
        }
        if holding { abandon() }
        return false
    }

    private var canStart: Bool { !holding && (voice.phase == .idle || voice.phase == .notice) }

    /// The mic button: the same warm-up and the same session as a hold, with no key to release, so it ends by `voice.finish()` from the pill's Stop.
    /// There is no hold to decide, so nothing listens ahead of the session.
    func startByClick() {
        guard canStart else { return }
        onPress?()
        voice.begin(source: .click)
    }

    private func press() {
        guard canStart else { return }
        holding = true
        syncDetailMonitors()
        let keyDowns = keyDownCount()
        holdTask = Task { [weak self, holdDelay, sleep] in
            try? await sleep(Self.listenAheadGrace)
            guard let self, !Task.isCancelled, holding else { return }
            guard standsAlone(since: keyDowns) else { return abandon() }
            voice.listenAhead()
            onPress?()
            try? await sleep(holdDelay - Self.listenAheadGrace)
            guard !Task.isCancelled, holding else { return }
            guard standsAlone(since: keyDowns) else { return abandon() }
            listen()
        }
    }

    private func standsAlone(since keyDowns: UInt32) -> Bool {
        heldModifiers().intersection(Self.tracked) == key.flag && keyDownCount() == keyDowns
    }

    private func listen() {
        listeningByHold = true
        voice.begin(source: .hold)
        watchForMissedRelease()
    }

    private func release() {
        let tapped = holding && !listeningByHold
        end(send: true)
        if tapped { onTap?() }
    }
    private func abandon() { end(send: false) }

    private func end(send: Bool) {
        holdTask?.cancel(); watchdog?.cancel()
        let wasListening = listeningByHold
        (holding, listeningByHold) = (false, false)
        syncDetailMonitors()
        guard wasListening else { return voice.discardAhead() }
        if send { voice.finish() } else { voice.cancel() }
    }

    /// A release that happens while another app has secure input or focus never reaches the monitors.
    private func watchForMissedRelease() {
        watchdog = Task { [weak self, pollInterval] in
            while !Task.isCancelled {
                try? await Task.sleep(for: pollInterval)
                guard let self, !Task.isCancelled else { return }
                if !heldModifiers().contains(key.flag) { release() }
            }
        }
    }

    private func install() {
        guard monitors.isEmpty else { return }
        monitors = addMonitors(for: .flagsChanged)
        following = Task { [weak self] in
            guard let voice = self?.voice else { return }
            for await _ in Observations({ voice.isActive }) { self?.syncDetailMonitors() }
        }
    }

    /// Both monitors of one kind: the global one hears other apps, the local one this app and can consume the key.
    private func addMonitors(for mask: NSEvent.EventTypeMask) -> [Any] {
        let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
            guard !RickInputTag.isOwn(event.cgEvent) else { return }
            let (type, code, flags) = (event.type, Self.keyCode(of: event), event.modifierFlags)
            _ = MainActor.assumeIsolated { self?.route(type: type, keyCode: code, flags: flags) }
        })
        let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            guard !RickInputTag.isOwn(event.cgEvent) else { return event }
            let (type, code, flags) = (event.type, Self.keyCode(of: event), event.modifierFlags)
            let consumed = MainActor.assumeIsolated { self?.route(type: type, keyCode: code, flags: flags) ?? false }
            return consumed ? nil : event
        })
        return [global, local].compactMap { $0 }
    }

    /// A key or click matters only to end a hold, or for Esc to cancel a running session.
    private func syncDetailMonitors() {
        let wanted = !monitors.isEmpty && (holding || voice.isActive)
        if wanted, detailMonitors.isEmpty {
            detailMonitors = addMonitors(for: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown])
        } else if !wanted, !detailMonitors.isEmpty {
            detailMonitors.forEach(NSEvent.removeMonitor)
            detailMonitors = []
        }
    }

    /// NSEvent.keyCode raises an Objective-C exception on mouse events, which AppKit logs and answers by dropping the click.
    static func keyCode(of event: NSEvent) -> UInt16 {
        switch event.type {
        case .keyDown, .keyUp, .flagsChanged: event.keyCode
        default: 0
        }
    }

    /// Registers the monitors again, for a global one added before Accessibility was granted never hears a key.
    func reinstall() {
        guard !monitors.isEmpty, !holding else { return }
        abandon()
        uninstall()
        install()
    }

    private func uninstall() {
        following?.cancel()
        following = nil
        (monitors + detailMonitors).forEach(NSEvent.removeMonitor)
        (monitors, detailMonitors) = ([], [])
    }

    @discardableResult
    func route(type: NSEvent.EventType, keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        if type == .flagsChanged { flagsChanged(keyCode: keyCode, flags: flags); return false }
        if type == .keyDown { return keyDown(keyCode: keyCode) }
        if holding { abandon() }
        return false
    }
}
