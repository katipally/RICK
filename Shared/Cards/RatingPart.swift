import RCore
import SwiftUI

/// A score to show, or with a `name` a field whose value is the score as a number string.
struct RatingPart: View {
    let node: WidgetNode
    @Binding var score: String?

    @ScaledMetric(relativeTo: .title) private var starSize: CGFloat = 28

    private var top: Int { Int(node.max ?? 5) }
    private var interactive: Bool { node.name != nil }
    private var shown: Double { min(max(score.flatMap(Double.init) ?? node.value ?? 0, 0), Double(top)) }
    private var rated: Bool { score != nil || node.value != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            if let label = node.text, !label.isEmpty { Text(label).font(Font.rickRow).foregroundStyle(Color.rickTextSecondary) }
            HStack(spacing: RickSpacing.xxs) {
                ForEach(1...top, id: \.self) { star in
                    if interactive {
                        Button { score = String(star) } label: { Star(fill: fill(star)) }
                            .buttonStyle(.plain)
                            .frame(maxWidth: starSize)
                    } else {
                        Star(fill: fill(star)).frame(maxWidth: starSize)
                    }
                }
            }
            Text(rated ? "\(shown.cardNumber) of \(top)" : "Not rated").font(Font.rickCaption).monospacedDigit().foregroundStyle(Color.rickTextSecondary)
        }
        .rickCard(.tile)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(interactive ? node.text ?? "Rating" : node.summary)
        .accessibilityValue(interactive ? (rated ? "\(shown.cardNumber) of \(top)" : "Not rated") : "")
        .accessibilityAdjustableAction { direction in
            guard interactive else { return }
            switch direction {
            case .increment: score = String(min(Int(shown) + 1, top))
            case .decrement: score = String(max(Int(shown.rounded(.up)) - 1, 1))
            @unknown default: break
            }
        }
    }

    private func fill(_ star: Int) -> Double { min(max((shown * 2).rounded() / 2 - Double(star - 1), 0), 1) }

    private struct Star: View {
        let fill: Double

        var body: some View {
            Image(systemName: fill >= 1 ? "star.fill" : fill > 0 ? "star.leadinghalf.filled" : "star")
                .resizable().scaledToFit()
                .foregroundStyle(fill > 0 ? WidgetNode.Tone.warning.color : Color.rickTextTertiary)
                .contentShape(Rectangle())
        }
    }
}
