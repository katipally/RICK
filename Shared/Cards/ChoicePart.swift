import RCore
import SwiftUI

/// A field. The value is the picked item's title, or for `multi` the picked titles joined with ", ". Nil means the person has not chosen, so the preselected `value` index applies.
/// Chips with a `placeholder` also take the person's own tags, which follow the picked items in the value. Checks send `none` when nothing is checked.
struct ChoicePart: View {
    let node: WidgetNode
    @Binding var selection: String?

    @State private var draft = ""
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var items: [WidgetNode.Item] { node.items ?? [] }
    private var several: Bool { node.mode == .checks || (node.multi ?? (node.mode == .chips)) }
    private var taking: Bool { node.mode == .chips && node.placeholder != nil }

    private var entries: [String] {
        guard let selection else { return [] }
        return several ? selection.components(separatedBy: ", ").filter { !$0.isEmpty && ($0 != "none" || node.mode != .checks) } : [selection]
    }

    private var picked: Set<Int> {
        if selection != nil { return Set(items.indices.filter { entries.contains(items[$0].title) }) }
        if node.mode == .checks { return Set(items.indices.filter { items[$0].status == .complete }) }
        return node.value.map { Set([Int($0)].filter(items.indices.contains)) } ?? []
    }

    private var tags: [String] { taking ? entries.filter { title in !items.contains { $0.title == title } } : [] }

    var body: some View {
        VStack(alignment: .leading, spacing: CardSpace.sm) {
            if let label = node.text, !label.isEmpty { Text(label).font(CardFont.row).foregroundStyle(CardColor.textSecondary) }
            switch node.mode {
            case .chips?: chips
            case .segments?: ViewThatFits(in: .horizontal) { segments; rows }
            case .swatch?: swatches
            case .checks?: checks
            default: rows
            }
        }
        .cardSurface()
        .sensoryFeedback(.selection, trigger: selection)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(node.summary)
    }

    private func commit(_ chosen: Set<Int>, tags: [String]) {
        let titles = items.indices.filter(chosen.contains).map { items[$0].title } + tags
        selection = titles.isEmpty ? (node.mode == .checks ? "none" : node.value == nil ? nil : "") : titles.joined(separator: ", ")
    }

    private func toggle(_ index: Int) {
        var chosen = picked
        if several { if chosen.remove(index) == nil { chosen.insert(index) } } else { chosen = [index] }
        commit(chosen, tags: tags)
    }

    private func animated(_ body: () -> Void) { if reduceMotion { body() } else { withAnimation(.snappy(duration: 0.2), body) } }

    // MARK: list, radio or checkbox rows

    private var rows: some View {
        VStack(alignment: .leading, spacing: CardSpace.xs) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                let on = picked.contains(index)
                Button { animated { toggle(index) } } label: {
                    HStack(alignment: .top, spacing: CardSpace.sm) {
                        Image(systemName: several ? (on ? "checkmark.square.fill" : "square") : (on ? "largecircle.fill.circle" : "circle"))
                            .foregroundStyle(on ? CardColor.accent : CardColor.textTertiary)
                        titleAndDetail(item, struck: false)
                    }
                    .padding(.vertical, 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }

    private func titleAndDetail(_ item: WidgetNode.Item, struck: Bool) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(item.title).font(CardFont.body).foregroundStyle(CardColor.textPrimary).strikethrough(struck)
            if let detail = item.detail, !detail.isEmpty { Text(detail).font(CardFont.caption).foregroundStyle(CardColor.textSecondary) }
        }
        .multilineTextAlignment(.leading)
        .opacity(struck ? 0.55 : 1)
    }

    // MARK: chips

