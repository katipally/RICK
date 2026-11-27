import AppKit
import Foundation
import RCore
import RHome

/// Turns the cues of a reply into what the person sees: the agent cursor gliding to the spot and ink drawn on it. Each cue is placed by the most exact thing it names: a numbered control of the
/// glance, a label on screen, or a pixel that snaps to the control under it. A target that matches nothing is reported, never drawn on a guess.
@MainActor
public final class ShowTell {
    public enum Outcome: Sendable, Equatable {
        /// Ink and the cursor went to `frame`, in global points. `grounded` is false for a bare pixel that no control sits under, whose aim only the model's eye vouches for.
        case drawn(frame: CGRect, grounded: Bool)
        /// Nothing was drawn: the cue named no target, or the target matched nothing.
        case unresolved(ReplyCue.Target?)
    }

    /// Board ids of the ink this draws start with this, so clearing it leaves the panels and ink of the board tool alone.
    static let inkPrefix = "tell-"
    /// How far from a pixel a control still counts as what it points at, as a share of the display's shorter side.
    static let snapShare: CGFloat = 0.02
    private static let minimumSnap: CGFloat = 12
    /// Most zoom questions one reply may ask the model, one per cue.
    static let zoomLimit = 2
    private static var drawn = 0

    private var frame: GlanceFrame?
    private var controls: ControlsMap?
    private let find: (String) async -> CGRect?
    private let glide: (CGPoint) -> Void
    private let draw: ([BoardItem]) -> Void
    private let erase: () -> Void
    private let displays: () -> [CGRect]
    private let zoom: (ZoomRequest) async -> CGPoint?
    private let onBoard: (String) -> Bool
    private let walking: () -> Bool
    private var queue: Task<Void, Never>?
    private var zooming: [Task<Void, Never>] = []
    private var zoomsLeft = ShowTell.zoomLimit
    /// The label the person asked to be shown this reply, when the reply may still be pointed there by Rick itself, and whether that one try was spent.
    private var asked: String?
    private var askedTried = false
    /// Bumped whenever ink is wiped, so a zoom that finishes later does not draw into a screen the person or the model has cleared.
    private var wipes = 0

    public convenience init() {
        self.init(find: { try? await ScreenLocator.find($0).frame }, glide: { AgentPointer.shared.glide(to: $0) }, draw: { Board.shared.draw($0) },
                  erase: ShowTell.eraseInk, displays: ShowTell.screenFrames,
                  zoom: { await ZoomGrounding.live.locate($0) }, onBoard: { id in Board.shared.items.contains { $0.id == id } })
    }

    init(find: @escaping (String) async -> CGRect?, glide: @escaping (CGPoint) -> Void, draw: @escaping ([BoardItem]) -> Void, erase: @escaping () -> Void, displays: @escaping () -> [CGRect],
         zoom: @escaping (ZoomRequest) async -> CGPoint? = { _ in nil }, onBoard: @escaping (String) -> Bool = { _ in true }, walking: @escaping () -> Bool = { WalkthroughRunner.active != nil }) {
        self.find = find; self.glide = glide; self.draw = draw; self.erase = erase; self.displays = displays; self.zoom = zoom; self.onBoard = onBoard; self.walking = walking
    }

    /// Remembers the picture the model is looking at, and the controls read with it, for the cues that refer to them, and starts the new reply's zoom allowance.
    /// Nil when the turn has no picture: a label can still be found on screen, but nothing is read from a picture. The last reply's cues still waiting and zooms in flight are dropped, so none lands
    /// on the new picture; what is already drawn stays.
    public func arm(_ frame: GlanceFrame?, controls: ControlsMap?, asked: String? = nil) {
        (self.frame, self.controls) = (frame, controls)
        (self.asked, askedTried) = (asked, false)
        queue?.cancel(); queue = nil
        zooming.forEach { $0.cancel() }
        zooming.removeAll()
        wipes += 1
        zoomsLeft = Self.zoomLimit
    }

    /// Takes a cue of the reply being written. Cues are placed one after another in the order they came, however long one takes to find, and a mark that matched no control may be refined by a zoom.
    /// `sentence` is the part of the reply the cue follows, which says what the model was pointing at.
    public func receive(_ cue: ReplyCue, sentence: String? = nil) { receive(cue, sentence: sentence, fallback: nil) }

    /// Points at what the person asked to be shown when the reply drew nothing, once per reply: a locating question the model answered in words, or with a tag that matched nothing. Does nothing without an asked label.
    public func pointAtAsked() {
        guard let asked, !askedTried else { return }
        askedTried = true
        receive(ReplyCue(action: .point, target: .text(asked), note: String(asked.prefix(ReplyCue.noteLimit)), at: 0), sentence: nil, fallback: asked)
    }

