import Foundation

/// What makes two frames the same segment. A change in any field closes the segment and opens another.
struct SegmentKey: Equatable, Sendable {
    var bundleID: String
    var windowTitle: String
    var url: String?
    var displayID: Int64
}

/// The text of one open segment: which of it was already stored, and the distinct lines that become its embedding input.
struct SegmentText: Sendable {
    private var seen = Set<String>()
    private var lines: [String] = []
    private var size = 0
    private var lastHash: Int?

    /// The text to store with a frame: nil when it equals the previous frame's, so the index holds it once. O(text length).
    mutating func add(_ text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) where size < TimelineStore.digestLimit {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if !trimmed.isEmpty, seen.insert(trimmed).inserted { lines.append(trimmed); size += trimmed.count + 1 }
        }
        defer { lastHash = text.hashValue }
        return text.isEmpty || text.hashValue == lastHash ? nil : text
    }

    var digest: String { lines.joined(separator: "\n") }
}
