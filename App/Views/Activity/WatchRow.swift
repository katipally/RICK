import RStore
import SwiftUI

/// One thing Rick watches: what it is, how often it looks and when it last did, what the last look found and what it cost. Pause and Resume sit on the row, Delete in its menu.
struct WatchRow: View {
    let item: AgendaItem
    let model: ActivityModel
    let onOpenChat: (String) -> Void
    let onRemove: () -> Void

    private var paused: Bool { item.status == .paused }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                Text(item.title).font(.rickRow).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                Text(ActivityModel.watchLine(item)).font(.rickCaption).foregroundStyle(Color.rickTextSecondary).fixedSize(horizontal: false, vertical: true)
                if let note = item.outcomeNote, !note.isEmpty { Text(note).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).lineLimit(2).fixedSize(horizontal: false, vertical: true) }
                if item.costUSD > 0 {
                    Text("Cost so far \(item.costUSD.formatted(.currency(code: "USD").precision(.fractionLength(2...4))))").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                }
            }
            Spacer(minLength: 0)
            if let outcome = item.outcome { Text(outcome.title).font(.rickFootnote).foregroundStyle(outcome.tone.color).lineLimit(1).fixedSize() }
            Button(paused ? "Resume" : "Pause") { Task { await model.setPaused(item, !paused) } }
                .controlSize(.small).accessibilityHint(paused ? "Rick starts checking it again" : "Rick stops checking it until you resume")
            Menu {
                if let chat = item.chatID { Button("Open chat", systemImage: "bubble.left") { onOpenChat(chat) } }
                Button("Delete", role: .destructive, action: onRemove)
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.button).menuIndicator(.hidden).buttonStyle(.rick(.ghost, size: .bare)).fixedSize().help("More actions").accessibilityLabel("Actions for \(item.title)")
        }
        .rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
        .accessibilityElement(children: .contain)
        .contextMenu {
            Button(paused ? "Resume" : "Pause") { Task { await model.setPaused(item, !paused) } }
            if let chat = item.chatID { Button("Open chat", systemImage: "bubble.left") { onOpenChat(chat) } }
            Button("Delete", role: .destructive, action: onRemove)
        }
    }
}
