import RChat
import RDesign
import SwiftUI

/// Messages sent while Rick works, waiting above the field for the reply to take them in. Tap one to edit it; the cross takes it back.
/// Three show and the rest are counted, so a long queue never pushes the transcript away.
struct QueuedChips: View {
    let items: [SteerQueue.Item]
    let edit: (SteerQueue.Item) -> Void
    let remove: (SteerQueue.Item) -> Void

    private static let shown = 3

    var body: some View {
        VStack(alignment: .trailing, spacing: RickSpacing.xs) {
            ForEach(items.prefix(Self.shown)) { item in
                HStack(spacing: 0) {
                    Button { edit(item) } label: {
                        HStack(spacing: RickSpacing.xs) {
                            Image(systemName: "clock").font(.rickFootnote).accessibilityHidden(true)
                            Text(verbatim: item.text).font(.rickFootnote).lineLimit(1)
                        }
                        .foregroundStyle(Color.rickTextSecondary)
                        .padding(.leading, RickSpacing.md)
                        .frame(minHeight: RickSize.hitTarget)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Queued: \(item.text)"))
                    .accessibilityHint(Text("Edits it"))
                    Button { remove(item) } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.rickRowEmphasis)
                            .foregroundStyle(Color.rickTextTertiary)
                            .frame(minWidth: RickSize.hitTarget, minHeight: RickSize.hitTarget)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("Remove queued message"))
                }
                .background(Color.rickSurface, in: Capsule())
                .transition(.opacity)
            }
            if items.count > Self.shown {
                Text("+\(items.count - Self.shown) more waiting").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .accessibilityElement(children: .contain)
    }
}

