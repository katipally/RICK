import AppKit
import SwiftUI

private extension NSScreen {
    var boardDisplayID: CGDirectDisplayID {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }
}

/// A transparent panel above every app, including the fullscreen Spaces of other apps and across all Spaces. It never takes focus.
/// The drawing layer ignores the mouse entirely; a chip or the clear pill takes clicks only inside its own small frame.
private final class BoardPanel: NSPanel {
    init(interactive: Bool) {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isFloatingPanel = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        hidesOnDeactivate = false
        worksWhenModal = true
        animationBehavior = .none
        isReleasedWhenClosed = false
        ignoresMouseEvents = !interactive
        sharingType = .none
        // .statusBar sits below the fullscreen content of other apps.
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .canJoinAllApplications, .fullScreenAuxiliary, .stationary, .ignoresCycle]
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

/// The panel never becomes key, so a click must act on the first press instead of being spent on activation.
private final class BoardHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
private func hosting<Content: View>(_ root: Content) -> BoardHostingView<Content> {
    let host = BoardHostingView(rootView: root)
    // The board sizes its own panels; the default would also drive each window's min and max size from the content.
    host.sizingOptions = []
    return host
}

/// Ink in global Quartz points; the drawing layer subtracts its display's origin.
struct BoardShape: Identifiable, Equatable {
    enum Form: Equatable {
        case arrow(tail: CGPoint, tip: CGPoint)
        case box(CGRect)
        case circle(CGRect)
        case line(CGPoint, CGPoint)
        case freehand([CGPoint])
        /// Text only, beside this rect.
        case label(CGRect)
    }
    let id: String
    let form: Form
    let color: BoardColor
    let text: String?
}

@MainActor @Observable
final class BoardCanvasModel {
    /// Top-left and size of this layer's display, in global Quartz points.
    var origin = CGPoint.zero
    var size = CGSize.zero
    /// The part of this display that is not menu bar or Dock, in global Quartz points; empty until the board lays it out.
    var visible = CGRect.zero
    var shapes: [BoardShape] = []
    /// What each shape's text measured, by shape id, so text can be placed clear of the text beside it.
    var textSizes: [String: CGSize] = [:]
}

/// How much ink the board holds, observable so a button can show only while there is some.
@MainActor @Observable
public final class BoardInk {
    public fileprivate(set) var count = 0
}

/// The elements the board's ink follows, and when each last moved and was last seen. A value type with the clock passed in, so the rules need no screen.
struct FollowTracker {
    static let limit = 8
    static let fast = Duration.milliseconds(100), slow = Duration.milliseconds(250)
    /// How long nothing moves before polling backs off to `slow`, and how long an element may go unread before it and its ink are dropped.
    static let settle = Duration.seconds(2), grace = Duration.seconds(1)
    /// Smaller moves, in points, are ignored so a jittery read does not redraw the board.
    static let moveThreshold: CGFloat = 1

    struct Entry: Sendable {
        let id: String
        let follow: ElementFollow
        var frame: CGRect
        var lastMoved: ContinuousClock.Instant
        var lastSeen: ContinuousClock.Instant
    }

    /// What one read of an element found. `token` is the follow it was asked of, so an answer for ink that was since replaced is ignored.
    struct Sighting: Sendable {
        let id: String
        let token: UUID
        let rect: CGRect?
    }

    /// Oldest first, at most `limit`, so every scan is constant.
    private(set) var entries: [Entry] = []

    var isEmpty: Bool { entries.isEmpty }

    /// The ink `id` follows `follow` from now on. A ninth follower drops the oldest, whose ink stays where it is.
    mutating func add(_ follow: ElementFollow, for id: String, at now: ContinuousClock.Instant) {
        entries.removeAll { $0.id == id }
        entries.append(Entry(id: id, follow: follow, frame: follow.frame, lastMoved: now, lastSeen: now))
        if entries.count > Self.limit { entries.removeFirst() }
    }

    mutating func remove(_ ids: Set<String>) { entries.removeAll { ids.contains($0.id) } }
    mutating func removeAll() { entries = [] }

    /// How long to wait before the next read: `slow` once every element has been still for `settle`, else `fast`. O(limit).
    func interval(at now: ContinuousClock.Instant) -> Duration {
        entries.allSatisfy { now - $0.lastMoved >= Self.settle } ? Self.slow : Self.fast
    }

