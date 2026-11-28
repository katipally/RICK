import Foundation

/// The last few messages of a chat, left in the App Group for the notification's content extension, which cannot open the app's database. The app writes it when it posts a reply notification;
/// the extension only reads it. One small file per chat, and the oldest go once `maxFiles` is passed.
enum ThreadPeek {
    static let group = "group.com.katipally.rick"
    static let maxLines = 3, maxFiles = 30, maxLength = 400

    struct Line: Codable, Equatable, Sendable {
        var fromUser: Bool
        var text: String
    }

    struct Snapshot: Codable, Equatable, Sendable {
        var title: String
        var lines: [Line]
    }

    private static var folder: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group)?.appendingPathComponent("Peek", isDirectory: true)
    }

    private static func file(_ thread: String) -> URL? {
        folder?.appendingPathComponent(Data(thread.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")).appendingPathExtension("json")
    }

    static func read(_ thread: String) -> Snapshot? {
        guard let file = file(thread), let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(Snapshot.self, from: data)
    }

    /// O(files) for the prune, which only runs past `maxFiles`.
    static func write(_ snapshot: Snapshot, thread: String) {
        guard let folder, let file = file(thread) else { return }
        let manager = FileManager.default
        var trimmed = snapshot
        trimmed.lines = Array(snapshot.lines.suffix(maxLines)).map { Line(fromUser: $0.fromUser, text: String($0.text.prefix(maxLength))) }
        do {
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(trimmed).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch { return }
        let kept = (try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        guard kept.count > maxFiles else { return }
        let dated = kept.map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
        for (url, _) in dated.sorted(by: { $0.1 < $1.1 }).prefix(kept.count - maxFiles) { try? manager.removeItem(at: url) }
    }
}
