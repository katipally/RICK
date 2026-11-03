import RCore
import SwiftUI

/// Follow-up chips. A tap calls `press("prompt.<index>")`, which `WidgetCard.press` turns into the chip's title as a normal press message.
struct PromptsPart: View {
    let node: WidgetNode
    let pressed: String?
    let canPress: Bool
    let press: (String) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        FlowLayout {
            ForEach(Array((node.items ?? []).enumerated()), id: \.offset) { index, item in
                let action = "prompt.\(index)", chosen = pressed == action
                Button { press(action) } label: {
                    Label { Text(item.title).multilineTextAlignment(.leading) } icon: { Image(systemName: chosen ? "checkmark" : "sparkle") }
                        .font(Font.rickRow)
                        .foregroundStyle(chosen ? Color.rickAccent : Color.rickTextPrimary)
                        .padding(.horizontal, RickSpacing.md).padding(.vertical, RickSpacing.sm)
                        .background(Capsule().fill(chosen ? Color.rickAccent.opacity(0.18) : Color.rickSurface))
                        .overlay(Capsule().strokeBorder(chosen ? Color.rickAccent : Color.rickStroke, lineWidth: 1))
                        .opacity(pressed != nil && !chosen ? 0.45 : 1)
                        .contentShape(Capsule())
                }
                .buttonStyle(PromptChipStyle(still: reduceMotion))
                .disabled(pressed != nil || !canPress)
            }
        }
        .sensoryFeedback(.selection, trigger: pressed)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(node.summary)
    }
}

private struct PromptChipStyle: ButtonStyle {
    let still: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !still ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}
