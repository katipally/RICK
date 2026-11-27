import RCore
import SwiftUI

/// Steps down a rail: each node shows its status by shape as well as color, and the title and detail always show.
struct TimelinePart: View {
    let node: WidgetNode

    var body: some View {
        let items = node.items ?? []
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            if let title = node.text, !title.isEmpty { Text(title).font(Font.rickRowEmphasis).foregroundStyle(Color.rickTextPrimary) }
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    Row(item: item, last: index == items.count - 1, linked: item.status == .complete)
                }
            }
        }
        .rickCard(.tile)
    }

    private struct Row: View {
        let item: WidgetNode.Item, last: Bool, linked: Bool
        private let markerSize: CGFloat = 20

        var body: some View {
            HStack(alignment: .top, spacing: RickSpacing.md) {
                Marker(status: item.status).frame(width: markerSize, height: markerSize)
                VStack(alignment: .leading, spacing: RickSpacing.xxs / 2) {
                    HStack(alignment: .firstTextBaseline, spacing: RickSpacing.xxs) {
                        if let symbol = item.symbol { Image(systemName: symbol).font(Font.rickRow).foregroundStyle(Color.rickTextSecondary) }
                        Text(item.title).font(Font.rickRowEmphasis).foregroundStyle(item.status == .pending ? Color.rickTextSecondary : Color.rickTextPrimary)
                    }
                    if let detail = item.detail, !detail.isEmpty { Text(detail).font(Font.rickCaption).foregroundStyle(Color.rickTextSecondary) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 1)
                .padding(.bottom, last ? 0 : RickSpacing.lg)
            }
            .background(alignment: .topLeading) {
                if !last {
                    Capsule().fill(linked ? WidgetNode.Tone.success.color.opacity(RickOpacity.outline) : Color.rickStroke).frame(width: RickSize.rule)
                        .padding(.top, markerSize + RickSpacing.hair).padding(.leading, markerSize / 2 - 1)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityValue(item.status?.rawValue ?? "")
        }
    }

    private struct Marker: View {
        let status: WidgetNode.Status?

        var body: some View {
            switch status {
            case .complete: filled("checkmark", .success)
            case .failed: filled("xmark", .error)
            case .current:
                Circle().fill(WidgetNode.Tone.accent.color.opacity(RickOpacity.tint))
                    .overlay { Circle().fill(WidgetNode.Tone.accent.color).padding(5) }
            case .pending: Circle().strokeBorder(Color.rickTextTertiary, lineWidth: 1.5).padding(2)
            case nil: Circle().fill(Color.rickTextTertiary).padding(6)
            }
        }

        private func filled(_ symbol: String, _ tone: WidgetNode.Tone) -> some View {
            Circle().fill(tone.color).padding(1).overlay { Image(systemName: symbol).font(Font.rickGlyph.weight(.heavy)).foregroundStyle(Color.rickOnAccent) }
        }
    }
}
