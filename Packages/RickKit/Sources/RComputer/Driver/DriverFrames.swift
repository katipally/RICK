import CoreGraphics
import RChat

/// What the latest `get_window_state` of each window said about where things are, kept from the driver's own results so a token or a screenshot pixel becomes a screen point without a read of its own,
/// which would replace the tokens the model holds. Frames come only from reads with `tree_format` "elements" or "both". Screen points, origin top left of the main display.
struct DriverFrames {
    private struct Window {
        var snapshot = ""
        var frames: [String: CGRect] = [:]
        var pixels = CGSize.zero
        var bounds = CGRect.zero
        var window = CGRect.zero
    }

    private static let remembered = 32
    private var windows: [Int: Window] = [:]

    /// Takes in a result of any driver call: only a window read, which names a snapshot or a screenshot, changes anything. O(elements).
    mutating func record(_ result: JSONValue, arguments: JSONValue) {
        guard let structured = result["structuredContent"], let id = structured["window_id"]?.int ?? arguments["window_id"]?.int,
              structured["snapshot_id"] != nil || structured["screenshot_width"] != nil else { return }
        if windows.count >= Self.remembered, windows[id] == nil { windows = [:] }
        var window = windows[id] ?? Window()
        if let snapshot = structured["snapshot_id"]?.string, snapshot != window.snapshot {
            window.snapshot = snapshot
            let status = structured["since_status"]?.string
            if status != "diff", status != "no_change" { window.frames = [:] }
            if status == "no_change", let base = structured["since"]?.string {
                let carried = window.frames.compactMap { token, frame in token.hasPrefix(base + ":") ? (snapshot + String(token.dropFirst(base.count)), frame) : nil }
                window.frames.merge(carried) { $1 }
            }
        }
        for element in structured["elements"]?.array ?? [] {
            guard let frame = Self.rect(element["frame"]) else { continue }
            if let token = element["element_token"]?.string { window.frames[token] = frame }
            if element["role"]?.string == "AXWindow" { window.window = frame }
        }
        if let width = Self.number(structured["screenshot_width"]), let height = Self.number(structured["screenshot_height"]), let bounds = Self.rect(structured["window_bounds"]) {
            window.pixels = CGSize(width: width, height: height)
            window.bounds = bounds
        }
        windows[id] = window
    }

    /// The frame of a token from its window's latest full read or any changed-only read since, or nil when none listed it. O(windows).
    func frame(ofToken token: String) -> CGRect? {
        windows.values.lazy.compactMap { $0.frames[token] }.first
    }

    /// Whether a token's control sits in its window's title bar, where the close, minimize and zoom buttons are: the top 32 points and left 90 of the window. Nil without the frames to tell.
    func inTitleBar(token: String) -> Bool? {
        guard let window = windows.values.first(where: { $0.frames[token] != nil }), let frame = window.frames[token] else { return nil }
        let area = window.bounds.isEmpty ? window.window : window.bounds
        guard !area.isEmpty else { return nil }
        return frame.minY - area.minY < 32 && frame.minX - area.minX < 90
    }

    /// `pixels`, in the pixels of the window's latest screenshot, as screen points. The window's position now, and its size and scale as the screenshot saw them. Nil without a screenshot of that window.
    func screenRect(window id: Int, pixels: CGRect, now: CGRect?) -> CGRect? {
        guard let window = windows[id], window.pixels.width > 0, window.bounds.width > 0 else { return nil }
        let scale = window.pixels.width / window.bounds.width
        let origin = (now ?? window.bounds).origin
        return CGRect(x: origin.x + pixels.minX / scale, y: origin.y + pixels.minY / scale, width: pixels.width / scale, height: pixels.height / scale)
    }

    private static func number(_ value: JSONValue?) -> Double? {
        guard case .number(let number)? = value, number.isFinite else { return nil }
        return number
    }

    private static func rect(_ value: JSONValue?) -> CGRect? {
        guard let x = number(value?["x"]), let y = number(value?["y"]), let width = number(value?["w"] ?? value?["width"]), let height = number(value?["h"] ?? value?["height"]), width > 0, height > 0 else { return nil }
        return CGRect(x: x, y: y, width: width, height: height)
    }
}
