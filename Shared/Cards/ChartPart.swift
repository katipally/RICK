import Charts
import RCore
import SwiftUI

/// A line or bar chart. Hover (Mac) or tap reads the nearest point; nothing here needs a drag, so the chat still scrolls.
struct ChartPart: View {
    let node: WidgetNode
    @State private var selected: Int?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var points: [WidgetNode.Point] { node.points ?? [] }
    private var color: Color { (node.tone ?? .accent).color }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xxs) {
            if let title = node.text, !title.isEmpty { Text(title).font(Font.rickCaption).foregroundStyle(Color.rickTextSecondary) }
            if points.isEmpty {
                Text("No data").font(Font.rickRow).foregroundStyle(Color.rickTextSecondary).frame(maxWidth: .infinity, minHeight: 60)
            } else {
                readout
                chart
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(node.summary)
    }

    private var shown: Int { min(selected ?? points.count - 1, points.count - 1) }

    private var readout: some View {
        let point = points[shown]
        return HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
            Text(point.value.cardNumber + (node.unit.map { " " + $0 } ?? "")).font(.title3.weight(.semibold)).monospacedDigit().foregroundStyle(Color.rickTextPrimary)
            Text(point.label).font(Font.rickCaption).foregroundStyle(Color.rickTextSecondary).lineLimit(1)
            if shown > 0, let first = points.first, first.value != 0, abs(first.value) > 1e-9 {
                let change = (point.value - first.value) / abs(first.value)
                Text(change.formatted(.percent.precision(.fractionLength(0...1)).sign(strategy: .always())) + " vs " + first.label).font(Font.rickCaption).foregroundStyle(Color.rickTextTertiary).lineLimit(1)
            }
        }
    }

    private var chart: some View {
        Chart {
            ForEach(Array(points.enumerated()), id: \.offset) { index, point in
                if node.chart == .line { LineMark(x: .value("Item", index), y: .value("Value", point.value)).interpolationMethod(.monotone) }
                else { BarMark(x: .value("Item", index), y: .value("Value", point.value)).opacity(selected == nil || selected == index ? 1 : 0.45) }
            }
            if points.count == 1 { PointMark(x: .value("Item", 0), y: .value("Value", points[0].value)).symbolSize(60) }
            if let selected {
                RuleMark(x: .value("Item", selected)).foregroundStyle(Color.rickTextTertiary).lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 3]))
                if node.chart == .line { PointMark(x: .value("Item", selected), y: .value("Value", points[min(selected, points.count - 1)].value)).symbolSize(60) }
            }
        }
        .foregroundStyle(color)
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 6)) { value in
                AxisGridLine()
                if let index = value.as(Int.self), points.indices.contains(index) { AxisValueLabel { Text(points[index].label) } }
            }
        }
        .chartXScale(domain: node.chart == .line ? 0...Double(max(points.count - 1, 1)) : -0.5...(Double(points.count) - 0.5))
        .chartOverlay { proxy in
            GeometryReader { geometry in
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onContinuousHover { phase in
                        switch phase {
                        case .active(let point): selected = nearest(point.x, proxy: proxy, geometry: geometry)
                        case .ended: selected = nil
                        }
                    }
                    .gesture(SpatialTapGesture().onEnded { tap in
                        let hit = nearest(tap.location.x, proxy: proxy, geometry: geometry)
                        selected = hit == selected ? nil : hit
                    })
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: selected)
        .aspectRatio(2, contentMode: .fit)
        .frame(maxHeight: 240)
    }

    /// O(1): the plot's x scale is linear in the index, so rounding the scaled value finds the nearest point.
    private func nearest(_ x: CGFloat, proxy: ChartProxy, geometry: GeometryProxy) -> Int? {
        guard let frame = proxy.plotFrame, let index = proxy.value(atX: x - geometry[frame].origin.x, as: Double.self) else { return nil }
        return min(max(Int(index.rounded()), 0), points.count - 1)
    }
}
