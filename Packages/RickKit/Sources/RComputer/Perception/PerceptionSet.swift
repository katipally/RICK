import CoreGraphics
import Foundation
import RChat

/// One numbered element read from pixels. `box` is in capture pixels; its token is `<set id>:<number>`, in the scheme of an accessibility row's, and the number is the one drawn on the picture.
struct MarkRow: Sendable, Equatable {
    let number: Int
    let token: String
    /// `text`, `control` or `container`, a control that holds other rows.
    let kind: String
    let label: String
    let box: CGRect
    /// The number of the control that holds this one.
    let parent: Int?
    /// The token of the accessibility row this box is the frame of, when it is.
    let ax: String?
}

/// What one perception pass found in one capture: the rows the model may act on by token, and the picture and grid it was shown. It is good for one action on the capture it was read from,
/// and for `lifetime`.
struct PerceptionSet: Sendable {
    /// Seconds a set is good for, as the driver's capture registry holds a screenshot.
    static let lifetime = Duration.seconds(60)

    /// The snapshot part of its tokens, `s0000002a`.
    let id: String
    let capture: String
    let at: ContinuousClock.Instant
    /// What the model was shown: the picture the marks are drawn on and the pixels its x and y are in.
    let view: ModelView
    let rows: [MarkRow]
    let grid: GridSpec?
    /// Rows left out for want of a mark.
    let omitted: Int
    let notes: [String]

    /// The most rows kept: `Marks.limit`, with controls that name themselves first, then text, then bare shapes, and reading order among equals. Rows keep their reading order and are numbered from 1.
    /// O(n log n).
    init(id: String, capture: String, view: ModelView, regions: [Region], grid: GridSpec?, notes: [String], limit: Int = Marks.limit, at: ContinuousClock.Instant = .now) {
        func priority(_ region: Region) -> Int { region.kind == .text ? 2 : region.label.isEmpty && region.ax == nil ? 1 : 3 }
        let kept = regions.indices.sorted { (priority(regions[$1]), $0) < (priority(regions[$0]), $1) }.prefix(limit).sorted()
        let number = Dictionary(uniqueKeysWithValues: kept.enumerated().map { offset, index in (index, offset + 1) })
        let parents = Set(kept.compactMap { regions[$0].parent.flatMap { number[$0] } })
        self.id = id; self.capture = capture; self.at = at; self.view = view; self.grid = grid; self.notes = notes
        omitted = regions.count - kept.count
        rows = kept.map { index in
            let region = regions[index], n = number[index] ?? 0
            return MarkRow(number: n, token: "\(id):\(n)", kind: region.kind == .text ? "text" : parents.contains(n) ? "container" : "control", label: region.label, box: region.box,
                           parent: region.parent.flatMap { number[$0] }, ax: region.ax)
        }
    }

    enum Check: Equatable {
        case row(MarkRow)
        case refused(String)
    }

    /// The row `token` names, or why it cannot be used: the capture it was read from is no longer the window's current one (a later read, or an action, replaced it), or it is older than `lifetime`.
    /// A vision token is never found again by label or position in a newer capture. O(1).
    func check(_ token: String, capture current: String?, now: ContinuousClock.Instant = .now) -> Check {
        guard current == capture else { return .refused("The screenshot these marks were read from has been used or replaced") }
        guard now - at <= Self.lifetime else { return .refused("These marks are more than \(Self.lifetime.components.seconds) s old") }
        guard let n = token.split(separator: ":").last.flatMap({ Int($0) }), rows.indices.contains(n - 1), rows[n - 1].token == token else { return .refused("No such mark") }
        return .row(rows[n - 1])
    }

    /// `token | vision.kind | label | box in shown pixels | in #parent | ax=token`, the shape of an accessibility row's line.
    func line(_ row: MarkRow) -> String {
        let box = view.shownRect(row.box)
        var parts = [row.token, "vision." + row.kind, row.label.brief(60), "\(Int(box.minX)),\(Int(box.minY)),\(Int(box.width))x\(Int(box.height))", row.parent.map { "in #\($0)" } ?? "", row.ax.map { "ax=\($0)" } ?? ""]
        while parts.last?.isEmpty == true { parts.removeLast() }
        return parts.joined(separator: " | ")
    }

