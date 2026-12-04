import RDesign
import RLink
import SwiftUI

/// How the phone is held up to the Mac. Both steer a relative pointer the same way; keyboard mode adds the on-screen keyboard and the key row.
enum ControlMode: String, CaseIterable, Identifiable {
    case trackpad, keyboard

    var id: Self { self }

    var title: LocalizedStringKey {
        switch self {
        case .trackpad: "Trackpad"
        case .keyboard: "Keyboard"
        }
    }
}

/// The one bar at the bottom of the viewer. Everything sits on a single glass panel and the buttons on it are flat, so nothing merges, and the panel takes every touch inside it, so a near miss never clicks the Mac.
/// The mode switch is on top; the actions beside it drop under it when the width shrinks or the text grows, instead of overlapping or scrolling out of reach.
struct ControlBar: View {
    let pad: ControlPad
    let driver: ControlDriver
    let reason: String?
    let canTake: Bool
    let locked: Bool
    @Binding var mode: ControlMode
    let request: (Bool) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        switch driver {
        case .phone: panel { driving }
        case .local: panel { local }
        case .idle, .agent:
            if canTake {
                panel {
                    Button { request(true) } label: { Text("Take over").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget) }
                        .buttonStyle(.rick(.primary))
                }
            }
        }
    }

    private func panel<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: RickRadius.panel, style: .continuous)
        return VStack(spacing: RickSpacing.sm) {
            if locked && driver != .local { hint }
            content()
        }
        .padding(RickSpacing.sm)
        .rickBarGlass(shape)
        .contentShape(shape)
        .frame(maxWidth: RickSize.sheetMax)
        .padding(.horizontal, RickSpacing.md)
        .padding(.bottom, RickSpacing.sm)
        .frame(maxWidth: .infinity)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .animation(RickMotion.animation(.value, reduceMotion: reduceMotion), value: mode)
    }

    private var hint: some View {
        Label("Mac is locked. Type your password to unlock.", systemImage: "lock.fill")
            .font(.rickFootnote)
            .foregroundStyle(Color.rickTextSecondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, RickSpacing.sm)
    }

    private var local: some View {
        VStack(alignment: .leading, spacing: RickSpacing.hair) {
            Text("Mac in use").font(.rickRowEmphasis).foregroundStyle(Color.rickTextPrimary)
            if let reason, !reason.isEmpty { Text(verbatim: reason).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary) }
        }
        .padding(RickSpacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: driving

    private var driving: some View {
        VStack(spacing: RickSpacing.sm) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: RickSpacing.sm) { modes; actions }
                VStack(spacing: RickSpacing.sm) { modes; actions.frame(maxWidth: .infinity, alignment: .trailing) }
            }
            if mode == .keyboard { KeyBar(pad: pad).transition(.opacity) }
        }
    }

    private var modes: some View {
        Picker("Control mode", selection: $mode) {
            ForEach(ControlMode.allCases) { Text($0.title).tag($0) }
        }
        .pickerStyle(.segmented)
        .sensoryFeedback(RickHaptic.selection, trigger: mode)
    }

    private var actions: some View {
        HStack(spacing: RickSpacing.sm) {
            action("Right click", symbol: "cursorarrow.click.2", on: pad.rightClickMode) { pad.rightClickMode.toggle() }
                .sensoryFeedback(RickHaptic.selection, trigger: pad.rightClickMode)
            Menu { shortcuts } label: { ActionFace(symbol: "command", on: false) }
                .buttonStyle(.plain)
                .accessibilityLabel("Shortcuts")
            action("View only", symbol: "eye", on: false) { request(false) }
        }
    }

    private func action(_ label: LocalizedStringKey, symbol: String, on: Bool, perform: @escaping () -> Void) -> some View {
        Button(action: perform) { ActionFace(symbol: symbol, on: on) }
            .buttonStyle(.plain)
            .accessibilityLabel(label)
            .accessibilityAddTraits(on ? .isSelected : [])
    }

    @ViewBuilder private var shortcuts: some View {
        Button { pad.send(KeyInput(text: "c", modifiers: [.command])) } label: { Label("Copy", systemImage: "doc.on.doc") }
        Button { pad.send(KeyInput(text: "v", modifiers: [.command])) } label: { Label("Paste", systemImage: "doc.on.clipboard") }
        Button { pad.send(KeyInput(text: "z", modifiers: [.command])) } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
        Button { pad.send(KeyInput(key: .tab, modifiers: [.command])) } label: { Label("Switch app", systemImage: "square.on.square") }
        Button { pad.send(KeyInput(key: .space, modifiers: [.command])) } label: { Label("Spotlight", systemImage: "magnifyingglass") }
    }
}

/// A square icon button, filled with the accent while on.
private struct ActionFace: View {
    let symbol: String
    let on: Bool

    var body: some View {
        Image(systemName: symbol)
            .font(.rickRowEmphasis)
            .foregroundStyle(on ? Color.rickOnAccent : Color.rickTextPrimary)
            .frame(minWidth: RickSize.hitTarget, minHeight: RickSize.hitTarget)
            .modifier(KeyFill(on: on))
    }
}
