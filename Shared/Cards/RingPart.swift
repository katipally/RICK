import Charts
import RCore
import SwiftUI

/// A donut of parts of a whole, with a legend that also gives each part's value and share so color is never the only cue.
struct RingPart: View {
    let node: WidgetNode

    private static let keep = 8
    private static let palette: [Color] = [
        Color.rickAccent, Color.rickSuccess, Color.rickWarning, Color.rickError,
        Color.rickAccent.opacity(RickOpacity.dimmed), Color.rickSuccess.opacity(RickOpacity.dimmed), Color.rickWarning.opacity(RickOpacity.dimmed), Color.rickError.opacity(RickOpacity.dimmed)
    ]

    private struct Slice: Identifiable {
        let id: Int
        let label: String
        let value: Double
        let color: Color
    }

    private var slices: [Slice] {
        let points = (node.points ?? []).map { (label: $0.label, value: max($0.value, 0)) }
        var out = points.prefix(Self.keep).enumerated().map { Slice(id: $0, label: $1.label, value: $1.value, color: Self.palette[$0]) }
        if points.count > Self.keep {
            out.append(Slice(id: Self.keep, label: "Other", value: points.dropFirst(Self.keep).reduce(0) { $0 + $1.value }, color: Color.rickTextTertiary))
        }
        return out
    }

    var body: some View {
        let slices = slices, total = slices.reduce(0) { $0 + $1.value }
        let ring = Ring(slices: slices, total: total, label: node.text)
        let legend = Legend(slices: slices, total: total)
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: RickSpacing.lg) { ring; legend }
            VStack(alignment: .leading, spacing: RickSpacing.md) { ring.frame(maxWidth: .infinity); legend }
        }
        .rickCard(.tile)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(node.summary)
    }

    private struct Ring: View {
        let slices: [Slice], total: Double, label: String?
        @ScaledMetric private var size: CGFloat = 148

        var body: some View {
            Chart(slices) { slice in
                SectorMark(angle: .value("Value", slice.value), innerRadius: .ratio(0.64), angularInset: slices.count > 1 ? 1.5 : 0)
                    .cornerRadius(3)
                    .foregroundStyle(slice.color)
            }
            .chartLegend(.hidden)
            .chartBackground { _ in if total <= 0 { Circle().strokeBorder(Color.rickStroke, lineWidth: size * 0.18) } }
            .frame(width: size, height: size)
            .overlay {
                VStack(spacing: 0) {
                    Text(total.cardNumber).font(Font.rickRowEmphasis).foregroundStyle(Color.rickTextPrimary).lineLimit(1).minimumScaleFactor(0.5)
                    if let label, !label.isEmpty {
                        Text(label).font(Font.rickFootnote).foregroundStyle(Color.rickTextSecondary).lineLimit(2).multilineTextAlignment(.center).minimumScaleFactor(0.8)
                    }
                }
                .frame(width: size * 0.5)
            }
        }
    }

    private struct Legend: View {
        let slices: [Slice], total: Double

        var body: some View {
            VStack(alignment: .leading, spacing: RickSpacing.sm) {
                ForEach(slices) { slice in
                    HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                        Circle().fill(slice.color).frame(width: 8, height: 8)
                        Text(slice.label).font(Font.rickRow).foregroundStyle(Color.rickTextPrimary).frame(maxWidth: .infinity, alignment: .leading)
                        Text(slice.value.cardNumber).font(Font.rickRow).monospacedDigit().foregroundStyle(Color.rickTextPrimary)
                        if total > 0 { Text(share(slice.value / total)).font(Font.rickCaption).monospacedDigit().foregroundStyle(Color.rickTextSecondary).frame(minWidth: 34, alignment: .trailing) }
                    }
                }
                if total <= 0 { Text("No data").font(Font.rickCaption).foregroundStyle(Color.rickTextSecondary) }
            }
            .frame(minWidth: 140)
        }

        private func share(_ fraction: Double) -> String {
            fraction > 0 && fraction < 0.01 ? "<1%" : fraction.formatted(.percent.precision(.fractionLength(0)))
        }
    }
}
