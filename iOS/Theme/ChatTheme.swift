import RDesign
import SwiftChat
import SwiftUI

/// Geometry of the transcript that no token covers.
enum ChatTheme {
    /// The widest the conversation is drawn, in points, so bubbles on an iPad stay readable instead of sitting at opposite edges. The transcript still scrolls across the whole pane.
    static let readableWidth: CGFloat = 720
}

extension View {
    /// Dresses a swift-chat `Chat` in Rick's look and takes away its input bar, which the screen replaces with `RickComposer`.
    /// A custom bubble shape has no tail, so a card, which swift-chat wraps in a bubble, never grows one. The radius is the card's own, so a card fills its bubble and no corner of the bubble peeks out around it.
    func rickChat() -> some View {
        chatStyle(.messages)
            .chatBubbleStyle(Color.rickAccent)
            .chatBubbleTextColor(Color.rickOnAccent)
            .chatIncomingBubbleStyle(Color.rickSurfaceActive)
            .chatIncomingBubbleTextColor(Color.rickTextPrimary)
            .chatBubbleShape(RoundedRectangle(cornerRadius: RickRadius.panel, style: .continuous))
            .scrollEdgeEffectStyle(.soft, for: [.top, .bottom])
            .chatInputHidden(true)
    }
}
