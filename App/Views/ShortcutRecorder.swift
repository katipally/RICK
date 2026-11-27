import AppKit
import Carbon.HIToolbox
import RHome
import SwiftUI

/// Records a global shortcut: press the button, then the combination. Esc cancels and Delete clears it.
/// A combination needs Command, Option or Control, so it never takes a key away from typing in every app.
struct ShortcutRecorder: View {
    @Binding var shortcut: HotKeySetting?
    @State private var monitor: Any?
    @State private var problem: LocalizedStringKey?
    @Environment(\.rickContentHidden) private var hidden
    private let summon = SummonShortcut.shared

    var body: some View {
        VStack(alignment: .trailing, spacing: RickSpacing.xxs) {
            HStack(spacing: RickSpacing.xs) {
                Button { monitor == nil ? start() : stop() } label: {
                    Text(monitor != nil ? String(localized: "Type the shortcut") : shortcut?.label ?? String(localized: "Record")).lineLimit(1).truncationMode(.middle)
                }
                .accessibilityLabel("Open Rick shortcut")
                .accessibilityValue(monitor != nil ? Text("Recording") : Text(shortcut?.label ?? String(localized: "None")))
                .accessibilityHint(monitor != nil ? Text("Press the keys. Escape cancels, Delete clears.") : Text("Records a new shortcut"))
                if shortcut != nil, monitor == nil {
                    Button("Clear") { shortcut = nil }.accessibilityLabel("Clear the Open Rick shortcut")
                }
            }
            if let problem { StatusLabel(text: problem, tone: .warning) }
            else if monitor != nil { Text("Press the keys. Esc cancels, Delete clears.").settingsFootnote() }
            else if summon.status == .taken { StatusLabel(text: "Another app or macOS already uses this shortcut. Record a different one.", tone: .warning) }
        }
        .onChange(of: hidden) { _, hidden in if hidden { stop() } }
        .onDisappear { stop() }
    }

    private func start() {
        problem = nil
        summon.recording = true
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let (code, flags, characters) = (event.keyCode, event.modifierFlags, event.charactersIgnoringModifiers)
            MainActor.assumeIsolated { record(HotKeySetting(keyCode: code, flags: flags, characters: characters)) }
            return nil
        }
    }

    private func stop() {
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        summon.recording = false
    }

    private func record(_ pressed: HotKeySetting) {
        let code = pressed.keyCode
        if pressed.modifiers == 0, code == kVK_Escape { return stop() }
        if pressed.modifiers == 0, code == kVK_Delete || code == kVK_ForwardDelete { shortcut = nil; return stop() }
        guard pressed.hasCommandModifier else { problem = "Hold Command, Option or Control with the key."; return }
        guard !(code == kVK_Escape && pressed.modifiers == cmdKey) else { problem = "Command-Escape is Stop Everything."; return }
        problem = nil
        shortcut = pressed
        stop()
    }
}
