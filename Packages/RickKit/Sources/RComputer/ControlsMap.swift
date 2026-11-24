import ApplicationServices
import CoreGraphics
import Foundation
import RChat

/// The numbered controls of the window in a glance picture, so the model can point with `[point:12]` instead of guessing pixels. Read from accessibility alone, never from values:
/// a field gives its role and label, a secure or password-like field is left out, and a control is listed only where the picture shows it.
public struct ControlsMap: Sendable {
    public struct Control: Sendable, Identifiable {
        public let id: Int
        public let label: String
        /// `button`, `menu item`, `text field` and so on.
        public let role: String
        /// The part of the control the picture shows, in global Quartz points.
        public let frame: CGRect
        /// Where the middle of `frame` falls in the picture, in its pixels.
        public let pixel: CGPoint
        let element: (any UIElementRef)?

        /// The control's frame as it is now, in global points, so a window that moved since the picture still gets the right spot. Nil when the app does not answer or no longer has the control.
        public func liveFrame() async -> CGRect? {
            guard let element else { return nil }
            return (try? await bounded(0.3) { element.node().frame }) ?? nil
        }
    }

    /// The desktop area of the picture, in global points, and the picture's size in pixels.
    public let region: CGRect
    public let pixelSize: CGSize
    public let controls: [Control]

    static let nodeLimit = 1_500, seconds = 0.5, controlLimit = 60, labelLimit = 40
    /// Smallest visible side, in points, that a control must show to be listed.
    static let visibleSide: CGFloat = 8

    private static let roles: [String: String] = [
        kAXButtonRole: "button", kAXMenuButtonRole: "menu button", kAXMenuItemRole: "menu item", kAXMenuBarItemRole: "menu bar item", kAXCheckBoxRole: "checkbox",
        kAXRadioButtonRole: "radio button", kAXPopUpButtonRole: "popup", kAXTextFieldRole: "text field", kAXTextAreaRole: "text area", "AXLink": "link",
        "AXTab": "tab", kAXComboBoxRole: "combo box", kAXSliderRole: "slider"]
    private static let fields: Set<String> = [kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole]

    init(region: CGRect, pixelSize: CGSize, controls: [Control] = []) { self.region = region; self.pixelSize = pixelSize; self.controls = controls }

    /// One line per control, `12 | "Export" | button | 840,312`: its number, label as quoted data, role, and the middle of it in the picture's pixels. Empty when there are none.
    public var prompt: String {
        controls.map { "\($0.id) | \(JSONValue.string($0.label).json) | \($0.role) | \(Int($0.pixel.x.rounded())),\(Int($0.pixel.y.rounded()))" }.joined(separator: "\n")
    }

    public func control(_ id: Int) -> Control? { controls.first { $0.id == id } }

    /// The control under a point in global points, the smallest when they nest; else the one whose frame is nearest within `radius` points. O(controls).
    public func nearest(toPoint point: CGPoint, radius: CGFloat) -> Control? {
        let inside = controls.filter { $0.frame.contains(point) }.min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
        if inside != nil { return inside }
        func gap(_ frame: CGRect) -> CGFloat { hypot(max(frame.minX - point.x, 0, point.x - frame.maxX), max(frame.minY - point.y, 0, point.y - frame.maxY)) }
        return controls.filter { gap($0.frame) <= radius }.min { gap($0.frame) < gap($1.frame) }
    }

    /// `nearest(toPoint:radius:)` for a spot and a radius in the picture's pixels.
    public func nearest(toPixel pixel: CGPoint, radius: CGFloat) -> Control? {
        guard pixelSize.width > 0, pixelSize.height > 0 else { return nil }
        let scale = region.width / pixelSize.width
        return nearest(toPoint: CGPoint(x: region.minX + pixel.x * scale, y: region.minY + pixel.y * region.height / pixelSize.height), radius: radius * scale)
    }

    /// The controls of `pid`'s windows that show inside `region`. Empty without Accessibility access, for an app that does not answer in time, and for a picture with no size.
    /// Off the main actor, and bounded by `seconds` and `nodeLimit` nodes, so it costs a glance at most about half a second.
    public static func read(pid: pid_t, region: CGRect, pixelSize: CGSize) async -> ControlsMap {
        let empty = ControlsMap(region: region, pixelSize: pixelSize)
        guard ComputerPermissions.current.accessibility else { return empty }
        let root = SystemComputerBackend().root(pid: pid)
        return (try? await bounded(seconds + 0.2) { build(root: root, region: region, pixelSize: pixelSize, budget: WalkBudget(seconds: seconds, maxNodes: nodeLimit)) }) ?? empty
    }

    /// Depth-first in document order with a stack of its own, so a deep tree cannot overflow the call stack and each control knows the scroll areas around it. A scroll area clips what it
    /// holds to its own frame, and a subtree whose frame misses the clip is skipped whole. O(nodes read), at most the budget; then O(c log c) to order the `c` controls found.
    static func build(root: any UIElementRef, region: CGRect, pixelSize: CGSize, budget: WalkBudget) -> ControlsMap {
        let empty = ControlsMap(region: region, pixelSize: pixelSize)
        guard region.width > 0, region.height > 0, pixelSize.width > 0, pixelSize.height > 0, BoardGeometry.isFinite(region) else { return empty }
        var budget = budget
        var found: [(label: String, role: String, frame: CGRect, element: any UIElementRef)] = []
        var stack = [(element: root, clip: region)]
        while let (element, clip) = stack.popLast() {
            guard budget.spend() else { break }
            let node = element.node()
            guard !node.isSecure else { continue }
            var inner = clip
            if let frame = node.frame, frame.width > 0, frame.height > 0 {
                guard frame.intersects(clip) else { continue }
                if node.role == kAXScrollAreaRole { inner = frame.intersection(clip) }
                if let role = roles[node.role], !ComputerSafety.isPasswordLike(node) {
                    let visible = frame.intersection(clip)
                    let label = FrontSnapshot.clip(node.label.isEmpty && fields.contains(node.role) ? node.placeholder : node.label, labelLimit) ?? ""
                    if visible.width >= visibleSide, visible.height >= visibleSide { found.append((label, role, visible, element)) }
                }
            }
            stack.append(contentsOf: element.children().reversed().map { ($0, inner) })
        }
        let kept = (found.count > controlLimit ? found.filter { !$0.label.isEmpty } + found.filter { $0.label.isEmpty } : found).prefix(controlLimit)
        let sorted = kept.sorted { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }
        let scaleX = pixelSize.width / region.width, scaleY = pixelSize.height / region.height
        return ControlsMap(region: region, pixelSize: pixelSize, controls: sorted.enumerated().map { index, item in
            Control(id: index + 1, label: item.label, role: item.role, frame: item.frame,
                    pixel: CGPoint(x: (item.frame.midX - region.minX) * scaleX, y: (item.frame.midY - region.minY) * scaleY), element: item.element)
        })
    }
}
