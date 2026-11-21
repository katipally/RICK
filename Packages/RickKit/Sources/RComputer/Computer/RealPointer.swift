import AppKit
import CoreGraphics
import Foundation

/// The parts of the machine a run of keys touches, so a test can stand in for the HID tap and the front app.
protocol RealPointerHost: Sendable {
    func post(_ event: CGEvent)
    /// Whether `pid` is the frontmost app now.
    func isFrontmost(pid: pid_t) async -> Bool
}

/// The user's pasteboard, so a paste can borrow it and give it back whole.
protocol ClipboardHost: Sendable {
    var changeCount: Int { get }
    /// Every type of every item, by type identifier. Nil when a type's data cannot be read (a file promise) or is too large to hold, so it could not be given back whole.
    func contents() -> [[String: Data]]?
    /// Replaces the pasteboard with `items`. Returns the change count the replacement made, taken with it, so a copy made a moment later is not mistaken for it.
    func write(_ items: [[String: Data]]) -> Int
}

struct SystemClipboard: ClipboardHost, @unchecked Sendable {
    /// The most pasteboard data a paste keeps to give back. Past it the pasteboard is not borrowed, and the text is typed, rather than copying a large image or a file's worth of data twice. Not measured.
    static let maxSavedBytes = 50_000_000
    var board: NSPasteboard = .general
    var maxBytes = SystemClipboard.maxSavedBytes

    var changeCount: Int { board.changeCount }

    /// O(bytes held), stopping at the first item that takes the total past `maxSavedBytes`.
    func contents() -> [[String: Data]]? {
        var total = 0
        var saved: [[String: Data]] = []
        for item in board.pasteboardItems ?? [] {
            var entry: [String: Data] = [:]
            for type in item.types {
                guard let data = item.data(forType: type) else { return nil }
                total += data.count
                guard total <= maxBytes else { return nil }
                entry[type.rawValue] = data
            }
            saved.append(entry)
        }
        return saved
    }

    func write(_ items: [[String: Data]]) -> Int {
        let count = board.clearContents()
        board.writeObjects(items.map { entry in
            let item = NSPasteboardItem()
            for (type, data) in entry { item.setData(data, forType: NSPasteboard.PasteboardType(type)) }
            return item
        })
        return count
    }
}

struct SystemRealPointerHost: RealPointerHost {
    func post(_ event: CGEvent) { event.post(tap: .cghidEventTap) }

    @MainActor func isFrontmost(pid: pid_t) -> Bool { NSWorkspace.shared.frontmostApplication?.processIdentifier == pid }
}
