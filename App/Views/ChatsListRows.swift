import RChat
import SwiftUI

/// The chat the panel is live on, pinned at the top of the list; a tap goes back to it.
struct CurrentChatRow: View {
    let title: String
    let messageCount: Int
    let open: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: RickSpacing.md) {
                Circle().fill(Color.rickAccent).frame(width: RickSize.dot, height: RickSize.dot).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                    Text(title).font(.rickBody.weight(.medium)).foregroundStyle(Color.rickTextPrimary).lineLimit(1)
                    Text("\(messageCount) messages").font(.rickFootnote).monospacedDigit().foregroundStyle(Color.rickTextTertiary)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.rickGlyph).foregroundStyle(Color.rickTextTertiary)
            }
            .padding(RickSpacing.md)
            .contentShape(RoundedRectangle(cornerRadius: RickRadius.card, style: .continuous))
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .background(
            RoundedRectangle(cornerRadius: RickRadius.card, style: .continuous)
                .fill(Color.rickAccent.opacity(isHovering ? RickOpacity.tint : RickOpacity.wash))
                .strokeBorder(Color.rickAccent.opacity(RickOpacity.edge), lineWidth: RickSize.hairline)
        )
        .onHover { hovering in withAnimation(RickMotion.micro) { isHovering = hovering } }
        .accessibilityLabel(Text("Current chat, \(title)"))
    }
}

/// One delegated task that needs the person or is running, in the chats list; a tap opens its detail.
struct TaskRow: View {
    let inbox: DelegateInbox
    let record: TaskRecord
    let open: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: open) {
            HStack(spacing: RickSpacing.md) {
                InboxIcon(inbox: inbox, record: record).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                    Text(record.goal).font(.rickBody.weight(.medium)).foregroundStyle(Color.rickTextPrimary).lineLimit(1)
                    Text(InboxText.statusLine(record, inbox: inbox)).font(.rickCaption).foregroundStyle(InboxIcon.statusColor(record, inbox: inbox)).lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.rickGlyph).foregroundStyle(Color.rickTextTertiary)
            }
            .padding(RickSpacing.md)
            .contentShape(RoundedRectangle(cornerRadius: RickRadius.card, style: .continuous))
        }
        .buttonStyle(.plain)
        .pointerStyle(.link)
        .background(
            RoundedRectangle(cornerRadius: RickRadius.card, style: .continuous)
                .fill(isHovering ? Color.rickSurfaceHover : Color.rickSurface)
                .strokeBorder(Color.rickStroke, lineWidth: RickSize.hairline)
        )
        .onHover { hovering in withAnimation(RickMotion.micro) { isHovering = hovering } }
        .accessibilityHint("Shows the plan, timeline and result")
    }
}

/// Starts a fresh conversation; the Chats tab's one ⌘N.
struct NewChatButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("New chat", systemImage: "square.and.pencil").lineLimit(1)
        }
        .buttonStyle(.rick(.secondary, size: .compact))
        .keyboardShortcut("n", modifiers: .command)
        .help("Start a new conversation (⌘N)")
    }
}
