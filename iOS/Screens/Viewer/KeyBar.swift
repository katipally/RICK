import RLink
import SwiftUI

/// The fill every key and button on the bar shares: accent while on, a quiet wash otherwise. The whole shape takes touches.
struct KeyFill: ViewModifier {
    let on: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: RickRadius.card, style: .continuous)
        content
            .background(shape.fill(on ? Color.rickAccent : Color.rickTextPrimary.opacity(RickOpacity.wash)))
            .contentShape(shape)
    }
}

// MARK: keys

/// Shown above the buttons of `ControlBar` while the keyboard is open: the modifiers (each goes with the next key or click), the keys the on-screen keyboard lacks, and the text box.
struct KeyBar: View {
    let pad: ControlPad
    @ScaledMetric(relativeTo: .subheadline) private var key = RickSize.hitTarget * 1.2

    private static let modifiers: [(modifier: KeyModifier, label: String)] = [(.command, "⌘ Cmd"), (.option, "⌥ Opt"), (.control, "⌃ Ctrl"), (.shift, "⇧ Shift")]

    var body: some View {
        VStack(spacing: RickSpacing.sm) {
            if pad.composing { TextBox(pad: pad) }
            grid {
                ForEach(Self.modifiers, id: \.modifier) { item in
                    let on = pad.latch.armed.contains(item.modifier)
                    Button { pad.toggle(item.modifier) } label: { keycap(Text(verbatim: item.label), on: on) }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            grid {
                press(.escape, label: "Escape") { keycap(Text(verbatim: "Esc")) }
                press(.tab, label: "Tab") { keycap(Text(verbatim: "Tab")) }
                RepeatingKey(key: .left, symbol: "arrow.left", label: "Left arrow", press: send)
                RepeatingKey(key: .up, symbol: "arrow.up", label: "Up arrow", press: send)
                RepeatingKey(key: .down, symbol: "arrow.down", label: "Down arrow", press: send)
                RepeatingKey(key: .right, symbol: "arrow.right", label: "Right arrow", press: send)
                let compose: LocalizedStringKey = pad.composing ? "Close text box" : "Open text box"
                Button { pad.composing.toggle() } label: { keycap(Image(systemName: "text.cursor"), on: pad.composing) }
                    .buttonStyle(.plain).accessibilityLabel(compose).accessibilityAddTraits(pad.composing ? .isSelected : [])
            }
        }
    }

    private func grid<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: key), spacing: RickSpacing.sm)], spacing: RickSpacing.sm, content: content)
    }

    private func press<Face: View>(_ key: SpecialKey, label: LocalizedStringKey, @ViewBuilder face: () -> Face) -> some View {
        Button { send(key) } label: { face() }.buttonStyle(.plain).accessibilityLabel(label)
    }

    private func send(_ key: SpecialKey) { pad.key(KeyInput(key: key)) }
}

func keycap<Face: View>(_ face: Face, on: Bool = false) -> some View {
    face
        .font(.rickCaptionMedium)
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .foregroundStyle(on ? Color.rickOnAccent : Color.rickTextPrimary)
        .frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
        .modifier(KeyFill(on: on))
}

/// A key that repeats while held: once at the press, then every `interval` after `delay`.
private struct RepeatingKey: View {
    let key: SpecialKey
    let symbol: String
    let label: LocalizedStringKey
    let press: (SpecialKey) -> Void
    @State private var repeating: Task<Void, Never>?

    private static let delay = Duration.milliseconds(400)
    private static let interval = Duration.milliseconds(60)

    var body: some View {
        keycap(Image(systemName: symbol))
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

// MARK: text box

/// A real field, so dictation and emoji work, with Paste for the iPhone's clipboard. Send types it on the Mac as it is.
private struct TextBox: View {
    let pad: ControlPad
    @State private var text = ""
    @State private var secure = false
    @State private var pasted: String?
    @FocusState private var focused: Bool

    var body: some View {
        let secureLabel: LocalizedStringKey = secure ? "Show text" : "Hide text"
        HStack(spacing: RickSpacing.sm) {
            Button { secure.toggle() } label: { keycap(Image(systemName: secure ? "eye.slash" : "eye")).frame(width: RickSize.hitTarget) }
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
            .modifier(KeyFill(on: false))
            PasteButton(payloadType: String.self) { strings in
                let text = ControlPad.pasteText(strings.first ?? "")
                guard !text.isEmpty else { return }
                if ControlPad.needsConfirmation(text) { pasted = text } else { pad.type(text) }
            }
            .labelStyle(.iconOnly)
            .buttonBorderShape(.circle)
            Button { submit(returning: false) } label: { keycap(Image(systemName: "arrow.up"), on: !text.isEmpty).frame(width: RickSize.hitTarget) }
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

    /// The text goes as typed, with no armed modifier added, then Return when asked.
    private func submit(returning: Bool) {
        if !text.isEmpty { pad.send(KeyInput(text: text)) }
        if returning { pad.send(KeyInput(key: .returnKey)) }
        text = ""
    }
}
