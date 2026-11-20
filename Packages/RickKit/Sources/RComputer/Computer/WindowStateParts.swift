import ApplicationServices
import CoreGraphics
import Foundation
import RChat

/// The window origin on screen and the delivered pixels per screen point, for mapping a frame into the screenshot.
struct ScreenshotFrame: Sendable {
    let origin: CGPoint
    let scale: Double
}

/// What a `since` read resolved to.
enum SinceOutcome {
    case absent
    case diff(RowDiffReport, since: String)
    case fallback(reason: String, since: String)
}

extension RickComputerDriver {
    private static let focusSeconds = 1.0

    /// A diff is only meaningful against a read of the same window with the same query and limits.
    func sinceOutcome(_ request: WindowStateRequest, rows: [MarkdownRow], markdown: String, current: UInt32) -> SinceOutcome {
        guard let asked = request.since else { return .absent }
        let base: String
        if asked.lowercased() == "latest" {
            base = store.latestRead(pid: request.pid, window: request.windowID, key: request.viewKey, excluding: current, session: request.session)
                .map { ElementToken.label($0.id) } ?? ""
        } else {
            base = asked
        }
        guard !base.isEmpty else { return .fallback(reason: "no_baseline", since: asked) }
        guard let id = ElementToken.snapshot(fromLabel: base), let old = store.read(id, session: request.session) else { return .fallback(reason: "unknown_snapshot", since: base) }
        guard old.pid == request.pid, old.windowID == request.windowID else { return .fallback(reason: "other_window", since: base) }
        guard old.key == request.viewKey else { return .fallback(reason: "view_changed", since: base) }
        let report = TreeDiff.compare(old: old.rows, new: rows)
        return report.isTooLarge(comparedWith: markdown.utf8.count) ? .fallback(reason: "too_much_changed", since: base) : .diff(report, since: base)
    }

    /// `[N] AXRole "name"` for the app's focused element, when it is one of the rows of this walk.
    func focusedElementDescription(_ pid: pid_t, _ walk: TreeWalk) async -> String? {
        let app = ax.application(pid: pid), nodes = walk.addressable
        let found = try? await bounded(Self.focusSeconds) { () -> String? in
            guard let focused = app.element(kAXFocusedUIElementAttribute), let hit = nodes.first(where: { $0.element.isSame(as: focused) }), let index = hit.index else { return nil }
            let name = [hit.title, hit.description, hit.node.identifier].first { !$0.isEmpty }
            return name.map { "[\(index)] \(hit.node.role) \"\($0)\"" } ?? "[\(index)] \(hit.node.role)"
        }
        return found ?? nil
    }

    static func fallbackText(_ reason: String) -> String {
        switch reason {
        case "unknown_snapshot": "unknown or expired snapshot_id"
        case "other_window": "that snapshot belongs to a different window"
        case "view_changed": "query, max_elements or max_depth differ from that snapshot's read"
        case "too_much_changed": "most of the tree changed"
        case "no_snapshot": "this read produced no snapshot to compare against"
        case "no_baseline": "no earlier read of this window with the same query, max_elements and max_depth"
        default: "cannot diff"
        }
    }

    /// The header line telling the caller how to address rows, with this read's snapshot id and, for a truncated read, where its rows end.
    static func tokenHint(_ label: String, rows: [MarkdownRow], truncated: Bool) -> String {
        let indices = rows.compactMap(\.index)
        let example = indices.first { $0 > 0 } ?? 0
        var hint = "\nelement_token for row [N] = \(label):N (row [\(example)] is \"\(label):\(example)\")"
        if truncated, let last = indices.max() { hint += "; this read stops at row [\(last)], so rows past it from a larger read are not in \(label)" }
        return hint
    }

