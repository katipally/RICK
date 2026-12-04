import SwiftUI

/// How many things wait unseen, on a tab or a row. Nothing shows for zero, and a long count reads 99+.
struct RickBadge: View {
    let count: Int

    var body: some View {
        if count > 0 {
            Text(count > 99 ? "99+" : count.formatted())
                .font(.rickFootnote.monospacedDigit())
                .foregroundStyle(Color.rickOnSystemAccent)
                .padding(.horizontal, RickSpacing.xs)
                .padding(.vertical, RickSpacing.hair)
                .background(Capsule().fill(Color.rickAccent))
                .lineLimit(1).fixedSize()
                .accessibilityLabel(Text("\(count) unread"))
        }
    }
}

/// A result nobody has seen yet, as a dot beside a row's name.
struct RickUnreadDot: View {
    @ScaledMetric(relativeTo: .caption) private var side = 8

    var body: some View {
        Circle().fill(Color.rickAccent).frame(width: side, height: side)
            .alignmentGuide(.firstTextBaseline) { $0[.bottom] }
            .accessibilityLabel(Text("Unread result"))
    }
}
