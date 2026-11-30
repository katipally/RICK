import RLink
import SwiftUI

/// The one bar at the bottom of the viewer. Everything sits on a single glass panel and the buttons on it are flat, so nothing merges, and the panel takes every touch inside it, so a near miss never clicks the Mac.
/// Buttons wrap onto more rows as the width shrinks or the text grows, instead of overlapping or scrolling out of reach.
struct ControlBar: View {
    let pad: ControlPad
    let driver: ControlDriver
    let reason: String?
    let canTake: Bool
    @Binding var direct: Bool
    let request: (Bool) -> Void
    @ScaledMetric(relativeTo: .subheadline) private var tile = RickSize.hitTarget * 1.5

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
        return content()
            .padding(RickSpacing.sm)
            .rickBarGlass(shape)
            .contentShape(shape)
            .padding(.horizontal, RickSpacing.md)
            .padding(.bottom, RickSpacing.sm)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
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
            if pad.keyboard { KeyBar(pad: pad) }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: tile), spacing: RickSpacing.sm)], spacing: RickSpacing.sm) {
                Tile("Keyboard", symbol: "keyboard", on: pad.keyboard) { pad.keyboard.toggle() }
                Menu { shortcuts } label: { TileFace(title: "Shortcuts", symbol: "command", on: false) }
                    .buttonStyle(.plain)
                Tile("Right click", symbol: "cursorarrow.click.2", on: pad.rightClickMode) { pad.rightClickMode.toggle() }
                Tile("View only", symbol: "eye", on: false) { request(false) }
            }
        }
    }

    @ViewBuilder private var shortcuts: some View {
        Button { pad.send(KeyInput(text: "c", modifiers: [.command])) } label: { Label("Copy", systemImage: "doc.on.doc") }
        Button { pad.send(KeyInput(text: "v", modifiers: [.command])) } label: { Label("Paste", systemImage: "doc.on.clipboard") }
        Button { pad.send(KeyInput(text: "z", modifiers: [.command])) } label: { Label("Undo", systemImage: "arrow.uturn.backward") }
        Button { pad.send(KeyInput(key: .tab, modifiers: [.command])) } label: { Label("Switch app", systemImage: "square.on.square") }
        Button { pad.send(KeyInput(key: .space, modifiers: [.command])) } label: { Label("Spotlight", systemImage: "magnifyingglass") }
        Divider()
        Toggle(isOn: Binding(get: { !direct }, set: { direct = !$0 })) { Label("Trackpad pointer", systemImage: "cursorarrow.motionlines") }
    }
}

/// A labeled button: the icon above its name, filled with the accent while on.
private struct Tile: View {
    let title: LocalizedStringKey
    let symbol: String
    let on: Bool
    let action: () -> Void

    init(_ title: LocalizedStringKey, symbol: String, on: Bool, action: @escaping () -> Void) { (self.title, self.symbol, self.on, self.action) = (title, symbol, on, action) }

    var body: some View {
        Button(action: action) { TileFace(title: title, symbol: symbol, on: on) }
            .buttonStyle(.plain)
            .accessibilityAddTraits(on ? .isSelected : [])
    }
}

private struct TileFace: View {
    let title: LocalizedStringKey
    let symbol: String
    let on: Bool

    var body: some View {
        VStack(spacing: RickSpacing.hair) {
            Image(systemName: symbol).font(.rickRowEmphasis)
            Text(title).font(.rickCaptionMedium).lineLimit(1).minimumScaleFactor(0.7)
        }
        .foregroundStyle(on ? Color.rickOnAccent : Color.rickTextPrimary)
        .frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
        .padding(.vertical, RickSpacing.xxs)
        .modifier(KeyFill(on: on))
    }
}
