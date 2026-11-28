import RLink
import SwiftUI

/// Shown while the phone drives, above the keyboard. Modifiers are sticky (`ModifierLatch`), the arrows and Delete repeat while held, and the text box is a real field so dictation and emoji work.
/// The keys sit on one row when the width allows and otherwise the modifiers take a row and the rest scroll sideways.
struct KeyBar: View {
    let pad: ControlPad
    @State private var text = ""
    @State private var secure = false
    @State private var pasted: String?
    @FocusState private var focused: Bool

    private static let modifierKeys: [(modifier: KeyModifier, glyph: String, label: LocalizedStringKey)] = [
        (.command, "⌘", "Command"), (.option, "⌥", "Option"), (.control, "⌃", "Control"), (.shift, "⇧", "Shift"),
    ]

    var body: some View {
        RickGlassGroup {
            VStack(spacing: RickSpacing.sm) {
                if pad.composing { compose }
                keys
            }
        }
        .padding(.horizontal, RickSpacing.md)
        .padding(.bottom, RickSpacing.sm)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
    }

    // MARK: keys

    private var keys: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: RickSpacing.xs) { modifiers; others }
            VStack(spacing: RickSpacing.xs) {
                HStack(spacing: RickSpacing.xs) { modifiers }
                ScrollView(.horizontal) { HStack(spacing: RickSpacing.xs) { others } }.scrollIndicators(.hidden)
            }
        }
    }

    private var modifiers: some View {
        ForEach(Self.modifierKeys, id: \.modifier) { key in
            let locked = pad.latch.locked.contains(key.modifier)
            let latched = pad.latch.latched.contains(key.modifier)
            Button { pad.tap(key.modifier) } label: {
                Text(verbatim: key.glyph).keycap(tint: locked ? Color.rickAccent : latched ? Color.rickAccent.opacity(0.4) : nil)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(key.label)
            .accessibilityAddTraits(locked || latched ? .isSelected : [])
        }
    }

    @ViewBuilder private var others: some View {
        Button { press(.escape) } label: { Text(verbatim: "esc").keycap() }
            .buttonStyle(.plain).accessibilityLabel("Escape")
        Button { press(.tab) } label: { Text(verbatim: "tab").keycap() }
            .buttonStyle(.plain).accessibilityLabel("Tab")
        RepeatingKey(key: .delete, systemName: "delete.left", label: "Delete", press: press)
        RepeatingKey(key: .left, systemName: "arrow.left", label: "Left arrow", press: press)
        RepeatingKey(key: .up, systemName: "arrow.up", label: "Up arrow", press: press)
        RepeatingKey(key: .down, systemName: "arrow.down", label: "Down arrow", press: press)
        RepeatingKey(key: .right, systemName: "arrow.right", label: "Right arrow", press: press)
        let keyboardLabel: LocalizedStringKey = pad.keyboard ? "Hide keyboard" : "Show keyboard"
        Button { pad.keyboard.toggle() } label: { Image(systemName: pad.keyboard ? "keyboard.chevron.compact.down" : "keyboard").keycap() }
            .buttonStyle(.plain).accessibilityLabel(keyboardLabel)
        let composeLabel: LocalizedStringKey = pad.composing ? "Close text box" : "Open text box"
        Button { pad.composing.toggle() } label: { Image(systemName: "text.cursor").keycap(tint: pad.composing ? Color.rickAccent.opacity(0.4) : nil) }
            .buttonStyle(.plain).accessibilityLabel(composeLabel)
    }

    private func press(_ key: SpecialKey) { pad.key(KeyInput(key: key)) }

    // MARK: text box

    private var compose: some View {
        let secureLabel: LocalizedStringKey = secure ? "Show text" : "Hide text"
        return HStack(spacing: RickSpacing.sm) {
            Button { secure.toggle() } label: { Image(systemName: secure ? "eye.slash" : "eye").keycap() }
                .buttonStyle(.plain).accessibilityLabel(secureLabel)
            Group {
                if secure { SecureField("Type to your Mac", text: $text) } else { TextField("Type to your Mac", text: $text) }
            }
            .focused($focused)
            .submitLabel(.send)
            .onSubmit { submit(returning: true) }
            .autocorrectionDisabled()
            .textInputAutocapitalization(.never)
            .padding(.horizontal, RickSpacing.md)
            .frame(minHeight: RickSize.hitTarget)
            .rickBarGlass(Capsule())
            PasteButton(payloadType: String.self) { strings in
                let text = ControlPad.pasteText(strings.first ?? "")
                guard !text.isEmpty else { return }
                if ControlPad.needsConfirmation(text) { pasted = text } else { pad.type(text) }
            }
            .labelStyle(.iconOnly)
            .buttonBorderShape(.circle)
            Button { submit(returning: false) } label: { Image(systemName: "arrow.up").keycap(tint: text.isEmpty ? nil : Color.rickAccent) }
                .buttonStyle(.plain).disabled(text.isEmpty).accessibilityLabel("Send text")
        }
        .onAppear { focused = true }
        .onChange(of: secure) { focused = true }
        .confirmationDialog("Type this on your Mac?", isPresented: Binding(get: { pasted != nil }, set: { if !$0 { pasted = nil } }), titleVisibility: .visible, presenting: pasted) { text in
            Button("Type it") { pad.type(text) }
        } message: { text in
            Text("\(text.count) characters")
        }
    }

    /// The text goes as typed, with no latched modifier added, then Return when asked.
    private func submit(returning: Bool) {
        if !text.isEmpty { pad.send(KeyInput(text: text)) }
        if returning { pad.send(KeyInput(key: .returnKey)) }
        text = ""
    }
}

/// A key that repeats while held: once at the press, then every `interval` after `delay`.
private struct RepeatingKey: View {
    let key: SpecialKey
    let systemName: String
    let label: LocalizedStringKey
    let press: (SpecialKey) -> Void
    @State private var repeating: Task<Void, Never>?

    private static let delay = Duration.milliseconds(400)
    private static let interval = Duration.milliseconds(60)

    var body: some View {
        Image(systemName: systemName)
            .keycap()
            .gesture(DragGesture(minimumDistance: 0).onChanged { _ in start() }.onEnded { _ in stop() })
            .onDisappear(perform: stop)
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { press(key) }
    }

    private func start() {
        guard repeating == nil else { return }
        press(key)
        repeating = Task {
            try? await Task.sleep(for: Self.delay)
            while !Task.isCancelled {
                press(key)
                try? await Task.sleep(for: Self.interval)
            }
        }
    }

    private func stop() {
        repeating?.cancel()
        repeating = nil
    }
}

private extension View {
    func keycap(tint: Color? = nil) -> some View {
        font(.rickCaptionMedium)
            .foregroundStyle(Color.rickTextPrimary)
            .frame(minWidth: RickSize.hitTarget, minHeight: RickSize.hitTarget)
            .padding(.horizontal, RickSpacing.xs)
            .rickBarGlass(Capsule(), tint: tint, interactive: true)
    }
}
