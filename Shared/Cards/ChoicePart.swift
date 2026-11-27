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
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            if let label = node.text, !label.isEmpty { Text(label).font(Font.rickRow).foregroundStyle(Color.rickTextSecondary) }
            switch node.mode {
            case .chips?: chips
            case .segments?: ViewThatFits(in: .horizontal) { segments; rows }
            case .swatch?: swatches
            case .checks?: checks
            default: rows
            }
        }
        .rickCard(.tile)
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

    private func animated(_ body: () -> Void) { if reduceMotion { body() } else { withAnimation(RickMotion.micro, body) } }

    // MARK: list, radio or checkbox rows

    private var rows: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xxs) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                let on = picked.contains(index)
                Button { animated { toggle(index) } } label: {
                    HStack(alignment: .top, spacing: RickSpacing.sm) {
                        Image(systemName: several ? (on ? "checkmark.square.fill" : "square") : (on ? "largecircle.fill.circle" : "circle"))
                            .foregroundStyle(on ? Color.rickAccent : Color.rickTextTertiary)
                        titleAndDetail(item, struck: false)
                    }
                    .padding(.vertical, RickSpacing.hair)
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
            Text(item.title).font(Font.rickBody).foregroundStyle(Color.rickTextPrimary).strikethrough(struck)
            if let detail = item.detail, !detail.isEmpty { Text(detail).font(Font.rickCaption).foregroundStyle(Color.rickTextSecondary) }
        }
        .multilineTextAlignment(.leading)
        .opacity(struck ? RickOpacity.dimmed : 1)
    }

    // MARK: chips

    private var chips: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            FlowLayout(spacing: RickSpacing.sm) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    chip(item.title, on: picked.contains(index), removable: false) { animated { toggle(index) } }
                }
                ForEach(tags, id: \.self) { tag in
                    chip(tag, on: true, removable: true) { animated { commit(picked, tags: tags.filter { $0 != tag }) } }
                }
            }
            if taking, tags.count < WidgetLimits.choiceItems {
                HStack(spacing: RickSpacing.sm) {
                    TextField(node.text ?? "Add", text: $draft, prompt: Text(node.placeholder ?? ""))
                        .textFieldStyle(.plain).font(Font.rickBody)
                        .onSubmit(addDraft)
                    Button(action: addDraft) { Image(systemName: "plus.circle.fill").foregroundStyle(Color.rickAccent).rickHitTarget() }
                        .buttonStyle(.plain).disabled(newTag == nil).accessibilityLabel("Add")
                }
                .padding(.horizontal, RickSpacing.md).padding(.vertical, RickSpacing.sm)
                .background(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous).fill(Color.rickSurface))
            }
        }
    }

    private func chip(_ title: String, on: Bool, removable: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: RickSpacing.xxs) {
                if on { Image(systemName: removable ? "xmark" : "checkmark").font(Font.rickFootnote.weight(.bold)) }
                Text(title).multilineTextAlignment(.leading)
            }
            .font(Font.rickRow)
            .foregroundStyle(on ? Color.rickAccent : Color.rickTextPrimary)
            .padding(.horizontal, RickSpacing.md).padding(.vertical, RickSpacing.sm)
            .background(Capsule().fill(on ? Color.rickAccent.opacity(RickOpacity.tint) : Color.rickSurface))
            .overlay(Capsule().strokeBorder(on ? Color.rickAccent : Color.rickStroke, lineWidth: RickSize.hairline))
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
        #if os(macOS)
        RickTabs(items.indices.map { RickTabItem($0, items[$0].title) },
                 selection: Binding(get: { picked.first ?? -1 }, set: toggle), style: .segment)
            .fixedSize(horizontal: true, vertical: false)
        #else
        Picker(selection: Binding(get: { picked.first ?? -1 }, set: toggle)) {
            ForEach(items.indices, id: \.self) { Text(items[$0].title).tag($0) }
        } label: { EmptyView() }
            .pickerStyle(.segmented)
        #endif
    }

    // MARK: swatch

    private var swatches: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 36), spacing: RickSpacing.sm)], alignment: .leading, spacing: RickSpacing.sm) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    let on = picked.contains(index), color = Color(hex: item.detail) ?? Color.rickTextTertiary
                    Button { animated { toggle(index) } } label: {
                        Circle().fill(color).padding(on ? 5 : 0)
                            .overlay { if on { Image(systemName: "checkmark").font(Font.rickRow.weight(.bold)).foregroundStyle(color.isLight ? .black : .white) } }
                            .overlay(Circle().strokeBorder(on ? color : Color.rickStroke, lineWidth: on ? 2 : 1))
                            .aspectRatio(1, contentMode: .fit)
                            .frame(maxWidth: 40)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item.title)
                    .accessibilityAddTraits(on ? .isSelected : [])
                }
            }
            if let index = picked.first { Text(items[index].title).font(Font.rickCaption).foregroundStyle(Color.rickTextSecondary) }
        }
    }

    // MARK: checks

    private var checks: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xxs) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                let on = picked.contains(index)
                Button { animated { toggle(index) } } label: {
                    HStack(alignment: .top, spacing: RickSpacing.sm) {
                        Image(systemName: on ? "checkmark.circle.fill" : "circle").foregroundStyle(on ? Color.rickSuccess : Color.rickTextTertiary)
                        titleAndDetail(item, struck: on)
                    }
                    .padding(.vertical, RickSpacing.hair)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
            Text("\(picked.count) of \(items.count) done").font(Font.rickCaption).monospacedDigit().foregroundStyle(Color.rickTextSecondary)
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
