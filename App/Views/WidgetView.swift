import Charts
import RChat
import RTools
import SwiftUI

extension EnvironmentValues {
    /// Where a live card reads from. Without it a card keeps the snapshot it was drawn with.
    @Entry var cardSources: CardSources?
}

/// A card the model drew with `render_ui`, from a closed set of native parts. Every size follows the width it is given, text wraps, and a long list scrolls with the chat.
/// A press does not run anything: it hands the message to `send`, and Rick answers it like anything the user typed.
struct WidgetView: View {
    let card: WidgetCard
    /// Sends a press as a message and says whether it went. Nil where the chat is only being read.
    let send: ((String) -> Bool)?
    @State private var values: [String: String] = [:]
    @State private var pressed: String?
    @State private var live: WidgetTree?
    @Environment(\.cardSources) private var sources
    @Environment(\.rickContentHidden) private var hidden

    private struct Reading: Equatable { let tree: WidgetTree, hidden: Bool }

    var body: some View {
        WidgetNodeView(node: (live ?? card.tree).root, values: $values, pressed: pressed, canPress: send != nil) { action in
            guard pressed == nil, let message = card.press(action, values: values), send?(message) == true else { return }
            pressed = action
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(card.fallback)
        // Ends when the view goes or the notch closes, so a card out of sight reads nothing.
        .task(id: Reading(tree: card.tree, hidden: hidden)) {
            guard !hidden else { return }
            live = nil
            await sources?.keepFresh(card.tree) { live = $0 }
        }
    }
}

private struct WidgetNodeView: View {
    let node: WidgetNode
    @Binding var values: [String: String]
    let pressed: String?
    let canPress: Bool
    let press: (String) -> Void

    private func child(_ node: WidgetNode) -> WidgetNodeView { WidgetNodeView(node: node, values: $values, pressed: pressed, canPress: canPress, press: press) }
    private var children: [WidgetNode] { node.children ?? [] }

    var body: some View {
        switch node.type {
        case .text: Text(node.text ?? "").font(font).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        case .col: VStack(alignment: .leading, spacing: RickSpacing.sm) { ForEach(Array(children.enumerated()), id: \.offset) { _, kid in child(kid) } }
        case .row: ViewThatFits(in: .horizontal) {
            HStack(alignment: .firstTextBaseline, spacing: RickSpacing.md) { ForEach(Array(children.enumerated()), id: \.offset) { _, kid in child(kid) } }
            VStack(alignment: .leading, spacing: RickSpacing.sm) { ForEach(Array(children.enumerated()), id: \.offset) { _, kid in child(kid) } }
        }
        case .card:
            VStack(alignment: .leading, spacing: RickSpacing.sm) {
                if let title = node.text { Text(title).font(.rickRowEmphasis) }
                ForEach(Array(children.enumerated()), id: \.offset) { _, kid in child(kid) }
            }
            .padding(RickSpacing.md)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: RickRadius.card, style: .continuous).fill(Color.rickSurface).strokeBorder(Color.rickStroke, lineWidth: 1))
        case .list:
            LazyVStack(alignment: .leading, spacing: RickSpacing.xs) {
                ForEach(Array((node.items ?? []).enumerated()), id: \.offset) { _, item in
                    VStack(alignment: .leading, spacing: 0) {
                        Text(item.title).font(.rickRow)
                        if let detail = item.detail { Text(detail).font(.rickCaption).foregroundStyle(Color.rickTextSecondary) }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                ForEach(node.liveNotes, id: \.self) { Text($0).font(.rickCaption).foregroundStyle(Color.rickTextSecondary) }
            }
        case .table:
            ScrollView(.horizontal) {
                Grid(alignment: .leading, horizontalSpacing: RickSpacing.md, verticalSpacing: RickSpacing.xxs) {
                    GridRow { ForEach(Array((node.columns ?? []).enumerated()), id: \.offset) { _, column in Text(column).font(.rickCaptionMedium).foregroundStyle(Color.rickTextSecondary) } }
                    Divider()
                    ForEach(Array((node.rows ?? []).enumerated()), id: \.offset) { _, row in
                        GridRow { ForEach(Array(row.enumerated()), id: \.offset) { _, cell in Text(cell).font(.rickRow) } }
                    }
                }
            }
        case .chart: ChartPart(points: node.points ?? [], line: node.chart == .line)
        case .button:
            Button { if let action = node.action { press(action) } } label: {
                if let action = node.action, pressed == action { Label(node.text ?? "", systemImage: "checkmark") } else { Text(node.text ?? "") }
            }
            .buttonStyle(.bordered)
            .disabled(pressed != nil || !canPress)
        case .input:
            TextField(node.text ?? "", text: field, prompt: node.placeholder.map(Text.init))
                .textFieldStyle(.roundedBorder)
        case .slider:
            let low = node.min ?? 0, high = node.max ?? 1
            let current = Binding(get: { min(max(Double(values[node.name ?? ""] ?? "") ?? node.value ?? low, low), high) },
                                  set: { values[node.name ?? ""] = "\($0)" })
            VStack(alignment: .leading, spacing: 0) {
                Slider(value: current, in: low...high) { Text(node.text ?? "") }
                Text(current.wrappedValue.formatted(.number.precision(.fractionLength(0...2)))).font(.rickCaption).foregroundStyle(Color.rickTextSecondary)
            }
        case .image:
            VStack(spacing: RickSpacing.xxs) {
                Image(systemName: node.symbol ?? "questionmark").font(.title2).accessibilityHidden(node.text == nil)
                if let caption = node.text { Text(caption).font(.rickCaption).foregroundStyle(Color.rickTextSecondary) }
            }
        case .progress: ProgressView(value: node.value ?? 0) { if let label = node.text { Text(label).font(.rickCaption) } }
        case .html:
            SandboxedHTML(html: node.html ?? "")
                .aspectRatio(4 / 3, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous))
        }
    }

    private var field: Binding<String> { Binding(get: { values[node.name ?? ""] ?? "" }, set: { values[node.name ?? ""] = $0 }) }

    private var font: Font {
        switch node.style {
        case .title?: .rickRowEmphasis
        case .caption?: .rickCaption
        case .mono?: .rickMono
        default: .rickBody
        }
    }
}

private struct ChartPart: View {
    let points: [WidgetNode.Point]
    let line: Bool

    var body: some View {
        let marks = Array(points.enumerated())
        Chart(marks, id: \.offset) { index, point in
            if line { LineMark(x: .value("Item", index), y: .value("Value", point.value)) }
            else { BarMark(x: .value("Item", index), y: .value("Value", point.value)) }
        }
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 6)) { value in
                AxisGridLine()
                if let index = value.as(Int.self), points.indices.contains(index) { AxisValueLabel { Text(points[index].label) } }
            }
        }
        .aspectRatio(2, contentMode: .fit)
        .accessibilityLabel(points.prefix(12).map { "\($0.label) \($0.value.formatted())" }.joined(separator: ", "))
    }
}
