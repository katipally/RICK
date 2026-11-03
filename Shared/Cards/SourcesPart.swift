import RCore
import SwiftUI

/// Links the model cites. Nothing here loads a page, an icon or a preview; a link opens only when the person taps it.
struct SourcesPart: View {
    let node: WidgetNode
    @State private var showAll = false

    private static let collapsedCount = 4
    private var items: [WidgetNode.Item] { node.items ?? [] }

    var body: some View {
        if items.count == 1, let item = items.first {
            VStack(alignment: .leading, spacing: CardSpace.xs) {
                heading
                LinkCard(item: item)
            }
        } else {
            VStack(alignment: .leading, spacing: CardSpace.sm) {
                heading
                let shown = showAll ? items.count : min(items.count, Self.collapsedCount)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(0..<shown, id: \.self) { SourceRow(number: $0 + 1, item: items[$0]) }
                }
                if items.count > Self.collapsedCount {
                    Button(showAll ? "Show fewer" : "Show \(items.count - Self.collapsedCount) more") { showAll.toggle() }
                        .buttonStyle(.plain).font(CardFont.caption.weight(.medium)).foregroundStyle(CardColor.accent)
                }
            }
            .cardSurface()
            .accessibilityElement(children: .contain)
        }
    }

    @ViewBuilder private var heading: some View {
        if let title = node.text, !title.isEmpty { Text(title).font(CardFont.caption).foregroundStyle(CardColor.textSecondary) }
    }
}

private extension WidgetNode.Item {
    /// The host as the system will connect to it, so a lookalike name reads as its punycode form.
    var host: String? { url.flatMap { URLComponents(string: $0)?.encodedHost } }
    var link: URL? { url.flatMap { URL(string: $0) }.flatMap { $0.scheme?.lowercased() == "https" ? $0 : nil } }
    var initial: String { String((host.map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 } ?? title).first(where: \.isLetter) ?? "?").uppercased() }
}

private struct Badge: View {
    let text: String
    @ScaledMetric private var size = 28.0

    var body: some View {
        Text(text).font(CardFont.row.weight(.semibold)).foregroundStyle(CardColor.accent)
            .frame(width: size, height: size)
            .background(Circle().fill(CardColor.accent.opacity(0.15)))
            .accessibilityHidden(true)
    }
}

private struct SourceRow: View {
    let number: Int
    let item: WidgetNode.Item
    @Environment(\.openURL) private var openURL

    var body: some View {
        let content = HStack(alignment: .top, spacing: CardSpace.sm) {
            Text("\(number)").font(CardFont.footnote.monospacedDigit()).foregroundStyle(CardColor.textTertiary).frame(minWidth: 12, alignment: .trailing).padding(.top, CardSpace.xs)
            Badge(text: item.initial)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(CardFont.row).foregroundStyle(CardColor.textPrimary).lineLimit(3)
                if let line = item.host ?? item.detail { Text(line).font(CardFont.caption).foregroundStyle(CardColor.textSecondary).lineLimit(1).truncationMode(.middle) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if item.link != nil { Image(systemName: "arrow.up.right").font(CardFont.footnote).foregroundStyle(CardColor.textTertiary).padding(.top, CardSpace.xs).accessibilityHidden(true) }
        }
        .padding(.vertical, CardSpace.xs)
        .contentShape(Rectangle())
        if let link = item.link {
            Button { openURL(link) } label: { content }.buttonStyle(.plain)
                .accessibilityLabel("\(number). \(item.title), \(item.host ?? "")").accessibilityHint("Opens the link")
        } else {
            content.accessibilityElement(children: .combine)
        }
    }
}

private struct LinkCard: View {
    let item: WidgetNode.Item
    @Environment(\.openURL) private var openURL
    @ScaledMetric private var glyph = 36.0

    var body: some View {
        let content = VStack(alignment: .leading, spacing: CardSpace.sm) {
            HStack(alignment: .top, spacing: CardSpace.md) {
                Image(systemName: item.symbol ?? "globe").font(.system(size: glyph * 0.5)).foregroundStyle(CardColor.accent)
                    .frame(width: glyph, height: glyph).background(RoundedRectangle(cornerRadius: CardRadius.control, style: .continuous).fill(CardColor.accent.opacity(0.15)))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: CardSpace.xs) {
                    Text(item.title).font(CardFont.title).foregroundStyle(CardColor.textPrimary).lineLimit(3)
                    if let detail = item.detail { Text(detail).font(CardFont.row).foregroundStyle(CardColor.textSecondary).lineLimit(3) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if item.link != nil || item.host != nil {
                HStack(spacing: CardSpace.sm) {
                    if let host = item.host { Text(host).font(CardFont.caption).foregroundStyle(CardColor.textSecondary).lineLimit(1).truncationMode(.middle) }
                    Spacer(minLength: CardSpace.sm)
                    if item.link != nil { Label("Open", systemImage: "arrow.up.right").font(CardFont.caption.weight(.semibold)).foregroundStyle(CardColor.accent).fixedSize() }
                }
            }
        }
        .padding(CardSpace.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: CardRadius.control, style: .continuous).fill(CardColor.surface).strokeBorder(CardColor.stroke, lineWidth: 1))
        .contentShape(Rectangle())
        if let link = item.link {
            Button { openURL(link) } label: { content }.buttonStyle(.plain)
                .accessibilityLabel("\(item.title), \(item.host ?? "")").accessibilityHint("Opens the link")
        } else {
            content.accessibilityElement(children: .combine)
        }
    }
}
