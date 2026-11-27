import RDesign
import SwiftChat
import SwiftUI

/// Geometry of the transcript that no token covers.
enum ChatTheme {
    /// The widest the conversation is drawn, in points, so bubbles on an iPad stay readable instead of sitting at opposite edges. The transcript still scrolls across the whole pane.
    static let readableWidth: CGFloat = 720
}

extension View {
    /// Dresses a swift-chat `Chat` in Rick's look and gives it the input bar the app wants, so the screen supplies only data and handlers.
    /// Suggestion chips stay off: nothing here calls `chatInputSuggestions`.
    func rickChat() -> some View {
        chatStyle(.messages)
            .chatBubbleStyle(Color.rickAccent)
            .chatBubbleTextColor(Color.rickOnAccent)
            .chatIncomingBubbleStyle(Color.rickSurfaceActive)
            .chatIncomingBubbleTextColor(Color.rickTextPrimary)
            .chatInputPlaceholder(String(localized: "Message Rick"))
            .chatInputCapabilities([.camera, .photoLibrary, .files])
            .chatInputControlTint(Color.rickAccent)
    }
}