    /// Takes the reads of one tick. Returns the elements that moved more than `moveThreshold` and the ids that went unread for `grace`, which are no longer followed. O(limit x sightings), both at most `limit`.
    mutating func apply(_ sightings: [Sighting], at now: ContinuousClock.Instant) -> (moved: [(id: String, frame: CGRect)], gone: [String]) {
        var moved: [(id: String, frame: CGRect)] = []
        var gone: Set<String> = []
        for sighting in sightings {
            guard let index = entries.firstIndex(where: { $0.id == sighting.id && $0.follow.id == sighting.token }) else { continue }
            if let rect = sighting.rect.flatMap({ BoardGeometry.isFinite($0) ? $0.standardized : nil }) {
                entries[index].lastSeen = now
                let was = entries[index].frame
                if [rect.minX - was.minX, rect.minY - was.minY, rect.width - was.width, rect.height - was.height].contains(where: { abs($0) > Self.moveThreshold }) {
                    entries[index].frame = rect
                    entries[index].lastMoved = now
                    moved.append((sighting.id, rect))
                }
            } else if now - entries[index].lastSeen >= Self.grace {
                gone.insert(sighting.id)
            }
        }
        remove(gone)
        return (moved, Array(gone))
    }
}

/// Floating annotations over the screen: ink (arrows, boxes, circles, lines, freehand strokes and labels) drawn straight on the display, and
/// cards for text panels and images. The person keeps working in the apps underneath; only a card's buttons and each display's Clear pill
/// take clicks. Items stay until the person closes them, clears the ink, or `clear` removes them.
///
/// Ink drawn on an `.element` anchor follows that element while it lives: the board reads it every 100 ms (250 ms once nothing has moved for 2 s)
/// and moves the ink with it, and drops the ink when the element stays unreadable, or off every display, for 1 s. At most 8 follow at once.
///
/// All coordinates are global Quartz points (origin at the top-left of the primary display, y down), the space the accessibility
/// API reports. An item whose display has been unplugged moves to the primary display.
@MainActor
public final class Board {
    public static let shared = Board()
    public let ink = BoardInk()

    private struct Display {
        let id: CGDirectDisplayID
        /// Both in global Quartz points.
        let frame: CGRect
        let visible: CGRect
    }

    private struct Layer {
        let panel: BoardPanel
        let model: BoardCanvasModel
    }

    /// What a chip's view was built from; the view is rebuilt only when this changes.
    private struct ChipLook: Equatable {
        let item: BoardItem
        let maxSize: CGSize
        let canInsert: Bool
    }

    private final class Pill {
        let panel: BoardPanel
        let host: BoardHostingView<BoardClearPill>
        /// What the pill takes if its content never reports a size.
        let fallback: CGSize
        var size = CGSize.zero
        var area = CGRect.zero
        /// The ink on this pill's display, which a click removes.
        var ink: [String] = []
        init(panel: BoardPanel, host: BoardHostingView<BoardClearPill>, fallback: CGSize) { self.panel = panel; self.host = host; self.fallback = fallback }
    }

    private final class Chip {
        let panel: BoardPanel
        let host: BoardHostingView<BoardChipView>
        var look: ChipLook
        var size = CGSize.zero
        /// What the chip sits beside, and the area it must stay inside, in global Quartz points.
        var bounds = CGRect.zero
        var area = CGRect.zero
        init(panel: BoardPanel, host: BoardHostingView<BoardChipView>, look: ChipLook) { self.panel = panel; self.host = host; self.look = look }
    }

    private struct Placement {
        let bounds: CGRect
        let home: Int
        let shape: BoardShape.Form?
        /// Displays whose layer draws the ink. Ink across two displays is drawn on both.
        let displays: [Int]
    }

    private var store: [String: BoardItem] = [:]
    private var order: [String] = []
    private var focus: [String: BoardFocus] = [:]
    private var layers: [CGDirectDisplayID: Layer] = [:]
    private var chips: [String: Chip] = [:]
    private var pills: [CGDirectDisplayID: Pill] = [:]
    private var inkDisplays: [String: [CGDirectDisplayID]] = [:]
    private var screenWatcher: NSObjectProtocol?
    private var generation = 0
    private var following = FollowTracker()
    private var pollTask: Task<Void, Never>?

    /// Most items the board holds, and most one draw takes, so a runaway call cannot open an unbounded number of windows.
    private static let drawLimit = 64

