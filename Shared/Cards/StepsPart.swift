import RCore
import SwiftUI

/// A trail of numbered dots joined by bars, with the current step stressed. Too narrow for the trail, it folds into one line of text over a thin progress bar.
struct StepsPart: View {
    let node: WidgetNode

    @ScaledMetric(relativeTo: .caption) private var dot: CGFloat = 24
    @ScaledMetric(relativeTo: .caption) private var cell: CGFloat = 64

    private var items: [WidgetNode.Item] { node.items ?? [] }
    private var current: Int { min(max(Int(node.value ?? 0), 0), max(items.count - 1, 0)) }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            if let title = node.text, !title.isEmpty { Text(title).font(Font.rickRowEmphasis).foregroundStyle(Color.rickTextPrimary) }
            if !items.isEmpty {
                ViewThatFits(in: .horizontal) {
                    trail
                    compact
                }
            }
        }
        .rickCard(.tile)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(node.summary)
    }

    private var trail: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                VStack(spacing: RickSpacing.sm) {
                    HStack(spacing: 0) {
                        Bar(on: index <= current).opacity(index == 0 ? 0 : 1)
                        Dot(index: index, current: current).frame(width: dot, height: dot)
                        Bar(on: index < current).opacity(index == items.count - 1 ? 0 : 1)
                    }
                    Text(item.title)
                        .font(index == current ? Font.rickRow.weight(.semibold) : Font.rickCaption)
                        .foregroundStyle(index == current ? Color.rickTextPrimary : index < current ? Color.rickTextSecondary : Color.rickTextTertiary)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .padding(.horizontal, RickSpacing.xxs)
                }
                .frame(minWidth: cell, maxWidth: .infinity, alignment: .top)
            }
        }
    }

    private var compact: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            Text("Step \(current + 1) of \(items.count)" + (items[current].title.isEmpty ? "" : ": " + items[current].title))
                .font(Font.rickRow).foregroundStyle(Color.rickTextPrimary)
                .lineLimit(3)
            Capsule().fill(Color.rickStroke).frame(height: RickSize.track)
                .overlay(alignment: .leading) {
                    GeometryReader { Capsule().fill(WidgetNode.Tone.accent.color).frame(width: $0.size.width * Double(current + 1) / Double(items.count)) }
                }
        }
    }

    private struct Bar: View {
        let on: Bool
        var body: some View {
            Capsule().fill(on ? WidgetNode.Tone.success.color.opacity(RickOpacity.outline) : Color.rickStroke).frame(height: RickSize.rule).frame(maxWidth: .infinity)
        }
    }

    private struct Dot: View {
        let index: Int, current: Int

        var body: some View {
            if index < current {
                Circle().fill(WidgetNode.Tone.success.color)
                    .overlay { Image(systemName: "checkmark").font(Font.rickGlyph.weight(.heavy)).foregroundStyle(Color.rickOnAccent) }
            } else if index == current {
                Circle().fill(WidgetNode.Tone.accent.color.opacity(RickOpacity.tint))
                    .overlay { Circle().fill(WidgetNode.Tone.accent.color).padding(3).overlay { number(Color.rickOnAccent) } }
            } else {
                Circle().strokeBorder(Color.rickTextTertiary, lineWidth: 1.5).padding(2).overlay { number(Color.rickTextTertiary) }
            }
        }

        private func number(_ color: Color) -> some View {
            Text("\(index + 1)").font(.rickGlyph).monospacedDigit().foregroundStyle(color)
        }
    }
}
