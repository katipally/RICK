import SwiftUI

extension View {
    /// Keeps a full page at the conversation's readable width and centered, so a list on an iPad does not stretch edge to edge. Narrower screens are unaffected.
    func readableColumn() -> some View {
        frame(maxWidth: ChatTheme.readableWidth).frame(maxWidth: .infinity)
    }
}
