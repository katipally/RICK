import SwiftUI

/// A small card in the closed pill. It reads the card from the chat each time it draws, so a tap that replaces the card, with its result or an Undo, shows here as it does in the chat.
/// A tap runs the same direct action; the pill's own copy for measuring keeps the card as it was and reads nothing live.
struct PillCard: View {
    let chat: ChatStore
    let id: String
    var sizing = false

    var body: some View {
        if let card = chat.card(id) {
            WidgetView(card: card, send: { chat.sendWidgetPress($0) })
                .environment(\.cardRunner, { await chat.runCard($0, $1) })
                .environment(\.cardSources, sizing ? nil : chat.core.cardSources)
                .environment(\.attachmentStore, chat.sessions.attachments)
                .padding(RickSpacing.md)
        }
    }
}