    private let drawsWindows: Bool

    /// With `windows` false the board holds and follows items but opens no panel and knows no display, so tests never create windows.
    init(windows: Bool = true) { drawsWindows = windows }

    /// What is on the board now, oldest first. Anchors that were `.focusedElement`, `.cursor` or `.element` show the rect they resolved to.
    public var items: [BoardItem] { order.compactMap { store[$0] } }

    /// The ids from `ids` that are on screen now: still on the board, and either ink whose display layer is up or a card that has been revealed.
    public func shown(_ ids: [String]) -> [String] {
        guard !layers.isEmpty else { return [] }
        return ids.filter { id in
            guard let item = store[id] else { return false }
            guard item.kind.isInk else { return (chips[id]?.panel.alphaValue ?? 1) == 1 }
            return inkDisplays[id]?.contains { layers[$0].map { $0.panel.isVisible && $0.panel.alphaValue == 1 } ?? false } ?? false
        }
    }

    public struct Placed: Sendable {
        /// In global Quartz points: a card's own frame once it has one, else the area the item covers.
        public let frame: CGRect
        /// Counted from 1; the primary display is 1.
        public let display: Int
    }

    /// Where each of `ids` that is on the board sits now. O(ids x displays).
    public func placed(_ ids: [String]) -> [String: Placed] {
        let (list, height) = displays()
        guard !list.isEmpty else { return [:] }
        return Dictionary(ids.compactMap { id -> (String, Placed)? in
            guard let item = store[id] else { return nil }
            let placement = placement(of: item, in: list)
            let card = chips[id].flatMap { $0.size == .zero ? nil : cocoa($0.panel.frame, primaryHeight: height) }
            return (id, Placed(frame: card ?? placement.bounds, display: placement.home + 1))
        }, uniquingKeysWith: { first, _ in first })
    }

    /// Adds items, or replaces the ones that share an id. Returns the ids in order, with ids assigned to items that had none.
    /// `.focusedElement` and `.cursor` anchors, and a panel's `.focusedElement` target, are read once here, not on later redraws. An `.element` anchor is followed;
    /// an `.element` in `to` is placed once. Drawing an id again ends what it followed.
    @discardableResult
    public func draw(_ incoming: [BoardItem]) -> [String] {
        var captured: BoardFocus??
        func currentFocus() -> BoardFocus? {
            if captured == nil { captured = .some(BoardFocus.capture()) }
            return captured.flatMap { $0 }
        }
        var ids: [String] = []
        generation += 1
        for var item in incoming.prefix(Self.drawLimit) {
            item.generation = generation
            if item.id.isEmpty { item.id = "board-" + UUID().uuidString.prefix(8).lowercased() }
            let wanted = item.anchor
            item.anchor = resolve(wanted, for: item.kind, currentFocus: currentFocus)
            item.to = item.to.map { resolve($0, for: item.kind, currentFocus: currentFocus) }
            following.remove([item.id])
            if case .element(let follow) = wanted, BoardGeometry.isFinite(follow.frame) { following.add(follow, for: item.id, at: ContinuousClock.now) }
            focus[item.id] = nil
            if item.kind == .panel, item.target == .focusedElement {
                if let held = currentFocus() { focus[item.id] = held } else { item.target = BoardTarget.none }
            }
            if store.updateValue(item, forKey: item.id) == nil { order.append(item.id) }
            ids.append(item.id)
        }
        if order.count > Self.drawLimit {
            let drawn = Set(ids)
            let evicted = Set(order.lazy.filter { !drawn.contains($0) }.prefix(order.count - Self.drawLimit))
            for id in evicted { store[id] = nil; focus[id] = nil }
            following.remove(evicted)
            order.removeAll { evicted.contains($0) }
        }
        refresh()
        return ids
    }

    /// Removes the items with these ids, or every item when `ids` is nil.
    public func clear(_ ids: [String]? = nil) {
        if let ids {
            let gone = Set(ids)
            for id in gone { store[id] = nil; focus[id] = nil }
            following.remove(gone)
            order.removeAll { gone.contains($0) }
        } else {
            store = [:]; focus = [:]; order = []
            following.removeAll()
        }
        refresh()
    }

    /// Removes all ink on every display and leaves the cards, which the Clear pill does one display at a time.
    public func clearInk() { clear(order.filter { store[$0]?.kind.isInk == true }) }

