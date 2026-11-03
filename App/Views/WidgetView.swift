import RChat
import RStore
import RTools
import SwiftUI

extension EnvironmentValues {
    /// Where a live card reads from. Without it a card keeps the snapshot it was drawn with.
    @Entry var cardSources: CardSources?
}

extension AttachmentStore {
    var cardAttachments: CardAttachments { CardAttachments(id: directory.path) { file in data(for: ImageSource(mediaType: "", file: file)) } }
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
    @Environment(\.attachmentStore) private var attachments
    @Environment(\.rickContentHidden) private var hidden

    private struct Reading: Equatable { let tree: WidgetTree, hidden: Bool }

    var body: some View {
        WidgetNodeView(node: (live ?? card.tree).root, values: $values, pressed: pressed, canPress: send != nil) { action in
            guard pressed == nil, let message = card.press(action, values: values), send?(message) == true else { return }
            pressed = action
        }
        .environment(\.cardAttachments, attachments?.cardAttachments)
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
        case .text: TextPart(node: node)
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
        case .chart: ChartPart(node: node)
        case .button where node.mode != nil: ButtonPart(node: node, pressed: pressed, canPress: canPress, press: press)
        case .button:
            Button { if let action = node.action { press(action) } } label: {
                if let action = node.action, pressed == action { Label(node.text ?? "", systemImage: "checkmark") } else { Text(node.text ?? "") }
            }
            .buttonStyle(.bordered)
            .disabled(pressed != nil || !canPress)
        case .input where node.mode != nil: InputPart(node: node, selection: $values[node.name ?? ""])
        case .input:
            TextField(node.text ?? "", text: field, prompt: node.placeholder.map(Text.init))
                .textFieldStyle(.roundedBorder)
        case .slider where node.mode != nil: SliderPart(node: node, selection: $values[node.name ?? ""])
        case .slider:
            let low = node.min ?? 0, high = node.max ?? 1
            let current = Binding(get: { min(max(Double(values[node.name ?? ""] ?? "") ?? node.value ?? low, low), high) },
                                  set: { values[node.name ?? ""] = WidgetValue.number($0) })
            VStack(alignment: .leading, spacing: 0) {
                if let step = node.step {
                    Slider(value: current, in: low...high, step: step) { Text(node.text ?? "") }
                } else {
                    Slider(value: current, in: low...high) { Text(node.text ?? "") }
                }
                Text(current.wrappedValue.formatted(.number.precision(.fractionLength(0...2)))).font(.rickCaption).foregroundStyle(Color.rickTextSecondary)
            }
        case .image where node.mode != nil: ImagePart(node: node)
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
        case .stat: StatPart(node: node)
        case .ring: RingPart(node: node)
        case .timeline: TimelinePart(node: node)
        case .callout: CalloutPart(node: node) { ForEach(Array(children.enumerated()), id: \.offset) { _, kid in child(kid) } }
        case .steps: StepsPart(node: node)
        case .rating: RatingPart(node: node, score: $values[node.name ?? ""])
        case .sources: SourcesPart(node: node)
        case .choice: ChoicePart(node: node, selection: $values[node.name ?? ""])
        case .heatmap: HeatmapPart(node: node)
        case .flashcards: FlashcardsPart(node: node)
        case .date: DatePart(node: node, selection: $values[node.name ?? ""])
        case .prompts: PromptsPart(node: node, pressed: pressed, canPress: canPress, press: press)
        case .timer: TimerPart(node: node)
        }
    }

    private var field: Binding<String> { Binding(get: { values[node.name ?? ""] ?? "" }, set: { values[node.name ?? ""] = $0 }) }
}
