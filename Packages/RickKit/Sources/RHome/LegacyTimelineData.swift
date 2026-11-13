import Foundation

/// The screen history that an earlier version of Rick kept in `timeline` under the home folder. Nothing writes it now; the person is offered its removal once.
public enum LegacyTimelineData {
    static let folderName = "timeline"
    private static func folder(in home: RickHome) -> URL { home.root.appendingPathComponent(folderName, isDirectory: true) }

    public static func isPresent(in home: RickHome) -> Bool {
        (try? folder(in: home).checkResourceIsReachable()) == true
    }

    /// Walks the folder once, so the cost grows with its files; call it off the main thread. A symbolic link is not followed.
    public static func byteCount(in home: RickHome) -> Int64 {
        StorageUsage.size(of: folder(in: home))
    }

    /// Deletes the folder. A symbolic link is unlinked, never followed. Nothing to delete is not an error.
    public static func remove(in home: RickHome) throws {
        guard isPresent(in: home) else { return }
        try FileManager.default.removeItem(at: folder(in: home))
    }
}
