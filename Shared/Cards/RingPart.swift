import Charts
import RCore
import SwiftUI

/// A donut of parts of a whole, with a legend that also gives each part's value and share so color is never the only cue.
struct RingPart: View {
    let node: WidgetNode

    private static let keep = 8
    private static let palette: [Color] = [
        CardColor.accent, CardColor.success, CardColor.warning, CardColor.error,
        CardColor.accent.opacity(0.55), CardColor.success.opacity(0.55), CardColor.warning.opacity(0.55), CardColor.error.opacity(0.55)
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
            out.append(Slice(id: Self.keep, label: "Other", value: points.dropFirst(Self.keep).reduce(0) { $0 + $1.value }, color: CardColor.textTertiary))
        }
        return out
    }

    var body: some View {
        let slices = slices, total = slices.reduce(0) { $0 + $1.value }
        let ring = Ring(slices: slices, total: total, label: node.text)
        let legend = Legend(slices: slices, total: total)
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: CardSpace.lg) { ring; legend }
            VStack(alignment: .leading, spacing: CardSpace.md) { ring.frame(maxWidth: .infinity); legend }
        }
        .cardSurface()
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
            .chartBackground { _ in if total <= 0 { Circle().strokeBorder(CardColor.stroke, lineWidth: size * 0.18) } }
            .frame(width: size, height: size)
            .overlay {
                VStack(spacing: 0) {
                    Text(total.cardNumber).font(CardFont.title).foregroundStyle(CardColor.textPrimary).lineLimit(1).minimumScaleFactor(0.5)
                    if let label, !label.isEmpty {
                        Text(label).font(CardFont.footnote).foregroundStyle(CardColor.textSecondary).lineLimit(2).multilineTextAlignment(.center).minimumScaleFactor(0.8)
                    }
                }
                .frame(width: size * 0.5)
            }
        }
    }

    private struct Legend: View {
        let slices: [Slice], total: Double

        var body: some View {
            VStack(alignment: .leading, spacing: CardSpace.sm) {
                ForEach(slices) { slice in
                    HStack(alignment: .firstTextBaseline, spacing: CardSpace.sm) {
                        Circle().fill(slice.color).frame(width: 8, height: 8)
                        Text(slice.label).font(CardFont.row).foregroundStyle(CardColor.textPrimary).frame(maxWidth: .infinity, alignment: .leading)
                        Text(slice.value.cardNumber).font(CardFont.row).monospacedDigit().foregroundStyle(CardColor.textPrimary)
                        if total > 0 { Text(share(slice.value / total)).font(CardFont.caption).monospacedDigit().foregroundStyle(CardColor.textSecondary).frame(minWidth: 34, alignment: .trailing) }
                    }
                }
                if total <= 0 { Text("No data").font(CardFont.caption).foregroundStyle(CardColor.textSecondary) }
            }
            .frame(minWidth: 140)
        }

        private func share(_ fraction: Double) -> String {
            fraction > 0 && fraction < 0.01 ? "<1%" : fraction.formatted(.percent.precision(.fractionLength(0)))
        }
    }
}
