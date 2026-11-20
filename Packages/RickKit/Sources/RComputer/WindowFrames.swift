import AppKit

/// What the `window` action does to a window; the case names are the `text` the model writes.
enum WindowOperation: String, CaseIterable, Sendable {
    case center, move, resize, frame, minimize, restore, zoom, full_screen, raise, close
}

/// One display, in screen points with the origin at the top left of the main display: the convention of window frames, of `windows` and of every x and y the `window` action takes.
struct DisplayInfo: Equatable, Sendable {
    var frame: CGRect
    /// The frame less the menu bar and the Dock, which a window is kept inside.
    var visible: CGRect
    var scale: CGFloat
}

enum WindowFrames {
    @MainActor static func displays() -> [DisplayInfo] {
        let screens = NSScreen.screens
        guard let height = screens.first?.frame.height else { return [] }
        return screens.map { DisplayInfo(frame: flipped($0.frame, mainHeight: height), visible: flipped($0.visibleFrame, mainHeight: height), scale: $0.backingScaleFactor) }
    }

    /// Cocoa measures up from the bottom left of the main display.
    static func flipped(_ rect: CGRect, mainHeight: CGFloat) -> CGRect {
        CGRect(x: rect.minX, y: mainHeight - rect.maxY, width: rect.width, height: rect.height)
    }

    /// The display holding most of `rect`, or the nearest one when it is on none. O(displays).
    static func index(of rect: CGRect, in displays: [DisplayInfo]) -> Int? {
        func key(_ display: DisplayInfo) -> (CGFloat, CGFloat) {
            let shared = rect.intersection(display.frame)
            return (shared.isNull ? 0 : shared.width * shared.height, -hypot(rect.midX - display.frame.midX, rect.midY - display.frame.midY))
        }
        return displays.indices.max { key(displays[$0]) < key(displays[$1]) }
    }

    /// `rect` moved inside `visible`, and shrunk to it when it is larger.
    static func clamped(_ rect: CGRect, in visible: CGRect) -> CGRect {
        let size = CGSize(width: min(rect.width, visible.width).rounded(.down), height: min(rect.height, visible.height).rounded(.down))
        return CGRect(x: min(max(rect.minX, visible.minX), visible.maxX - size.width).rounded(), y: min(max(rect.minY, visible.minY), visible.maxY - size.height).rounded(), width: size.width, height: size.height)
    }

    static func centered(_ size: CGSize, in visible: CGRect) -> CGRect {
        clamped(CGRect(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2, width: size.width, height: size.height), in: visible)
    }

    /// The frame `operation` asks for, or nil when the call left out what it needs. `center` keeps the window's size, and `zoom` takes the whole usable area, so neither needs a frame from the call.
    static func requested(_ operation: WindowOperation, current: CGRect, x: Int?, y: Int?, width: Int?, height: Int?) -> CGRect? {
        switch operation {
        case .center, .zoom: return current
        case .move: return x.flatMap { x in y.map { CGRect(origin: CGPoint(x: x, y: $0), size: current.size) } }
        case .resize: return width.flatMap { w in height.map { CGRect(origin: current.origin, size: CGSize(width: w, height: $0)) } }
        case .frame: return x.flatMap { x in y.flatMap { y in width.flatMap { w in height.map { CGRect(x: x, y: y, width: w, height: $0) } } } }
        default: return nil
        }
    }

    /// Where the window ends up: inside the visible frame of the display the request lands on, for `center` at its middle, and for `zoom` filling it. Nil when there is no display or the size is empty.
    static func target(_ operation: WindowOperation, current: CGRect, requested: CGRect, displays: [DisplayInfo]) -> (frame: CGRect, display: Int)? {
        let stays = operation == .center || operation == .zoom
        guard requested.width > 0, requested.height > 0, let index = self.index(of: stays ? current : requested, in: displays) else { return nil }
        let visible = displays[index].visible
        switch operation {
        case .center: return (centered(requested.size, in: visible), index)
        case .zoom: return (visible, index)
        default: return (clamped(requested, in: visible), index)
        }
    }

    /// `x,y WxH`, in points.
    static func describe(_ rect: CGRect) -> String {
        guard BoardGeometry.isFinite(rect) else { return "unknown" }
        return "\(Int(rect.minX)),\(Int(rect.minY)) \(Int(rect.width))x\(Int(rect.height))"
    }

    /// The line a read of a window starts with, so the model knows where the window is, how big the screen is and where a window may go. Deterministic for equal inputs.
    static func geometryLine(window: CGRect, displays: [DisplayInfo]) -> String {
        var line = "Window frame \(describe(window)) in screen points, origin at the top left of the main display."
        guard let index = index(of: window, in: displays) else { return line }
        func display(_ number: Int) -> String {
            let item = displays[number]
            return "display \(number + 1) \(describe(item.frame)), usable \(describe(item.visible)) (clear of the menu bar and Dock), scale \(String(format: "%g", Double(item.scale)))x"
        }
        line += " On " + display(index) + "."
        let others = displays.indices.filter { $0 != index }.map(display)
        return others.isEmpty ? line : line + " Other displays: " + others.joined(separator: "; ") + "."
    }
}