    private var chips: some View {
        VStack(alignment: .leading, spacing: CardSpace.sm) {
            FlowLayout(spacing: CardSpace.sm) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    chip(item.title, on: picked.contains(index), removable: false) { animated { toggle(index) } }
                }
                ForEach(tags, id: \.self) { tag in
                    chip(tag, on: true, removable: true) { animated { commit(picked, tags: tags.filter { $0 != tag }) } }
                }
            }
            if taking, tags.count < WidgetLimits.choiceItems {
                HStack(spacing: CardSpace.sm) {
                    TextField(node.text ?? "Add", text: $draft, prompt: Text(node.placeholder ?? ""))
                        .textFieldStyle(.plain).font(CardFont.body)
                        .onSubmit(addDraft)
                    Button(action: addDraft) { Image(systemName: "plus.circle.fill").foregroundStyle(CardColor.accent) }
                        .buttonStyle(.plain).disabled(newTag == nil).accessibilityLabel("Add")
                }
                .padding(.horizontal, CardSpace.md).padding(.vertical, CardSpace.sm)
                .background(RoundedRectangle(cornerRadius: CardRadius.control, style: .continuous).fill(CardColor.surface))
            }
        }
    }

    private func chip(_ title: String, on: Bool, removable: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: CardSpace.xs) {
                if on { Image(systemName: removable ? "xmark" : "checkmark").font(CardFont.footnote.weight(.bold)) }
                Text(title).multilineTextAlignment(.leading)
            }
            .font(CardFont.row)
            .foregroundStyle(on ? CardColor.accent : CardColor.textPrimary)
            .padding(.horizontal, CardSpace.md).padding(.vertical, CardSpace.sm)
            .background(Capsule().fill(on ? CardColor.accent.opacity(0.18) : CardColor.surface))
            .overlay(Capsule().strokeBorder(on ? CardColor.accent : CardColor.stroke, lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityHint(removable ? "Removes this tag" : "")
    }

    /// The draft as a tag: no commas or newlines, at most `tagChars`, and not one the person already has or an item already offers.
    private var newTag: String? {
        let tag = String(draft.filter { $0 != "," && !$0.isNewline }.trimmingCharacters(in: .whitespaces).prefix(WidgetLimits.tagChars)).trimmingCharacters(in: .whitespaces)
        let known = (items.map(\.title) + tags).map { $0.lowercased() }
        return tag.isEmpty || known.contains(tag.lowercased()) ? nil : tag
    }

    private func addDraft() {
        defer { draft = "" }
        guard let tag = newTag else { return }
        animated { commit(picked, tags: tags + [tag]) }
    }

    // MARK: segments

    private var segments: some View {
        Picker(node.text ?? "Choice", selection: Binding(get: { picked.first.map { items[$0].title } ?? "" }, set: { title in items.firstIndex { $0.title == title }.map(toggle) })) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, item in Text(item.title).tag(item.title) }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .fixedSize(horizontal: true, vertical: false)
    }

    // MARK: swatch

    private var swatches: some View {
        VStack(alignment: .leading, spacing: CardSpace.sm) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 36), spacing: CardSpace.sm)], alignment: .leading, spacing: CardSpace.sm) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    let on = picked.contains(index), color = Color(hex: item.detail) ?? CardColor.textTertiary
                    Button { animated { toggle(index) } } label: {
                        Circle().fill(color).padding(on ? 5 : 0)
                            .overlay { if on { Image(systemName: "checkmark").font(CardFont.row.weight(.bold)).foregroundStyle(color.isLight ? .black : .white) } }
                            .overlay(Circle().strokeBorder(on ? color : CardColor.stroke, lineWidth: on ? 2 : 1))
                            .aspectRatio(1, contentMode: .fit)
                            .frame(maxWidth: 40)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.title)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            if let index = picked.first { Text(items[index].title).font(CardFont.caption).foregroundStyle(CardColor.textSecondary) }
        }
    }

    // MARK: checks

    private var checks: some View {
        VStack(alignment: .leading, spacing: CardSpace.xs) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                let on = picked.contains(index)
                Button { animated { toggle(index) } } label: {
                    HStack(alignment: .top, spacing: CardSpace.sm) {
                        Image(systemName: on ? "checkmark.circle.fill" : "circle").foregroundStyle(on ? CardColor.success : CardColor.textTertiary)
                        titleAndDetail(item, struck: on)
                    }
                    .padding(.vertical, 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            Text("\(picked.count) of \(items.count) done").font(CardFont.caption).monospacedDigit().foregroundStyle(CardColor.textSecondary)
        }
    }
}

private extension Color {
    /// `#RRGGBB`, or nil for anything else.
    init?(hex: String?) {
        guard let hex, hex.count == 7, hex.hasPrefix("#"), let value = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        self.init(red: Double(value >> 16 & 0xFF) / 255, green: Double(value >> 8 & 0xFF) / 255, blue: Double(value & 0xFF) / 255)
    }

    /// Whether black reads better than white on it, by the standard luminance weights.
    var isLight: Bool {
        let c = resolve(in: EnvironmentValues())
        return 0.2126 * c.red + 0.7152 * c.green + 0.0722 * c.blue > 0.55
    }
}
