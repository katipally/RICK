import Foundation

/// Disk space Rick uses under its home folder, by what the space holds.
public struct StorageUsage: Sendable, Equatable {
    public enum Category: String, CaseIterable, Sendable, Identifiable {
        case database, attachments, logs, browser, undo, meetings, other
        public var id: String { rawValue }
    }

    public private(set) var bytes: [Category: Int64] = [:]

    public init() {}

    public subscript(category: Category) -> Int64 { bytes[category] ?? 0 }
    public var total: Int64 { bytes.values.reduce(0, +) }

    /// Walks the home folder once, so the cost grows with the number of files; call it off the main thread. A symbolic link is not followed and adds nothing,
    /// so a link out of the folder is not counted. A folder that is missing counts as empty.
    /// The old screen history is left out: it has its own line, and counting it twice would overstate what Rick keeps.
    public static func measure(_ home: RickHome) -> StorageUsage {
        var usage = StorageUsage()
        let fm = FileManager.default
        for child in (try? fm.contentsOfDirectory(at: home.root, includingPropertiesForKeys: nil)) ?? [] where child.lastPathComponent != LegacyTimelineData.folderName {
            if child.lastPathComponent == home.data.lastPathComponent {
                for inner in (try? fm.contentsOfDirectory(at: child, includingPropertiesForKeys: nil)) ?? [] {
                    usage.bytes[inner.lastPathComponent == home.attachments.lastPathComponent ? .attachments : .database, default: 0] += size(of: inner)
                }
            } else {
                usage.bytes[category(of: child, in: home), default: 0] += size(of: child)
            }
        }
        return usage
    }

    private static func category(of child: URL, in home: RickHome) -> Category {
        switch child.lastPathComponent {
        case home.logs.lastPathComponent: .logs
        case home.browser.lastPathComponent: .browser
        case home.undo.lastPathComponent: .undo
        case home.meetings.lastPathComponent: .meetings
        default: .other
        }
    }

    /// Allocated bytes of a file, or of everything under a folder.
    static func size(of url: URL) -> Int64 {
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .isSymbolicLinkKey]
        func allocated(_ file: URL) -> Int64 {
            guard let values = try? file.resourceValues(forKeys: keys), values.isSymbolicLink != true else { return 0 }
            return Int64(values.totalFileAllocatedSize ?? 0)
        }
        guard (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink != true else { return 0 }
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys)) else { return allocated(url) }
        var total = allocated(url)
        while let next = walker.nextObject() as? URL {
            if Task.isCancelled { break }
            total += allocated(next)
        }
        return total
    }
}
