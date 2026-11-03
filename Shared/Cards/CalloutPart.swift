import RCore
import SwiftUI

/// A notice in the node's `tone`. `content` is the node's children, drawn by the caller because only it knows how to draw any part.
struct CalloutPart<Content: View>: View {
    let node: WidgetNode
    let content: Content

    init(node: WidgetNode, @ViewBuilder content: () -> Content) {
        self.node = node
        self.content = content()
    }

    private var tone: WidgetNode.Tone { node.tone ?? .neutral }
    private var symbol: String {
        if let symbol = node.symbol { return symbol }
        return switch tone {
        case .neutral: "info.circle"
        case .success: "checkmark.circle"
        case .warning: "exclamationmark.triangle"
        case .error: "xmark.octagon"
        case .accent: "sparkles"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: CardSpace.sm) {
            HStack(alignment: .firstTextBaseline, spacing: CardSpace.sm) {
                Image(systemName: symbol).font(CardFont.body.weight(.semibold)).foregroundStyle(tone.color)
                Text(node.text ?? "").font(CardFont.body).foregroundStyle(CardColor.textPrimary).frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(node.summary)
            content
        }
        .padding(CardSpace.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background {
            let shape = RoundedRectangle(cornerRadius: CardRadius.card, style: .continuous)
            if tone == .neutral { shape.fill(CardColor.surface).strokeBorder(CardColor.stroke, lineWidth: 1) }
            else { shape.fill(tone.color.opacity(0.12)).strokeBorder(tone.color.opacity(0.4), lineWidth: 1) }
        }
    }
}
