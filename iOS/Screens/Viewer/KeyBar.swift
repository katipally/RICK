import RDesign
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

/// How a held key repeats, on the bar and on a hardware keyboard: once at the press, then every `interval` after `delay`.
enum KeyRepeat {
    static let delay = Duration.milliseconds(400)
    static let interval = Duration.milliseconds(45)
}

// MARK: keys

/// Shown in the control bar in keyboard mode, over the on-screen keyboard: a scrolling row of the keys that keyboard lacks, and under it a row of the text box, the arrows, Paste and a wide Return.
/// A modifier armed here goes with the next key or click.
struct KeyBar: View {
    let pad: ControlPad
    @ScaledMetric(relativeTo: .subheadline) private var key = RickSize.hitTarget
    @State private var taps = 0
    @State private var pasted: String?

    private static let modifiers: [(modifier: KeyModifier, label: String)] = [(.command, "⌘ Cmd"), (.option, "⌥ Opt"), (.control, "⌃ Ctrl"), (.shift, "⇧ Shift")]
    private static let arrows: [(key: SpecialKey, symbol: String, label: LocalizedStringKey)] = [
        (.left, "arrow.left", "Left arrow"), (.up, "arrow.up", "Up arrow"), (.down, "arrow.down", "Down arrow"), (.right, "arrow.right", "Right arrow"),
    ]

    var body: some View {
        VStack(spacing: RickSpacing.sm) {
            if pad.composing { TextBox(pad: pad) }
            rare
            ViewThatFits(in: .horizontal) {
                EnterRow(spacing: RickSpacing.sm) { compose; arrows; paste; enter }
                VStack(spacing: RickSpacing.sm) {
                    arrows
                    HStack(spacing: RickSpacing.sm) { compose; paste; enter }
                }
            }
        }
        .sensoryFeedback(RickHaptic.selection, trigger: taps)
        .confirmationDialog("Type this on your Mac?", isPresented: Binding(get: { pasted != nil }, set: { if !$0 { pasted = nil } }), titleVisibility: .visible, presenting: pasted) { text in
            Button("Type it") { pad.type(text) }
        } message: { text in
            Text("\(text.count) characters")
        }
    }

    private var rare: some View {
        ScrollView(.horizontal) {
            HStack(spacing: RickSpacing.sm) {
                press(.escape, label: "Escape") { word("Esc") }
                press(.tab, label: "Tab") { word("Tab") }
                ForEach(Self.modifiers, id: \.modifier) { item in
                    let on = pad.latch.armed.contains(item.modifier)
                    Button { latch(item.modifier) } label: { word(item.label, on: on) }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(on ? .isSelected : [])
                }
                press(.forwardDelete, label: "Delete forward") { word("Del") }
                press(.home, label: "Home") { word("Home") }
                press(.end, label: "End") { word("End") }
                press(.pageUp, label: "Page up") { word("PgUp") }
                press(.pageDown, label: "Page down") { word("PgDn") }
            }
            .padding(.horizontal, RickSpacing.xxs)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .frame(minHeight: RickSize.hitTarget)
    }

    private func word(_ text: String, on: Bool = false) -> some View {
        keycap(Text(verbatim: text).padding(.horizontal, RickSpacing.sm), on: on)
    }

    private var compose: some View {
        let label: LocalizedStringKey = pad.composing ? "Close text box" : "Open text box"
        return Button { pad.composing.toggle() } label: { keycap(Image(systemName: "text.cursor"), on: pad.composing).frame(width: key) }
            .buttonStyle(.plain).accessibilityLabel(label).accessibilityAddTraits(pad.composing ? .isSelected : [])
    }

    private var arrows: some View {
        HStack(spacing: 0) {
            ForEach(Self.arrows, id: \.key) { arrow in
                RepeatingKey(symbol: arrow.symbol, label: arrow.label) { send(arrow.key, repeating: $0) }
            }
        }
        .modifier(KeyFill(on: false))
    }

    private var paste: some View {
        PasteButton(payloadType: String.self) { strings in
            let text = ControlPad.pasteText(strings.first ?? "")
            guard !text.isEmpty else { return }
            if ControlPad.needsConfirmation(text) { pasted = text } else { pad.type(text) }
        }
        .labelStyle(.iconOnly)
        .buttonBorderShape(.capsule)
    }

    private var enter: some View {
        press(.returnKey, label: "Return") { keycap(Image(systemName: "return"), on: true) }
    }

    private func latch(_ modifier: KeyModifier) {
        taps += 1
        pad.toggle(modifier)
    }

    private func press<Face: View>(_ key: SpecialKey, label: LocalizedStringKey, @ViewBuilder face: () -> Face) -> some View {
        Button { send(key, repeating: false) } label: { face() }.buttonStyle(.plain).accessibilityLabel(label)
    }

    private func send(_ key: SpecialKey, repeating: Bool) {
        if !repeating { taps += 1 }
        pad.key(KeyInput(key: key), repeating: repeating)
    }
}

/// `filled` false leaves the fill to a group of keys that share one.
func keycap<Face: View>(_ face: Face, on: Bool = false, filled: Bool = true) -> some View {
    face
        .font(.rickCaptionMedium)
        .lineLimit(1)
        .minimumScaleFactor(0.7)
        .foregroundStyle(on ? Color.rickOnAccent : Color.rickTextPrimary)
        .frame(minWidth: RickSize.hitTarget, maxWidth: .infinity, minHeight: RickSize.hitTarget)
        .modifier(KeyFill(on: on && filled))
}

/// Lays the keys out in one row. The last, Return, takes the room the others leave but no more than the width of the second view (the arrows), so it stays a key on a wide screen.
/// With no width to go by it asks for the least, which is what `ViewThatFits` measures a row by. O(views).
private struct EnterRow: Layout {
    let spacing: CGFloat

