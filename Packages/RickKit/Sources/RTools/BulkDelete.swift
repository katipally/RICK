import Foundation

/// When deleting outside the workspace is too much to do without asking, even on Auto: more than `limit` items, where a folder counts itself and everything inside it.
/// Five covers a few stray files and a small folder, while a Downloads clean-up or a project folder passes it.
enum BulkDelete {
    static let limit = 5
    /// Counting stops here, so a huge folder costs one bounded walk.
    private static let cap = 1000

    /// Items under `url` including itself, up to `cap`. O(min(items, cap)).
    static func items(at url: URL) -> Int {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder) else { return 0 }
        guard isFolder.boolValue, let walk = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil) else { return 1 }
        var count = 1
        for _ in walk { count += 1; if count >= cap { break } }
        return count
    }

    /// Files a shell pattern names, as the shell would expand it. O(matches).
    static func expand(_ pattern: String) -> [URL] {
        var found = glob_t()
        defer { globfree(&found) }
        guard glob(pattern, GLOB_TILDE | GLOB_BRACE, nil, &found) == 0 else { return [] }
        return (0..<Int(found.gl_pathc)).compactMap { found.gl_pathv[$0].map { URL(fileURLWithPath: String(cString: $0)) } }
    }

    static func reason(_ count: Int) -> String? {
        count > limit ? "Deletes \(count >= cap ? "\(cap)+" : String(count)) items outside your workspace" : nil
    }
}
