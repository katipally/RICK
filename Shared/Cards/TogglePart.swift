import RCore
import SwiftUI

/// A button in mode toggle: a label with a switch. `selection` is `true` or `false`; nil means the person has not touched it, so `value` (1 is on) shows.
struct TogglePart: View {
    let node: WidgetNode
    @Binding var selection: String?

    private var isOn: Binding<Bool> {
        Binding(get: { selection.map { $0 == "true" } ?? (node.value == 1) }, set: { selection = $0 ? "true" : "false" })
    }

    var body: some View {
        Toggle(isOn: isOn) {
            Text(node.text ?? "").font(Font.rickRow).foregroundStyle(Color.rickTextPrimary).fixedSize(horizontal: false, vertical: true)
        }
        .toggleStyle(RickToggleStyle())
        .rickCard(.tile)
        .sensoryFeedback(.selection, trigger: selection)
    }
}

/// Shows `content` until `until`, then takes it away: an Undo that has run out is gone the moment it lapses, and gone when a card is opened later.
struct Expiring<Content: View>: View {
    let until: Date?
    @ViewBuilder let content: Content
    @State private var lapsed = false

    var body: some View {
        Group { if lapsed || (until.map { $0 <= .now } ?? false) { EmptyView() } else { content } }
            .task(id: until) {
                lapsed = false
                guard let until else { return }
                try? await Task.sleep(for: .seconds(max(until.timeIntervalSinceNow, 0)))
                if !Task.isCancelled { lapsed = true }
            }
    }
}