    private func widths(_ subviews: Subviews, in available: CGFloat?) -> [CGFloat] {
        var widths = subviews.map { $0.sizeThatFits(.unspecified).width }
        guard widths.count > 1 else { return widths }
        let last = widths.count - 1
        let least = subviews[last].sizeThatFits(ProposedViewSize(width: 0, height: nil)).width
        let rest = widths.dropLast().reduce(0, +) + spacing * CGFloat(last)
        widths[last] = available.map { min(max($0 - rest, least), widths[1]) } ?? least
        return widths
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let widths = widths(subviews, in: proposal.width.flatMap { $0.isFinite ? $0 : nil })
        let height = zip(subviews, widths).map { $0.sizeThatFits(ProposedViewSize(width: $1, height: proposal.height)).height }.max() ?? 0
        return CGSize(width: widths.reduce(0, +) + spacing * CGFloat(max(widths.count - 1, 0)), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        for (view, width) in zip(subviews, widths(subviews, in: bounds.width)) {
            view.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(width: width, height: bounds.height))
            x += width + spacing
        }
    }
}

/// A key that repeats while held, in order. It fires at the touch, as a real key does, and keeps firing from `KeyRepeat.delay` on.
private struct RepeatingKey: View {
    let symbol: String
    let label: LocalizedStringKey
    let press: (_ repeating: Bool) -> Void
    @State private var repeating: Task<Void, Never>?

    var body: some View {
        keycap(Image(systemName: symbol), filled: false)
            .gesture(DragGesture(minimumDistance: 0).onChanged { _ in start() }.onEnded { _ in stop() })
            .onDisappear(perform: stop)
            .accessibilityElement()
            .accessibilityLabel(label)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { press(false) }
    }

    private func start() {
        guard repeating == nil else { return }
        press(false)
        repeating = Task {
            try? await Task.sleep(for: KeyRepeat.delay)
            while !Task.isCancelled {
                press(true)
                try? await Task.sleep(for: KeyRepeat.interval)
            }
        }
    }

    private func stop() {
        repeating?.cancel()
        repeating = nil
    }
}

// MARK: text box

/// A real field, so dictation and emoji work. Send types it on the Mac as it is; the eye hides it for a password.
private struct TextBox: View {
    let pad: ControlPad
    @State private var text = ""
    @State private var secure = false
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
            Button { submit(returning: false) } label: { keycap(Image(systemName: "arrow.up"), on: !text.isEmpty).frame(width: RickSize.hitTarget) }
                .buttonStyle(.plain).disabled(text.isEmpty).accessibilityLabel("Send text")
        }
        .onAppear { focused = true }
        .onChange(of: secure) { focused = true }
    }

    /// The text goes as typed, with no armed modifier added, then Return when asked.
    private func submit(returning: Bool) {
        if !text.isEmpty { pad.send(KeyInput(text: text)) }
        if returning { pad.send(KeyInput(key: .returnKey)) }
        text = ""
    }
}
