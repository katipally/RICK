import Charts
import RCore
import SwiftUI

/// Draws a card Rick sent. A button sends its message back as a normal chat turn, so what it leads to goes through the same approval gate as anything typed.
struct WidgetCardView: View {
    let card: WidgetCard
    let press: (String, [String: String]) -> Void
    @State private var values: [String: String] = [:]

    var body: some View {
        WidgetNodeView(node: card.tree.root, fallback: card.fallback, values: $values, press: press)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.6), in: .rect(cornerRadius: 16, style: .continuous))
    }
}

private struct WidgetNodeView: View {
    let node: WidgetNode
    let fallback: String
    @Binding var values: [String: String]
    let press: (String, [String: String]) -> Void

    var body: some View {
        switch node.type {
        case .text: Text(node.text ?? "").font(font).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        case .row:
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 12) { children }
                VStack(alignment: .leading, spacing: 8) { children }
            }
        case .col: VStack(alignment: .leading, spacing: 8) { children }
        case .card:
            VStack(alignment: .leading, spacing: 8) {
                if let title = node.text { Text(title).font(.headline) }
                children
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(.background.opacity(0.6), in: .rect(cornerRadius: 12, style: .continuous))
        case .list:
            VStack(alignment: .leading, spacing: 8) {
                ForEach(Array((node.items ?? []).enumerated()), id: \.offset) { _, item in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title)
                        if let detail = item.detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
                    }
                }
                ForEach(node.liveNotes, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        case .table: table
        case .chart: chart
        case .button:
            Button(node.text ?? "") { press(node.action ?? "", values) }.buttonStyle(.borderedProminent)
        case .input:
            TextField(node.placeholder ?? node.text ?? node.name ?? "", text: field(node.name ?? ""))
                .padding(10).background(.background.opacity(0.6), in: .rect(cornerRadius: 10))
        case .slider: slider
        case .image:
            VStack(spacing: 4) {
                Image(systemName: node.symbol ?? "questionmark").font(.largeTitle).accessibilityHidden(true)
                if let caption = node.text { Text(caption).font(.caption) }
            }
        case .progress:
            ProgressView(value: node.value ?? 0) { if let label = node.text { Text(label).font(.footnote) } }
        case .html:
            Text(fallback.isEmpty ? "This card is a page that opens on your Mac." : fallback)
        }
    }

    private var children: some View {
        ForEach(Array((node.children ?? []).enumerated()), id: \.offset) { _, child in
            WidgetNodeView(node: child, fallback: fallback, values: $values, press: press)
        }
    }

    private var font: Font {
        switch node.style { case .title?: .title3.bold(); case .caption?: .caption; case .mono?: .system(.footnote, design: .monospaced); default: .body }
    }

    private func field(_ name: String) -> Binding<String> { Binding(get: { values[name] ?? "" }, set: { values[name] = $0 }) }

    private var table: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                GridRow { ForEach(Array((node.columns ?? []).enumerated()), id: \.offset) { _, name in Text(name).font(.caption.weight(.semibold)) } }
                Divider()
                ForEach(Array((node.rows ?? []).enumerated()), id: \.offset) { _, row in
                    GridRow { ForEach(Array(row.enumerated()), id: \.offset) { _, cell in Text(cell).font(.footnote) } }
                }
            }
        }
    }

    private var chart: some View {
        Chart(Array((node.points ?? []).enumerated()), id: \.offset) { _, point in
            if node.chart == .line { LineMark(x: .value("Label", point.label), y: .value("Value", point.value)) }
            else { BarMark(x: .value("Label", point.label), y: .value("Value", point.value)) }
        }
        .aspectRatio(1.8, contentMode: .fit)
        .accessibilityLabel(node.text ?? "Chart")
    }

    @ViewBuilder
    private var slider: some View {
        let name = node.name ?? ""
        let low = node.min ?? 0, high = node.max ?? 1
        VStack(alignment: .leading) {
            if let label = node.text { Text(label).font(.footnote) }
            Slider(value: Binding(get: { values[name].flatMap(Double.init) ?? node.value ?? low }, set: { values[name] = String($0) }), in: low...high)
        }
    }
}