    /// Keeps `ink.count` true. When the last piece goes the agent cursor goes with it, whichever way the ink was cleared. O(items).
    private func countInk() {
        let count = order.reduce(0) { store[$1]?.kind.isInk == true ? $0 + 1 : $0 }
        guard count != ink.count else { return }
        ink.count = count
        if count == 0 { AgentPointer.shared.end() }
    }

    // MARK: Followers

    var isFollowing: Bool { pollTask != nil }

    /// Runs exactly while an element is followed, and every route that removes ink goes through `refresh`, which ends it.
    private func syncPolling() {
        guard !following.isEmpty else { pollTask?.cancel(); pollTask = nil; return }
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let interval = self?.following.interval(at: ContinuousClock.now) else { return }
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let probes = self?.following.entries.map({ ($0.id, $0.follow) }) else { return }
                let sightings = await Self.read(probes)
                guard !Task.isCancelled else { return }
                self?.apply(sightings)
            }
        }
    }

    /// One tick: every follower's `locate` at once, off the main actor, so a slow app delays the tick by its own bound and not by the sum. O(followers), at most 8.
    nonisolated private static func read(_ probes: [(String, ElementFollow)]) async -> [FollowTracker.Sighting] {
        await withTaskGroup(of: FollowTracker.Sighting.self) { group in
            for (id, follow) in probes { group.addTask { FollowTracker.Sighting(id: id, token: follow.id, rect: await follow.locate()) } }
            return await group.reduce(into: []) { $0.append($1) }
        }
    }

    /// Reads that arrive after their ink was cleared or redrawn find no matching follower, so nothing is brought back.
    /// An element read at a spot no display shows counts as unread, so the grace drops its ink instead of the layout clamping it onto the primary display.
    private func apply(_ sightings: [FollowTracker.Sighting]) {
        let frames = displays().list.map(\.frame)
        let seen = sightings.map { sighting in
            guard !frames.isEmpty, let rect = sighting.rect?.standardized, !frames.contains(where: { $0.intersects(rect.insetBy(dx: -1, dy: -1)) }) else { return sighting }
            return FollowTracker.Sighting(id: sighting.id, token: sighting.token, rect: nil)
        }
        let (moved, gone) = following.apply(seen, at: ContinuousClock.now)
        for (id, frame) in moved { store[id]?.anchor = .rect(frame) }
        if !gone.isEmpty { clear(gone) } else if !moved.isEmpty { refresh() }
    }

    // MARK: Anchors

    /// A box or circle with nothing to surround takes a size that follows its display; everything else keeps the cursor's small reach.
    private func resolve(_ anchor: BoardAnchor, for kind: BoardItem.Kind, currentFocus: () -> BoardFocus?) -> BoardAnchor {
        let shaped = kind == .box || kind == .circle
        switch anchor {
        case .focusedElement:
            if let frame = currentFocus()?.frame, BoardGeometry.isFinite(frame) { return .rect(frame) }
            return resolve(.cursor, for: kind, currentFocus: currentFocus)
        case .cursor:
            guard let height = NSScreen.screens.first?.frame.height else { return .point(.zero) }
            let mouse = OverlayGeometry.cocoaPoint(NSEvent.mouseLocation, primaryHeight: height)
            return square(at: mouse, side: shaped ? BoardGeometry.shapeSide(on: displayFrame(holding: mouse).size) : 2 * BoardGeometry.cursorReach)
        case .screen:
            guard let height = NSScreen.screens.first?.frame.height else { return .point(.zero) }
            let frame = displayFrame(holding: OverlayGeometry.cocoaPoint(NSEvent.mouseLocation, primaryHeight: height))
            return square(at: CGPoint(x: frame.midX, y: frame.midY), side: BoardGeometry.shapeSide(on: frame.size))
        case .point(let point) where shaped:
            return square(at: point, side: BoardGeometry.shapeSide(on: displayFrame(holding: point).size))
        case .element(let follow):
            return BoardGeometry.isFinite(follow.frame) ? .rect(follow.frame) : resolve(.cursor, for: kind, currentFocus: currentFocus)
        case .rect, .point:
            return anchor
        }
    }

    private func square(at center: CGPoint, side: CGFloat) -> BoardAnchor {
        .rect(CGRect(x: center.x - side / 2, y: center.y - side / 2, width: side, height: side))
    }

    private func displayFrame(holding point: CGPoint) -> CGRect {
        let list = displays().list
        return (list.first { $0.frame.contains(point) } ?? list.first)?.frame ?? .zero
    }

    // MARK: Layout

    private func displays() -> (list: [Display], primaryHeight: CGFloat) {
        let screens = NSScreen.screens
        guard drawsWindows, let height = screens.first?.frame.height else { return ([], 0) }
        func quartz(_ rect: CGRect) -> CGRect {
            CGRect(origin: OverlayGeometry.cocoaPoint(CGPoint(x: rect.minX, y: rect.maxY), primaryHeight: height), size: rect.size)
        }
        return (screens.map { Display(id: $0.boardDisplayID, frame: quartz($0.frame), visible: quartz($0.visibleFrame)) }, height)
    }

    private func placement(of item: BoardItem, in displays: [Display]) -> Placement {
        var from = item.kind == .freehand ? BoardGeometry.bounds(of: item.points) : BoardGeometry.frame(of: item.anchor)
        var to = item.to.map(BoardGeometry.frame(of:))
        var points = item.points
        let center = CGPoint(x: from.midX, y: from.midY)
        var home = displays.firstIndex { $0.frame.contains(center) }
        let moved = home == nil
        if moved {
            home = 0
            let target = OverlayGeometry.clamped(center, to: [displays[0].frame])
            let dx = target.x - center.x, dy = target.y - center.y
            from = from.offsetBy(dx: dx, dy: dy)
            to = to?.offsetBy(dx: dx, dy: dy)
            points = points.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
        }
        let index = home ?? 0
        var bounds = from
        var form: BoardShape.Form?
        switch item.kind {
        case .arrow:
            let (tail, tip) = BoardGeometry.arrow(from: from, to: to, on: displays[index].frame)
            bounds = from.union(BoardGeometry.bounds(of: [tail, tip]))
            form = .arrow(tail: tail, tip: tip)
        case .box:
            bounds = BoardGeometry.minimumBox(from)
            form = .box(bounds)
        case .circle:
            bounds = BoardGeometry.circle(around: from)
            form = .circle(bounds)
        case .line:
            let (start, end) = BoardGeometry.line(from: from, to: to)
            bounds = BoardGeometry.bounds(of: [start, end])
            form = .line(start, end)
        case .freehand:
            form = .freehand(points)
        case .label:
            form = .label(from)
        case .panel, .image:
            break
        }
        let drawn = moved ? [index] : displays.indices.filter { displays[$0].frame.intersects(bounds.insetBy(dx: -1, dy: -1)) }
        return Placement(bounds: bounds, home: index, shape: form, displays: drawn.isEmpty ? [index] : drawn)
    }

    private func refresh() {
        countInk()
        syncPolling()
        guard !order.isEmpty else { teardown(); return }
        let (list, height) = displays()
        guard !list.isEmpty else { return }
        installWatcher()
        let created = syncLayers(to: list, primaryHeight: height)

        var placements: [String: Placement] = [:]
        for id in order { if let item = store[id] { placements[id] = placement(of: item, in: list) } }

        inkDisplays = [:]
        for (index, display) in list.enumerated() {
            guard let layer = layers[display.id] else { continue }
            if layer.model.origin != display.frame.origin { layer.model.origin = display.frame.origin }
            if layer.model.size != display.frame.size { layer.model.size = display.frame.size }
            let shapes = order.compactMap { id -> BoardShape? in
                guard let item = store[id], let placed = placements[id], let form = placed.shape, placed.displays.contains(index) else { return nil }
                inkDisplays[id, default: []].append(display.id)
                return BoardShape(id: id, form: form, color: item.color, text: item.text)
            }
            if layer.model.visible != display.visible { layer.model.visible = display.visible }
            if shapes != layer.model.shapes {
                layer.model.shapes = shapes
                layer.model.textSizes = layer.model.textSizes.filter { size in shapes.contains { $0.id == size.key } }
            }
            if shapes.isEmpty { closePill(display.id) } else { showPill(on: display, ink: shapes.map(\.id), primaryHeight: height) }
        }

        for id in chips.keys where store[id]?.kind.isInk != false { closeChip(id) }
        for id in order {
            guard let item = store[id], !item.kind.isInk, let placed = placements[id] else { continue }
            let home = list[placed.home]
            let look = ChipLook(item: item, maxSize: CGSize(width: home.visible.width * BoardGeometry.widthShare, height: home.visible.height * BoardGeometry.heightShare),
                                canInsert: focus[id] != nil)
            let chip = chips[id] ?? makeChip(for: id, look: look)
            if chip.look != look { chip.look = look; chip.host.rootView = chipView(id: id, look: look) }
            if chip.bounds != placed.bounds || chip.area != home.visible {
                chip.bounds = placed.bounds
                chip.area = home.visible
                place(chip, primaryHeight: height)
            }
        }
        if created {
            for chip in chips.values { chip.panel.orderFrontRegardless() }
            for pill in pills.values { pill.panel.orderFrontRegardless() }
        }
    }

    /// True when a layer was created, which puts it above the chips and pills already showing.
    private func syncLayers(to list: [Display], primaryHeight: CGFloat) -> Bool {
        let live = Set(list.map(\.id))
        for id in layers.keys where !live.contains(id) {
            layers[id]?.panel.close()
            layers[id] = nil
        }
        for id in pills.keys where !live.contains(id) { closePill(id) }
        var created = false
        for display in list {
            let layer: Layer
            var fresh = false
            if let existing = layers[display.id] {
                layer = existing
            } else {
                let model = BoardCanvasModel()
                let panel = BoardPanel(interactive: false)
                panel.contentView = hosting(BoardCanvasView(model: model))
                layer = Layer(panel: panel, model: model)
                layers[display.id] = layer
                fresh = true
                created = true
            }
            let frame = cocoa(display.frame, primaryHeight: primaryHeight)
            if layer.panel.frame != frame { layer.panel.setFrame(frame, display: true) }
            if fresh { layer.panel.orderFrontRegardless() }
        }
        return created
    }

    private func cocoa(_ rect: CGRect, primaryHeight: CGFloat) -> CGRect {
        CGRect(origin: OverlayGeometry.cocoaPoint(CGPoint(x: rect.minX, y: rect.maxY), primaryHeight: primaryHeight), size: rect.size)
    }

    // MARK: Chips

    private func chipView(id: String, look: ChipLook) -> BoardChipView {
        let item = look.item
        return BoardChipView(
            item: item,
            maxSize: look.maxSize,
            canInsert: look.canInsert,
            onSize: { [weak self] size in self?.chipResized(id, to: size) },
            onClose: { [weak self] in self?.clearAfterAction([id]) },
            onCopy: { BoardInsert.copy(item.text ?? "") },
            onInsert: { [weak self] in await self?.insert(id) ?? .failed })
    }

    private func makeChip(for id: String, look: ChipLook) -> Chip {
        let host = hosting(chipView(id: id, look: look))
        let panel = hiddenPanel(size: look.maxSize)
        let chip = Chip(panel: panel, host: host, look: look)
        // The content can report its size while it is being installed, and that report is dropped if the chip is not registered yet.
        chips[id] = chip
        panel.contentView = host
        panel.orderFrontRegardless()
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            self?.revealUnmeasured(id)
        }
        return chip
    }

    /// A zero-size panel may never lay its content out, so it starts at the largest size its content can take. Invisible and click-through
    /// until the content reports its fitted size, so it never flashes at the wrong place or size or blocks the app beneath.
    private func hiddenPanel(size: CGSize) -> BoardPanel {
        let panel = BoardPanel(interactive: true)
        panel.setFrame(CGRect(origin: .zero, size: size), display: false)
        panel.alphaValue = 0
        panel.ignoresMouseEvents = true
        return panel
    }

    private func reveal(_ panel: BoardPanel) {
        panel.alphaValue = 1
        panel.ignoresMouseEvents = false
    }

    /// Share of `maxSize` a chip takes when its content never reported a size, so a chip is never left invisible.
    private static let fallbackShare = CGSize(width: 0.6, height: 0.3)

    private func revealUnmeasured(_ id: String) {
        guard let chip = chips[id], chip.size == .zero else { return }
        let fit = chip.host.fittingSize
        let limit = chip.look.maxSize
        chipResized(id, to: fit.width > 0 && fit.height > 0 ? fit : CGSize(width: limit.width * Self.fallbackShare.width, height: limit.height * Self.fallbackShare.height))
    }

    /// A button runs inside its hosting view, which `clear` tears down, so the removal waits for the action to return.
    private func clearAfterAction(_ ids: [String]) {
        Task { [weak self] in self?.clear(ids) }
    }

    private func closeChip(_ id: String) {
        guard let chip = chips.removeValue(forKey: id) else { return }
        chip.panel.orderOut(nil)
        chip.panel.contentView = nil
        chip.panel.close()
    }

    private func chipResized(_ id: String, to size: CGSize) {
        guard let chip = chips[id] else { return }
        let fitted = CGSize(width: ceil(size.width), height: ceil(size.height))
        guard fitted.width > 0, fitted.height > 0, fitted != chip.size else { return }
        chip.size = fitted
        place(chip, primaryHeight: displays().primaryHeight)
        reveal(chip.panel)
    }

    private func place(_ chip: Chip, primaryHeight: CGFloat) {
        guard chip.size != .zero else { return }
        let origin = BoardGeometry.origin(of: chip.size, beside: chip.bounds, in: chip.area)
        let frame = cocoa(CGRect(origin: origin, size: chip.size), primaryHeight: primaryHeight)
        if chip.panel.frame != frame { chip.panel.setFrame(frame, display: true) }
    }

    // MARK: Clear pill

    /// Share of the display a pill takes while its size is unknown, and when it never reports one.
    private static let pillShare = CGSize(width: 0.1, height: 0.05)

    private func showPill(on display: Display, ink: [String], primaryHeight: CGFloat) {
        let pill = pills[display.id] ?? makePill(for: display)
        pill.ink = ink
        if pill.area != display.visible {
            pill.area = display.visible
            place(pill, primaryHeight: primaryHeight)
        }
    }

    private func makePill(for display: Display) -> Pill {
        let id = display.id
        let host = hosting(BoardClearPill(onSize: { [weak self] size in self?.pillResized(id, to: size) },
                                          onClear: { [weak self] in if let ink = self?.pills[id]?.ink { self?.clearAfterAction(ink) } }))
        let fallback = CGSize(width: display.visible.width * Self.pillShare.width, height: display.visible.height * Self.pillShare.height)
        let panel = hiddenPanel(size: fallback)
        let pill = Pill(panel: panel, host: host, fallback: fallback)
        pills[id] = pill
        panel.contentView = host
        panel.orderFrontRegardless()
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            self?.revealUnmeasuredPill(id)
        }
        return pill
    }

    private func revealUnmeasuredPill(_ id: CGDirectDisplayID) {
        guard let pill = pills[id], pill.size == .zero else { return }
        let fit = pill.host.fittingSize
        pillResized(id, to: fit.width > 0 && fit.height > 0 ? fit : pill.fallback)
    }

    private func pillResized(_ id: CGDirectDisplayID, to size: CGSize) {
        guard let pill = pills[id] else { return }
        let fitted = CGSize(width: ceil(size.width), height: ceil(size.height))
        guard fitted.width > 0, fitted.height > 0, fitted != pill.size else { return }
        pill.size = fitted
        place(pill, primaryHeight: displays().primaryHeight)
        reveal(pill.panel)
    }

    private func place(_ pill: Pill, primaryHeight: CGFloat) {
        guard pill.size != .zero else { return }
        let frame = cocoa(CGRect(origin: BoardGeometry.cornerOrigin(of: pill.size, in: pill.area), size: pill.size), primaryHeight: primaryHeight)
        if pill.panel.frame != frame { pill.panel.setFrame(frame, display: true) }
    }

    private func closePill(_ id: CGDirectDisplayID) {
        guard let pill = pills.removeValue(forKey: id) else { return }
        pill.panel.orderOut(nil)
        pill.panel.contentView = nil
        pill.panel.close()
    }

    private func insert(_ id: String) async -> BoardInsertOutcome {
        guard let item = store[id], let text = item.text, let held = focus[id] else { return .failed }
        let outcome = await BoardInsert.perform(text, mode: item.insertMode, into: held)
        if outcome == .inserted { clearAfterAction([id]) }
        return outcome
    }

    // MARK: Lifecycle

    private func installWatcher() {
        guard screenWatcher == nil else { return }
        screenWatcher = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    private func teardown() {
        if let screenWatcher { NotificationCenter.default.removeObserver(screenWatcher) }
        screenWatcher = nil
        for id in Array(chips.keys) { closeChip(id) }
        for id in Array(pills.keys) { closePill(id) }
        inkDisplays = [:]
        for layer in layers.values { layer.panel.orderOut(nil); layer.panel.contentView = nil; layer.panel.close() }
        layers = [:]
    }
}
