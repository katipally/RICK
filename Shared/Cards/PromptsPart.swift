import RCore
import SwiftUI

/// Follow-up chips. A tap calls `press("prompt.<index>")`, which `WidgetCard.press` turns into the chip's title as a normal press message.
struct PromptsPart: View {
    let node: WidgetNode
    let pressed: String?
    let canPress: Bool
    let press: (String) -> Void

    var body: some View {
        FlowLayout {
            ForEach(Array((node.items ?? []).enumerated()), id: \.offset) { index, item in
                let action = "prompt.\(index)", chosen = pressed == action
                Button { if pressed == nil { press(action) } } label: {
                    Label { Text(item.title).multilineTextAlignment(.leading) } icon: { Image(systemName: chosen ? "checkmark" : "sparkle") }
                }
                .buttonStyle(.rick(chosen ? .primary : .secondary))
                .disabled(pressed == nil ? !canPress : !chosen)
                .accessibilityAddTraits(chosen ? .isSelected : [])
            }
        }
        .sensoryFeedback(.selection, trigger: pressed)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(node.summary)
    }
}
