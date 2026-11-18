import AppKit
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

    /// Two keys conflict when one physical key can press both, so Option and Right Option do.
    func conflicts(with other: PushToTalkKey) -> Bool { !keyCodes.isDisjoint(with: other.keyCodes) }
}

struct KeyConflict: LocalizedError {
    let key: PushToTalkKey
    var errorDescription: String? { String(localized: "\(key.label) is already used for talking to Rick or for dictation. Pick another key.") }
}

/// Hold the chosen modifier alone for `holdDelay` to start listening, release to send, Esc to cancel.
/// The microphone opens on the bare press so the first words are kept, and it is let go, with what it heard thrown away unheard, the moment the press turns out to be a tap or a shortcut.
/// Any other key or a mouse click during the hold abandons it, so Option+letter shortcuts keep working.
/// A release before `holdDelay` with no other key is a tap, reported through `onTap` even while a session is already running.
/// The global monitor needs Accessibility; without it the gesture works only while Rick is frontmost.
@MainActor
final class PushToTalkMonitor {
    static let escapeKeyCode: UInt16 = 53
    private static let tracked: NSEvent.ModifierFlags = [.shift, .control, .option, .command, .function]

    private let voice: VoiceController
    private let holdDelay: Duration
    private let sleep: @Sendable (Duration) async throws -> Void
    private let heldModifiers: () -> NSEvent.ModifierFlags
    private let pollInterval: Duration
    private(set) var key = PushToTalkKey.option
    var onTap: (() -> Void)?
    /// The bare press of an idle session, before the hold is decided, so what the reply needs, the speech output and the memory, can warm up meanwhile.
    var onPress: (() -> Void)?
    private var monitors: [Any] = []
    private var holding = false
    private var listeningByHold = false
    private var holdTask: Task<Void, Never>?
    private var watchdog: Task<Void, Never>?

    init(voice: VoiceController, holdDelay: Duration = .milliseconds(350), pollInterval: Duration = .milliseconds(100),
         sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
         heldModifiers: @escaping () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags }) {
        self.voice = voice; self.holdDelay = holdDelay; self.pollInterval = pollInterval
        self.sleep = sleep; self.heldModifiers = heldModifiers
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

    private func press() {
        let idle = voice.phase == .idle || voice.phase == .notice
        guard !holding, idle || onTap != nil else { return }
        holding = true
        if idle { voice.listenAhead(); onPress?() }
        holdTask = Task { [weak self, holdDelay, sleep] in
            try? await sleep(holdDelay)
            guard let self, !Task.isCancelled, holding else { return }
            guard idle else { holding = false; return }
            listeningByHold = true
            voice.begin(source: .hold)
            watchForMissedRelease()
        }
    }

    private func release() { end(send: true) }
    private func abandon() { end(send: false) }

    private func end(send: Bool) {
        holdTask?.cancel(); watchdog?.cancel()
        let (wasListening, wasHolding) = (listeningByHold, holding)
        (holding, listeningByHold) = (false, false)
        guard wasListening else {
            voice.discardAhead()
            if send, wasHolding { onTap?() }
            return
        }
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
        let mask: NSEvent.EventTypeMask = [.flagsChanged, .keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] event in
            guard !RickInputTag.isOwn(event.cgEvent) else { return }
            let (type, code, flags) = (event.type, DictationController.keyCode(of: event), event.modifierFlags)
            _ = MainActor.assumeIsolated { self?.route(type: type, keyCode: code, flags: flags) }
        }) { monitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
            guard !RickInputTag.isOwn(event.cgEvent) else { return event }
            let (type, code, flags) = (event.type, DictationController.keyCode(of: event), event.modifierFlags)
            let consumed = MainActor.assumeIsolated { self?.route(type: type, keyCode: code, flags: flags) ?? false }
            return consumed ? nil : event
        }) { monitors.append(local) }
    }

    /// Registers the monitors again, for a global one added before Accessibility was granted never hears a key.
    func reinstall() {
        guard !monitors.isEmpty, !holding else { return }
        abandon()
        uninstall()
        install()
    }

    private func uninstall() {
        monitors.forEach(NSEvent.removeMonitor)
        monitors = []
    }

    @discardableResult
    func route(type: NSEvent.EventType, keyCode: UInt16, flags: NSEvent.ModifierFlags) -> Bool {
        if type == .flagsChanged { flagsChanged(keyCode: keyCode, flags: flags); return false }
        if type == .keyDown { return keyDown(keyCode: keyCode) }
        if holding { abandon() }
        return false
    }
}