    /// An empty tree is not a clean snapshot: it says why, and what to do instead.
    static func degradation(_ walk: TreeWalk) -> [String: JSONValue]? {
        var reason: String
        var recommended = "px"
        var advice = "non-AX surface: act by pixel (x,y) off the screenshot in this response."
        if case .axUnresolved(let count)? = walk.scope {
            reason = "ax_window_unresolved: the window exists, but none of the \(count) AXWindow element(s) under that pid reports its CGWindowID. The tree is returned empty on purpose: the elements reachable under this pid belong to other surfaces, not to the requested window."
            recommended = "foreground"
            advice = "observation only: re-snapshot after the app settles; Rick falls back to the real mouse and keyboard on its own when Settings allows."
        } else if walk.addressable.isEmpty {
            reason = "ax_tree_empty: the walk returned no actionable elements. The window may be a non-AX surface (canvas, WebGL, custom drawn) or its accessibility tree was not ready (Chromium and Electron build theirs on request). Re-snapshot if the app just launched, otherwise switch to the visual path."
        } else {
            return nil
        }
        if screenIsLocked {
            reason = "screen_locked: the window has no accessibility tree because the screen saver, display sleep or a lock hides every window from accessibility. Wake and unlock the Mac, then re-snapshot."
            recommended = "wait_for_unlock"
            advice = "observation only while the screen is locked: foreground input would reach the lock screen."
        }
        return ["degraded": .bool(true), "degraded_reason": .string(reason),
                "escalation": .object(["recommended": .string(recommended), "reason": .string(advice)])]
    }

    static var screenIsLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    /// One row of the structured `elements` array: the fields Rick reads, plus the state a caller grounds on.
    static func entry(_ node: WalkedNode, snapshot: UInt32?, pixelFrame: ScreenshotFrame?) -> JSONValue {
        var entry: [String: JSONValue] = ["role": .string(node.node.role), "depth": .int(node.depth)]
        if let index = node.index {
            entry["element_index"] = .int(index)
            if let snapshot { entry["element_token"] = .string(ElementToken.format(snapshot: snapshot, row: index)) }
        } else {
            entry["display_only"] = .bool(true)
        }
        if let label = node.label { entry["label"] = .string(label) }
        let value = [node.control?.value ?? "", node.value].first { !$0.isEmpty }
        if let value { entry["value"] = .string(value) }
        if let description = node.control?.valueDescription, !description.isEmpty { entry["value_description"] = .string(description) }
        // WebKit reports 0 and 0 as the range of controls that have none, which would be noise on every checkbox.
        if let low = node.control?.minValue, let high = node.control?.maxValue, high > low { entry["min"] = .number(low); entry["max"] = .number(high) }
        if node.index != nil { entry["enabled"] = .bool(node.node.enabled) }
        if node.node.focused { entry["focused"] = .bool(true) }
        if let selected = selected(node) { entry["selected"] = .bool(selected) }
        if let style = node.style {
            entry["format"] = .string(style.summary)
            if let bold = style.bold { entry["bold"] = .bool(bold) }
            if let italic = style.italic { entry["italic"] = .bool(italic) }
        }
        if !node.actions.isEmpty { entry["actions"] = .array(node.actions.map { .string($0) }) }
        if node.inWebContent { entry["in_web_content"] = .bool(true) }
        if node.inSheet { entry["in_sheet"] = .bool(true) }
        if let frame = node.frame, BoardGeometry.isFinite(frame) {
            entry["frame"] = .object(["x": .number(frame.minX), "y": .number(frame.minY), "w": .number(frame.width), "h": .number(frame.height)])
            if let pixelFrame, pixelFrame.origin.x.isFinite, pixelFrame.origin.y.isFinite, pixelFrame.scale.isFinite {
                func pixels(_ value: CGFloat) -> JSONValue { .int(Int(min(max(value, -1e9), 1e9).rounded())) }
                entry["screenshot_frame"] = .object(["x": pixels((frame.minX - pixelFrame.origin.x) * pixelFrame.scale), "y": pixels((frame.minY - pixelFrame.origin.y) * pixelFrame.scale),
                                                     "w": pixels(frame.width * pixelFrame.scale), "h": pixels(frame.height * pixelFrame.scale)])
            }
        }
        if let parent = node.parentIndex { entry["parent_index"] = .int(parent) }
        return .object(entry)
    }

    /// A checkbox or radio button is selected when its value reads on.
    static func selected(_ node: WalkedNode) -> Bool? {
        if let selected = node.control?.selected { return selected }
        let role = node.node.role.lowercased()
        guard role.contains("checkbox") || role.contains("radiobutton") else { return nil }
        switch (node.control?.value ?? node.value).lowercased() {
        case "1", "true", "on": return true
        case "0", "false", "off": return false
        default: return nil
        }
    }
}
