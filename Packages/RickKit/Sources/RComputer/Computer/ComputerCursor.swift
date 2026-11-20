import CoreGraphics
import Foundation

/// The directions a scroll mark beside the cursor can point.
enum CursorCue {
    enum Direction: String, Sendable { case up, down, left, right }
}

/// What Rick marks at its cursor for one action. The real pointer is the arrow, so this is the halo and label beside it: for every action, an accessibility one included.
enum CursorAction: Sendable, Equatable {
    case click, typing, drag, hover, menu, window, value
    case scroll(CursorCue.Direction)
    /// A key or chord as a person reads it, such as "⌘L" (`KeyChipLabel`).
    case keys(String)
}

/// Rick's own cursor, the one drawn by the overlay. Points are screen points, top-left origin, the space `CGWindowList` bounds and event locations use.
protocol ComputerCursor: Sendable {
    /// Marks `action` at `point`: where the real pointer is for a gesture, the element for an accessibility act. Nil keeps the place it was last shown.
    func show(_ action: CursorAction, at point: CGPoint?) async
}

struct NoComputerCursor: ComputerCursor {
    func show(_ action: CursorAction, at point: CGPoint?) async {}
}

/// Drives `DesktopOverlay`. The overlay is main-actor, so this is too; callers reach it with `await`.
@MainActor
final class OverlayComputerCursor: ComputerCursor {
    private let overlay: DesktopOverlay

    init(_ overlay: DesktopOverlay) { self.overlay = overlay }

    func show(_ action: CursorAction, at point: CGPoint?) { overlay.show(action, at: point) }
}
