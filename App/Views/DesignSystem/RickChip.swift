import SwiftUI

/// The one removable chip: its content and a remove x in a capsule, in the color its caller sets.
struct RickChip<Content: View>: View {
    let remove: Text
    let onRemove: @MainActor () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        HStack(spacing: RickSpacing.xxs) {
            content
            RickCloseButton(remove, action: onRemove)
        }
        .padding(.leading, RickSpacing.sm)
        .padding(.trailing, RickSpacing.hair)
        .padding(.vertical, RickSpacing.xxs)
        .background(Capsule().fill(Color.rickSurface))
    }
}
