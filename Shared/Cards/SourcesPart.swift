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
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                heading
                LinkCard(item: item)
            }
        } else {
            VStack(alignment: .leading, spacing: RickSpacing.sm) {
                heading
                let shown = showAll ? items.count : min(items.count, Self.collapsedCount)
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(0..<shown, id: \.self) { SourceRow(number: $0 + 1, item: items[$0]) }
                }
                if items.count > Self.collapsedCount {
                    Button(showAll ? "Show fewer" : "Show \(items.count - Self.collapsedCount) more") { showAll.toggle() }
                        .buttonStyle(.rick(.ghost, size: .bare)).font(Font.rickCaption.weight(.medium)).foregroundStyle(Color.rickAccent)
                }
            }
            .rickCard(.tile)
            .accessibilityElement(children: .contain)
        }
    }

    @ViewBuilder private var heading: some View {
        if let title = node.text, !title.isEmpty { Text(title).font(Font.rickCaption).foregroundStyle(Color.rickTextSecondary) }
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
        Text(text).font(Font.rickRow.weight(.semibold)).foregroundStyle(Color.rickAccent)
            .frame(width: size, height: size)
            .background(Circle().fill(Color.rickAccent.opacity(RickOpacity.tint)))
            .accessibilityHidden(true)
    }
}

private struct SourceRow: View {
    let number: Int
    let item: WidgetNode.Item
    @Environment(\.openURL) private var openURL

    var body: some View {
        let content = HStack(alignment: .top, spacing: RickSpacing.sm) {
            Text("\(number)").font(Font.rickFootnote.monospacedDigit()).foregroundStyle(Color.rickTextTertiary).frame(minWidth: 12, alignment: .trailing).padding(.top, RickSpacing.xxs)
            Badge(text: item.initial)
            VStack(alignment: .leading, spacing: RickSpacing.hair) {
                Text(item.title).font(Font.rickRow).foregroundStyle(Color.rickTextPrimary).lineLimit(3)
                if let line = item.host ?? item.detail { Text(line).font(Font.rickCaption).foregroundStyle(Color.rickTextSecondary).lineLimit(1).truncationMode(.middle) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if item.link != nil { Image(systemName: "arrow.up.right").font(Font.rickFootnote).foregroundStyle(Color.rickTextTertiary).padding(.top, RickSpacing.xxs).accessibilityHidden(true) }
        }
        .padding(.vertical, RickSpacing.xxs)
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
        let content = VStack(alignment: .leading, spacing: RickSpacing.sm) {
            HStack(alignment: .top, spacing: RickSpacing.md) {
                Image(systemName: item.symbol ?? "globe").font(.system(size: glyph * 0.5)).foregroundStyle(Color.rickAccent)
                    .frame(width: glyph, height: glyph).background(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous).fill(Color.rickAccent.opacity(RickOpacity.tint)))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                    Text(item.title).font(Font.rickRowEmphasis).foregroundStyle(Color.rickTextPrimary).lineLimit(3)
                    if let detail = item.detail { Text(detail).font(Font.rickRow).foregroundStyle(Color.rickTextSecondary).lineLimit(3) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if item.link != nil || item.host != nil {
                HStack(spacing: RickSpacing.sm) {
                    if let host = item.host { Text(host).font(Font.rickCaption).foregroundStyle(Color.rickTextSecondary).lineLimit(1).truncationMode(.middle) }
                    Spacer(minLength: RickSpacing.sm)
                    if item.link != nil { Label("Open", systemImage: "arrow.up.right").font(Font.rickCaption.weight(.semibold)).foregroundStyle(Color.rickAccent).fixedSize() }
                }
            }
        }
        .padding(RickSpacing.md)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous).fill(Color.rickSurface).strokeBorder(Color.rickStroke, lineWidth: RickSize.hairline))
        .contentShape(Rectangle())
        if let link = item.link {
            Button { openURL(link) } label: { content }.buttonStyle(.plain)
                .accessibilityLabel("\(item.title), \(item.host ?? "")").accessibilityHint("Opens the link")
        } else {
            content.accessibilityElement(children: .combine)
        }
    }
}
