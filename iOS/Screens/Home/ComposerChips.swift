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

/// Above the field while Rick has a page open: it opens the sheet where the person can watch it, or take over when Rick has asked them to.
struct BrowsingChip: View {
    let needsYou: Bool
    let open: () -> Void

    var body: some View {
        let tint = needsYou ? Color.rickWarning : Color.rickTextSecondary
        Button(action: open) {
            HStack(spacing: RickSpacing.xs) {
                Image(systemName: needsYou ? "hand.raised.fill" : "safari").accessibilityHidden(true)
                Text(needsYou ? "Rick needs you" : "Rick is browsing on iPhone")
                Image(systemName: "chevron.right").font(.rickCaption).accessibilityHidden(true)
            }
            .font(.rickCaptionMedium)
            .foregroundStyle(tint)
            .padding(.horizontal, RickSpacing.md)
            .frame(minHeight: RickSize.hitTarget)
            .background(needsYou ? Color.rickWarning.opacity(RickOpacity.wash) : Color.rickSurface, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityHint(Text("Shows the page"))
    }
}

/// Above the field while a message is being edited: sending it replaces that message and everything after it. The cross drops the edit.
struct EditingChip: View {
    let cancel: () -> Void

    var body: some View {
        HStack(spacing: RickSpacing.xs) {
            Image(systemName: "pencil").font(.rickFootnote).accessibilityHidden(true)
            Text("Editing a message. Sending it replaces what followed.")
                .font(.rickFootnote)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button(action: cancel) {
                Image(systemName: "xmark.circle.fill")
                    .font(.rickRowEmphasis)
                    .foregroundStyle(Color.rickTextTertiary)
                    .frame(minWidth: RickSize.hitTarget, minHeight: RickSize.hitTarget)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(Text("Stop editing"))
        }
        .foregroundStyle(Color.rickTextSecondary)
        .padding(.leading, RickSpacing.md)
        .background(Color.rickSurface, in: Capsule())
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The short replies Rick suggested, under its newest message. A tap sends one as the person's message.
struct QuickReplyChips: View {
    let replies: [String]
    let send: (String) -> Void

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: RickSpacing.sm) {
                ForEach(replies, id: \.self) { reply in
                    Button { send(reply) } label: {
                        Text(verbatim: reply)
                            .font(.rickCaptionMedium)
                            .foregroundStyle(Color.rickAccent)
                            .lineLimit(1)
                            .padding(.horizontal, RickSpacing.lg)
                            .frame(minHeight: RickSize.hitTarget)
                            .background(Color.rickSurface, in: Capsule())
                            .contentShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .scrollIndicators(.hidden)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Suggested replies"))
    }
}
