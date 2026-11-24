import AppKit
import Foundation
import RCore

/// Turns the cues of a reply into what the person sees: the agent cursor gliding to the spot and ink drawn on it. Each cue is placed by the most exact thing it names: a numbered control of the
/// glance, a label on screen, or a pixel that snaps to the control under it. A target that matches nothing is reported, never drawn on a guess.
@MainActor
public final class ShowTell {
    public enum Outcome: Sendable, Equatable {
        /// Ink and the cursor went to `frame`, in global points. `grounded` is false for a bare pixel that no control sits under, whose aim only the model's eye vouches for.
        case drawn(frame: CGRect, grounded: Bool)
        case cleared
        /// Nothing was drawn. `guess` is where a pixel target fell, when it fell anywhere on screen.
        case unresolved(ReplyCue.Target?, guess: CGPoint?)
    }

    /// Board ids of the ink this draws start with this, so clearing it leaves the panels and ink of the board tool alone.
    static let inkPrefix = "tell-"
    /// How far from a pixel a control still counts as what it points at, as a share of the display's shorter side.
    static let snapShare: CGFloat = 0.02
    private static let minimumSnap: CGFloat = 12
    private static var drawn = 0

    private var frame: GlanceFrame?
    private var controls: ControlsMap?
    private let find: (String) async -> CGRect?
    private let glide: (CGPoint) -> Void
    private let draw: ([BoardItem]) -> Void
    private let erase: () -> Void
    private let displays: () -> [CGRect]

    public convenience init() {
        self.init(find: { try? await ScreenLocator.find($0).frame }, glide: { AgentPointer.shared.glide(to: $0) }, draw: { Board.shared.draw($0) },
                  erase: { Board.shared.clear(Board.shared.items.map(\.id).filter { $0.hasPrefix(ShowTell.inkPrefix) }) }, displays: ShowTell.screenFrames)
    }

    init(find: @escaping (String) async -> CGRect?, glide: @escaping (CGPoint) -> Void, draw: @escaping ([BoardItem]) -> Void, erase: @escaping () -> Void, displays: @escaping () -> [CGRect]) {
        self.find = find; self.glide = glide; self.draw = draw; self.erase = erase; self.displays = displays
    }

    /// Remembers the picture the model is looking at, and the controls read with it, for the cues that refer to them.
    public func arm(_ frame: GlanceFrame, controls: ControlsMap?) { (self.frame, self.controls) = (frame, controls) }

    /// Places one cue. A `point` cue moves the cursor and marks the spot; an `ink` cue only marks it; `clear` takes this class's ink off the screen.
    @discardableResult
    public func perform(_ cue: ReplyCue) async -> Outcome {
        guard cue.action != .clear else { erase(); return .cleared }
        guard let target = cue.target else { return .unresolved(nil, guess: nil) }
        let spot: (frame: CGRect, grounded: Bool)
        switch await resolve(target) {
        case .success(let found): spot = found
        case .failure(let miss): return .unresolved(target, guess: miss.guess)
        }
        Self.drawn += 1
        let bare = spot.frame.isEmpty
        let kind = cue.mark.map { Self.kind(of: $0) } ?? (bare ? .arrow : .box)
        draw([BoardItem(id: "\(Self.inkPrefix)\(Self.drawn)", kind: kind, anchor: bare ? .point(spot.frame.origin) : .rect(spot.frame), text: cue.note)])
        if cue.action == .point { glide(CGPoint(x: spot.frame.midX, y: spot.frame.midY)) }
        return .drawn(frame: spot.frame, grounded: spot.grounded)
    }

    private struct Miss: Error { var guess: CGPoint? }

    private func resolve(_ target: ReplyCue.Target) async -> Result<(frame: CGRect, grounded: Bool), Miss> {
        switch target {
        case .control(let id):
            guard let control = controls?.control(id) else { return .failure(Miss()) }
            return .success((await liveFrame(of: control), true))
        case .text(let label):
            guard let found = await find(label), !found.isEmpty else { return .failure(Miss()) }
            return .success((found, true))
        case .pixel(let x, let y, let display):
            guard let point = screenPoint(x: x, y: y, display: display) else { return .failure(Miss()) }
            let screen = displays().first { $0.contains(point) } ?? frame?.region ?? .zero
            let radius = max(Self.minimumSnap, min(screen.width, screen.height) * Self.snapShare)
            guard let control = controls?.nearest(toPoint: point, radius: radius) else { return .success((CGRect(origin: point, size: .zero), false)) }
            return .success((await liveFrame(of: control), true))
        }
    }

    /// Where the control is now, else where the picture showed it.
    private func liveFrame(of control: ControlsMap.Control) async -> CGRect {
        await control.liveFrame().flatMap { $0.isEmpty ? nil : $0 } ?? control.frame
    }

    /// The global point a pixel target names, or nil when it lies outside its picture or display. With a display it is a screen point on that display (from 1, primary first);
    /// without one it is a pixel of the armed glance picture.
    private func screenPoint(x: Double, y: Double, display: Int?) -> CGPoint? {
        if let display {
            let screens = displays()
            guard display >= 1, display <= screens.count else { return nil }
            let screen = screens[display - 1]
            return x <= screen.width && y <= screen.height ? CGPoint(x: screen.minX + x, y: screen.minY + y) : nil
        }
        guard let frame, x <= frame.pixelSize.width, y <= frame.pixelSize.height, frame.region.width > 0, frame.region.height > 0 else { return nil }
        return frame.point(atPixel: x, y)
    }

    private static func kind(of mark: ReplyCue.Mark) -> BoardItem.Kind {
        switch mark {
        case .box: .box
        case .arrow: .arrow
        case .circle: .circle
        case .underline: .line
        }
    }

    /// Every display's frame in global Quartz points, primary first, the order the board numbers displays in.
    static func screenFrames() -> [CGRect] {
        let screens = NSScreen.screens
        guard let height = screens.first?.frame.height else { return [] }
        return screens.map { CGRect(x: $0.frame.minX, y: height - $0.frame.maxY, width: $0.frame.width, height: $0.frame.height) }
    }
}