    /// The boxes in shown pixels, in row order, for `Marks.draw`.
    var shownBoxes: [CGRect] { rows.map { view.shownRect($0.box) } }

    /// The shown picture with the marks and grid drawn on it, as a JPEG, off the main actor. Nil when the picture cannot be drawn.
    @concurrent func jpeg(_ capture: CGImage) async -> Data? {
        guard let drawn = Marks.draw(shownBoxes, grid: grid, on: view.render(capture)) else { return nil }
        return ImageBudget.jpeg(drawn)
    }
}

/// When to read pixels, and what to read, beside the accessibility rows.
enum Perception {
    /// Roles whose rows a person can act on.
    static let actionableRoles: Set<String> = ["AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXTextField", "AXTextArea", "AXComboBox", "AXLink", "AXSlider",
                                               "AXDisclosureTriangle", "AXMenuItem", "AXSwitch"]
    /// A window is thin when it has fewer actionable rows than one per `pointsPerElement` of area, within `minimumActionable ... thinCeiling`. The three window buttons count, so the floor
    /// is above them. All unmeasured.
    static let minimumActionable = 6
    static let pointsPerElement: CGFloat = 100_000
    static let thinCeiling = 30

    /// Whether the accessibility rows are too few for the window to be driven from them alone, or the walk was cut short. O(rows).
    static func isThin(_ rows: [SnapshotRow], windowArea: CGFloat, degraded: Bool) -> Bool {
        let needed = min(max(minimumActionable, Int(windowArea / pointsPerElement)), thinCeiling)
        return degraded || rows.filter { actionableRoles.contains($0.role) }.count < needed
    }

    /// A frame in screen points as a box of the capture's pixels.
    static func pixelBox(_ frame: CGRect, window: CGRect, capture: CGSize) -> CGRect {
        guard window.width > 0, window.height > 0 else { return .null }
        let (sx, sy) = (capture.width / window.width, capture.height / window.height)
        return CGRect(x: (frame.minX - window.minX) * sx, y: (frame.minY - window.minY) * sy, width: frame.width * sx, height: frame.height * sy)
    }

    /// Everything `RegionDetector` finds in `region` of `image` (all of it when nil), merged with what the accessibility rows already say. An actionable row with no label is a control candidate that
    /// carries its token; one with a label is already named, so the pixels it covers are left out. `text` is the whole image's text when it is already read. Boxes are in capture pixels. O(pixels) for Vision, then `RegionMerge.merge`.
    static func regions(in image: CGImage, region: CGRect?, pixelsPerPoint: CGFloat, text: ScreenText? = nil, rows: [SnapshotRow], window: CGRect) async throws -> (regions: [Region], shortfall: String?) {
        let bounds = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        let area = (region ?? bounds).intersection(bounds)
        guard !area.isNull, let part = area == bounds ? image : image.cropping(to: area) else { return ([], "the region is outside the capture") }
        let found = try await RegionDetector.detect(part, pixelsPerPoint: pixelsPerPoint, text: area == bounds ? text : nil)
        var candidates = found.regions.map { shape -> Region in var moved = shape; moved.box = shape.box.offsetBy(dx: area.minX, dy: area.minY); return moved }
        var named: [CGRect] = []
        for row in rows where actionableRoles.contains(row.role) && row.enabled {
            guard let frame = row.frame else { continue }
            let box = pixelBox(frame, window: window, capture: bounds.size).intersection(area)
            guard !box.isNull, box.width >= 1, box.height >= 1 else { continue }
            if row.label.isEmpty && row.value.isEmpty { candidates.append(Region(box: box, kind: .control, ax: row.token)) } else { named.append(box) }
        }
        return (RegionMerge.merge(candidates, excluding: named), found.shortfall)
    }
}
