import Observation
import SwiftUI

/// What the home screen needs from the transcript's collection view, which only `TranscriptScroll` can reach: whether the reader is far from the newest row, jumps, and the swipe to reply.
/// Kept apart from `ThreadModel` because none of it is the conversation, and a scroll offset changing must not rebuild the rows.
@MainActor @Observable
final class TranscriptHandle {
    /// The reader is more than half a screen above the newest row.
    private(set) var awayFromLatest = false
    /// When the reader went away, so the jump button can say how many replies came since.
    private(set) var awaySince = Date.distantFuture
    /// Goes up each time a swipe reaches the distance that replies, so the screen plays one haptic per crossing.
    private(set) var armed = 0

    @ObservationIgnored weak var bridge: TranscriptScroll.Bridge?

    func setAway(_ away: Bool) {
        guard away != awayFromLatest else { return }
        awayFromLatest = away
        awaySince = away ? .now : .distantFuture
    }

    func crossed() { armed += 1 }

    func jumpToLatest() { bridge?.jumpToLatest() }

    func landing(of id: String?) -> TranscriptScroll.Bridge.Landing? { bridge?.landing(of: id) }

    func conceal(_ id: String?, for flight: UUID) -> Bool { bridge?.conceal(id, for: flight) ?? false }

    func unconceal(_ flight: UUID) { bridge?.unconceal(flight) }

    /// Returns at the next display frame, or after about one frame when there is no transcript to follow.
    func nextFrame() async {
        if let bridge { await bridge.nextFrame() } else { try? await Task.sleep(for: .milliseconds(16)) }
    }

    /// Brings the reader to the person's message before the one at the top of the screen. Nothing happens with none loaded above.
    func jumpToPreviousTurn(in rows: [ChatRow]) {
        guard let bridge, let top = bridge.topVisibleID(), let index = rows.firstIndex(where: { $0.id == top }),
              let target = rows[..<index].last(where: { $0.kind == .user }) else { return }
        bridge.reveal(target.id, order: Self.drawnIDs(rows), centered: false)
    }

    /// Scrolls to a loaded message and lets it flash. Nothing happens when it is not loaded.
    func reveal(_ id: String, in rows: [ChatRow]) {
        bridge?.reveal(id, order: Self.drawnIDs(rows), centered: true)
    }

    /// Only rows the chat draws, since the bridge turns an id into an offset by its index in this list.
    private static func drawnIDs(_ rows: [ChatRow]) -> [String] { rows.compactMap { $0.drawsNothing ? nil : $0.id } }
}
