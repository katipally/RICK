import Foundation
import RChat

/// What the turn remembers of each window it read, to decide when `get_window_state` can leave its screenshot out. Bounded: dropped whole when full, like `DriverFrames`.
@MainActor
struct LeanRead {
    enum Reason: Equatable {
        case noVision, rowsHeld, unchanged

        var line: String {
            switch self {
            case .noVision: "Screenshot omitted: this model reads text only. The tree above is the whole read."
            case .rowsHeld: "Screenshot omitted: your last read of this window already listed its controls; pass include_screenshot true to get it."
            case .unchanged: "Screenshot omitted: unchanged since your last read; pass include_screenshot true to get it."
            }
        }
    }

    private struct Window {
        var labelled = 0
        var image: UInt64?
    }

    /// Labelled rows that make a window's last full read rich enough to query without a picture.
    static let richRows = 40
    private static let remembered = 32
    private var windows: [Int: Window] = [:]

    /// Whether the call may be answered without a screenshot, by the reasons in order: the model cannot see one; the window's last full read listed `richRows` labelled rows and this call asks only for some;
    /// the window's glance still equals the one taken when the model last received its picture. A call that says anything about the screenshot, or asks for the picture alone, is never changed.
    /// `glance` is read only when the others do not decide.
    func reason(for arguments: [String: JSONValue], window: Int?, sees: () async -> Bool, glance: () async -> UInt64?) async -> Reason? {
        guard arguments["include_screenshot"] == nil, arguments["screenshot_out_file"] == nil, arguments["include_accessibility_tree"] != .bool(false), arguments["display_only"] != .bool(true) else { return nil }
        if await !sees() { return .noVision }
        guard let window, let held = windows[window] else { return nil }
        if arguments["query"]?.string?.isEmpty == false, held.labelled >= Self.richRows { return .rowsHeld }
        if let image = held.image, await glance() == image { return .unchanged }
        return nil
    }

    /// Takes in a window read. Only a read with no `query` says how many controls the window lists, and only one that carried a picture says what the model saw.
    mutating func record(window: Int, labelled: Int, query: Bool, image: UInt64?) {
        if windows.count >= Self.remembered, windows[window] == nil { windows = [:] }
        var held = windows[window] ?? Window()
        if !query { held.labelled = labelled }
        if let image { held.image = image }
        windows[window] = held
    }
}
