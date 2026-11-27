import AppKit
import Carbon.HIToolbox
import Observation
import RHome

/// A system-wide key combination. Carbon hot keys need no Input Monitoring permission and work whichever app is in front.
/// One application event handler serves every registration and runs the action of the hot key id the event carries, so each combination fires only its own action.
@MainActor
final class GlobalHotKey {
    /// "RICK", which tells this app's hot keys apart from any other code's in the process.
    nonisolated static let signature = OSType(0x5249_434B)
    private static var actions: [UInt32: @MainActor () -> Void] = [:]
    private static var lastID: UInt32 = 0
    private static var handler: EventHandlerRef?
    let id: UInt32
    private var hotKey: EventHotKeyRef?

    /// `modifiers` are Carbon masks such as `cmdKey`. `exclusive` refuses a combination another app has registered instead of sharing it.
    /// Nil when the system refuses the combination, for example because another app holds it.
    init?(keyCode: Int, modifiers: Int, exclusive: Bool = false, action: @escaping @MainActor () -> Void) {
        Self.lastID &+= 1
        id = Self.lastID
        guard Self.installHandler() else { return nil }
        let options = exclusive ? OptionBits(kEventHotKeyExclusive) : OptionBits(kEventHotKeyNoOptions)
        guard RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), EventHotKeyID(signature: Self.signature, id: id), GetApplicationEventTarget(), options, &hotKey) == noErr else { return nil }
        Self.actions[id] = action
    }

    func unregister() {
        if let hotKey { UnregisterEventHotKey(hotKey) }
        hotKey = nil
        Self.actions[id] = nil
    }

    /// Runs the action registered under `pressed`, O(1). False for another signature or an id no longer registered.
    @discardableResult
    static func dispatch(_ pressed: EventHotKeyID) -> Bool {
        guard pressed.signature == signature, let action = actions[pressed.id] else { return false }
        action()
        return true
    }

    private static func installHandler() -> Bool {
        guard handler == nil else { return true }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        return InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var pressed = EventHotKeyID()
            guard let event, GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                               MemoryLayout<EventHotKeyID>.size, nil, &pressed) == noErr else { return OSStatus(eventNotHandledErr) }
            let hit = pressed
            // Carbon delivers hot key events on the main thread's event loop.
            return MainActor.assumeIsolated { GlobalHotKey.dispatch(hit) } ? noErr : OSStatus(eventNotHandledErr)
        }, 1, &spec, nil, &handler) == noErr
    }
}

/// The person's Open Rick shortcut and whether the system took it, which Settings shows. `NotchScreenManager` sets the action and applies the setting.
@MainActor @Observable
final class SummonShortcut {
    enum Status: Equatable {
        case off, ready
        /// The system refused the combination: another app or macOS holds it.
        case taken
    }
    static let shared = SummonShortcut()
    private(set) var status = Status.off
    /// While Settings records a new combination the current one is let go, so pressing it records it instead of opening Rick.
    var recording = false { didSet { if recording != oldValue { register() } } }
    @ObservationIgnored var action: @MainActor () -> Void = {}
    @ObservationIgnored private var setting: HotKeySetting?
    @ObservationIgnored private var key: GlobalHotKey?

    /// Registers `setting` in place of the one before; nil turns it off. A combination the system refused is tried again, since the app holding it may have quit.
    func apply(_ setting: HotKeySetting?) {
        guard setting != self.setting || key == nil else { return }
        self.setting = setting
        register()
    }

    private func register() {
        key?.unregister()
        key = nil
        guard let setting else { status = .off; return }
        guard !recording else { return }
        key = GlobalHotKey(keyCode: setting.keyCode, modifiers: setting.modifiers, exclusive: true) { [weak self] in self?.action() }
        status = key == nil ? .taken : .ready
    }
}

extension HotKeySetting {
    /// Named keys whose typed character is invisible or private-use.
    private static let keyNames: [Int: String] = [
        kVK_Space: String(localized: "Space", comment: "Keyboard key name"), kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫", kVK_ForwardDelete: "⌦", kVK_Escape: "⎋",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10",
        kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13", kVK_F14: "F14", kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
    ]

    /// A key press as a setting, its modifiers as Carbon masks.
    init(keyCode: UInt16, flags: NSEvent.ModifierFlags, characters: String?) {
        let modifiers = (flags.contains(.command) ? cmdKey : 0) | (flags.contains(.option) ? optionKey : 0) | (flags.contains(.control) ? controlKey : 0) | (flags.contains(.shift) ? shiftKey : 0)
        let code = Int(keyCode)
        self.init(keyCode: code, modifiers: modifiers, key: Self.keyNames[code] ?? characters?.uppercased() ?? "")
    }

    /// The combination as menus write it, modifiers in the system's order: ⌃⌥⇧⌘ then the key.
    var label: String {
        [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")].filter { modifiers & $0.0 != 0 }.map(\.1).joined() + key
    }

    /// Command, Option or Control is held, so the combination never takes a key away from typing in every app.
    var hasCommandModifier: Bool { modifiers & (cmdKey | optionKey | controlKey) != 0 }
}
