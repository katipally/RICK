import RDesign
import SwiftChat
import SwiftUI

/// Geometry of the transcript that no token covers.
enum ChatTheme {
    /// The widest the conversation is drawn, in points, so bubbles on an iPad stay readable instead of sitting at opposite edges. The transcript still scrolls across the whole pane.
    static let readableWidth: CGFloat = 720
    /// What swift-chat leaves beside an incoming attachment, so a card drawn under a reply instead of in an attachment is as wide as the cards in the transcript.
    /// Measured: a cell's width minus its attachment's, the same at 402 and 440 points wide.
    static let incomingCardGap: CGFloat = 79
}

extension View {
    /// Dresses a swift-chat `Chat` in Rick's look and takes away its input bar, which the screen replaces with `RickComposer`.
    /// Bubbles keep swift-chat's own Messages shape: a tail on the last bubble of a run, runs closed up by sender. Incoming bubbles wear the opaque system gray Messages uses.
    func rickChat() -> some View { modifier(RickChatStyle()) }
}

private struct RickChatStyle: ViewModifier {
    /// Read here and handed over as a color: the transcript's cells are hosted by UIKit and may not inherit the tint the accent choice sets, and the send flight, drawn in SwiftUI, does.
    @AppStorage(AccentChoice.storageKey) private var accent = AccentChoice.blue

    func body(content: Content) -> some View {
        content
            .chatStyle(.messages)
            .chatBubbleStyle(accent.color ?? Color.rickAccent)
            .chatBubbleTextColor(Color.rickOnAccent)
            .chatIncomingBubbleStyle(Color(.systemGray5))
            .chatIncomingBubbleTextColor(Color.rickTextPrimary)
            .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
            .chatInputHidden(true)
    }
}