    private func receive(_ cue: ReplyCue, sentence: String?, fallback: String?) {
        let before = queue
        queue = Task { [weak self] in
            await before?.value
            guard !Task.isCancelled, let self, !walking() else { return }
            guard cue.action != .clear else { wipes += 1; erase(); return }
            let placed = await place(cue)
            let name = fallback.map { "Locate fallback for \"\($0)\"" } ?? "Cue \(cue.action.rawValue) at byte \(cue.at)"
            switch placed.outcome {
            case .drawn(let frame, let grounded): RickLog.info("\(name) drawn at \(Int(frame.midX)),\(Int(frame.midY)), grounded \(grounded)")
            case .unresolved(let target):
                RickLog.info("\(name) not drawn, target \(target.map(String.init(describing:)) ?? "missing") matched nothing")
                if fallback == nil, cue.action != .clear { pointAtAsked() }
            }
            refine(placed, of: cue, sentence: sentence)
        }
    }

    /// Drops the cues still waiting and the zooms in flight, and ends the pointer's session. What is already drawn stays for whoever clears it.
    public func stop() {
        queue?.cancel(); queue = nil
        zooming.forEach { $0.cancel() }
        zooming = []
        wipes += 1
        AgentPointer.shared.end()
    }

    /// Places one cue. A `point` cue moves the cursor and marks the spot; an `ink` cue only marks it. A `clear` cue takes this class's ink off the screen, in `receive`.
    func place(_ cue: ReplyCue) async -> (outcome: Outcome, ink: String?) {
        guard let target = cue.target else { return (.unresolved(nil), nil) }
        let spot: (frame: CGRect, grounded: Bool, follow: ElementFollow?)
        switch await resolve(target) {
        case .success(let found): spot = found
        case .failure: return (.unresolved(target), nil)
        }
        let bare = spot.frame.isEmpty
        let id = Self.nextInkID()
        let kind: BoardItem.Kind = cue.mark.map { Self.kind(of: $0) } ?? (bare ? .arrow : .box)
        let anchor: BoardAnchor = bare ? .point(spot.frame.origin) : spot.follow.map(BoardAnchor.element) ?? .rect(spot.frame)
        draw([BoardItem(id: id, kind: kind, anchor: anchor, text: cue.note)])
        if cue.action == .point { glide(CGPoint(x: spot.frame.midX, y: spot.frame.midY)) }
        return (.drawn(frame: spot.frame, grounded: spot.grounded), id)
    }

    /// Takes this class's ink off the board, as a `clear` cue does. A walkthrough calls it so its own box is the only mark.
    public static func eraseInk() { Board.shared.clear(Board.shared.items.map(\.id).filter { $0.hasPrefix(inkPrefix) }) }

    private static func nextInkID() -> String {
        drawn += 1
        return "\(inkPrefix)\(drawn)"
    }

    /// Asks the zoom for a better spot when a cue was drawn on the model's say-so alone. One question per cue and `zoomLimit` per reply.
    /// It runs beside the cues that follow. A better spot replaces the first mark and the cursor moves there; no answer keeps the first mark as it was.
    private func refine(_ placed: (outcome: Outcome, ink: String?), of cue: ReplyCue, sentence: String?) {
        guard case .drawn(let frame, grounded: false) = placed.outcome, let ink = placed.ink, zoomsLeft > 0 else { return }
        zoomsLeft -= 1
        let (wiped, request) = (wipes, ZoomRequest(note: cue.note, sentence: sentence, guess: frame.origin))
        let task = Task { [weak self] in
            guard let found = await self?.zoom(request), !Task.isCancelled, let self, wipes == wiped, onBoard(ink) else { return }
            draw([BoardItem(id: ink, kind: cue.mark.map { Self.kind(of: $0) } ?? .arrow, anchor: .point(found), text: cue.note)])
            if cue.action == .point { glide(found) }
        }
        zooming.append(task)
    }

    private struct Miss: Error {}

    private func resolve(_ target: ReplyCue.Target) async -> Result<(frame: CGRect, grounded: Bool, follow: ElementFollow?), Miss> {
        switch target {
        case .control(let id):
            guard let control = controls?.control(id) else { return .failure(Miss()) }
            let live = await liveFrame(of: control)
            return .success((live.frame, true, live.follow))
        case .text(let label):
            guard let found = await find(label), !found.isEmpty else { return .failure(Miss()) }
            return .success((found, true, nil))
        case .pixel(let x, let y, let display):
            guard let point = screenPoint(x: x, y: y, display: display) else { return .failure(Miss()) }
            let screen = displays().first { $0.contains(point) } ?? frame?.region ?? .zero
            let radius = max(Self.minimumSnap, min(screen.width, screen.height) * Self.snapShare)
            guard let control = controls?.nearest(toPoint: point, radius: radius) else { return .success((CGRect(origin: point, size: .zero), false, nil)) }
            let live = await liveFrame(of: control)
            return .success((live.frame, true, live.follow))
        }
    }

    /// Where the control is now, else where the picture showed it. The follow is made only when the control answered just now: one the app cannot be asked about would be dropped a second later.
    private func liveFrame(of control: ControlsMap.Control) async -> (frame: CGRect, follow: ElementFollow?) {
        let read: @Sendable () async -> CGRect? = { await control.liveFrame().flatMap { $0.isEmpty ? nil : $0 } }
        guard let live = await read() else { return (control.frame, nil) }
        return (live, ElementFollow(frame: live, locate: read))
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
