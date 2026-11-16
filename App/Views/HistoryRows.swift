import RStore
import SwiftUI

extension EnvironmentValues {
    /// Where stored images live, for thumbnails of past messages.
    @Entry var attachmentStore: AttachmentStore?
}

/// Past messages drawn with the same `MessageRow` as the live transcript, with a date divider where a conversation begins.
struct HistoryRows: View {
    let items: [HistoryFeed.Item]
    var showsDividers = true

    var body: some View {
        LazyVStack(alignment: .leading, spacing: RickSpacing.md) {
            ForEach(items) { item in
                VStack(alignment: .leading, spacing: RickSpacing.md) {
                    if showsDividers && item.startsSegment { SegmentDivider(date: item.segmentStartedAt) }
                    MessageRow(message: item.message)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .id(item.id)
            }
        }
        .scrollTargetLayout()
    }
}

struct SegmentDivider: View {
    let date: Date

    var body: some View {
        Text(date.formatted(date: .abbreviated, time: .shortened))
            .font(.rickFootnote)
            .monospacedDigit()
            .foregroundStyle(Color.rickTextTertiary)
            .frame(maxWidth: .infinity)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Remembers the scroll offset and the height of the rows above the viewport, so that when a page is inserted there
/// the rows on screen can be put back exactly where they were.
@MainActor final class PrependKeeper {
    private var offset: CGFloat = 0
    private var rowsHeight: CGFloat = 0
    private var restore: (offset: CGFloat, height: CGFloat, until: ContinuousClock.Instant)?

    func scrolled(to y: CGFloat) { offset = y }

    private var pending: Task<Void, Never>?

    /// Runs `load` once the offset has held still for a beat. While the lazy stack realizes the rows of a freshly opened chat the offset jumps several times a frame,
    /// and a page inserted into that churn is a second update on top of it, which SwiftUI reports as a layout feeding back into itself.
    func loadOlder(when wanted: Bool, _ load: @escaping () -> Void) {
        pending?.cancel()
        pending = wanted ? Task {
            try? await Task.sleep(for: .milliseconds(100))
            if !Task.isCancelled { load() }
        } : nil
    }

    /// Call in the same step that inserts rows above the viewport.
    func willInsertAbove() { restore = (offset, rowsHeight, .now + .milliseconds(600)) }

    /// Feed the height of the container holding those rows. Returns the offset to scroll to when the height changed because of an insert.
    /// Answers once per insert: the height of a lazy stack follows the rows it has realized, so a scroll that answers every change moves what is realized and never settles.
    func rowsResized(to height: CGFloat) -> CGFloat? {
        defer { rowsHeight = height }
        guard let restore, .now < restore.until, height != restore.height else { return nil }
        self.restore = nil
        return restore.offset + height - restore.height
    }
}

private struct TopDistance: Equatable {
    let offset: CGFloat
    let viewport: CGFloat
}

extension View {
    /// Requests the next page while the top is within two viewports, and feeds the keeper the live scroll offset.
    func pagesAbove(_ keeper: PrependKeeper, hasMore: Bool, load: @escaping () -> Void) -> some View {
        onScrollGeometryChange(for: TopDistance.self) { TopDistance(offset: $0.contentOffset.y, viewport: $0.containerSize.height) } action: { _, top in
            keeper.scrolled(to: top.offset)
            keeper.loadOlder(when: hasMore && top.offset < top.viewport * 2, load)
        }
    }
}
