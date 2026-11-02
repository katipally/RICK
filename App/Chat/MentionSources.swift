import AppKit
import Foundation
import Observation
import RHome
import RModels
import RTools

/// Apps in the usual folders. The names are read once and read again each time the panel opens.
@MainActor @Observable
final class AppCatalog {
    static let shared = AppCatalog()
    private(set) var apps: [MentionItem] = []
    @ObservationIgnored private var scan: Task<Void, Never>?

    func refresh() {
        guard scan == nil else { return }
        scan = Task {
            apps = await Task.detached { Self.scanFolders() }.value
            scan = nil
        }
    }

    nonisolated private static let folders = ["/Applications", "/System/Applications", "/Applications/Utilities",
                                              "/System/Applications/Utilities", NSHomeDirectory() + "/Applications"]

    nonisolated private static func scanFolders() -> [MentionItem] {
        var seen = Set<String>()
        var found: [MentionItem] = []
        for folder in folders {
            let urls = (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: folder), includingPropertiesForKeys: nil,
                                                                     options: .skipsHiddenFiles)) ?? []
            for url in urls where url.pathExtension == "app" {
                let name = url.deletingPathExtension().lastPathComponent
                if seen.insert(name).inserted { found.append(MentionItem(group: .apps, title: name, detail: url.path)) }
            }
        }
        return found.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }
}

/// File names that contain a query, under the home folder, best first. The file index answers once it has crawled;
/// until then Spotlight does, and cancelling the caller's task stops mdfind.
enum FileSearch {
    nonisolated static let index = try? FileIndex.standard(database: RickHome.resolved().data.appendingPathComponent("file-index.sqlite"), embedder: EmbeddingGemma.standard())

    /// Starts the crawl and the FSEvents watcher, and follows volumes as they mount and unmount.
    @MainActor static func startIndex() {
        guard let index else { return }
        Task { await index.start() }
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in Task { await index.refreshRoots() } }
        }
    }


    /// Lines read from mdfind before it is stopped, so a one-letter query over a huge index stays cheap.
    nonisolated private static let scanCap = 10_000
    nonisolated private static let junkFolders = FileIndexRules.junkFolders

    /// Reads at most `scanCap` lines, O(scanCap * path length) with junk dropped on the way, then ranks the survivors in O(s log s), s <= scanCap.
    nonisolated static func find(_ query: String, limit: Int = 50) async -> [String] {
        if let index, index.isReady {
            let hits = await index.search(query, limit: limit).map(\.path)
            if !hits.isEmpty || !index.status.isCapped { return hits }
        }
        let home = NSHomeDirectory()
        let escaped = query.replacing("\\", with: "\\\\").replacing("\"", with: "\\\"")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/mdfind")
        process.arguments = ["-onlyin", home, "kMDItemFSName == \"*\(escaped)*\"cd"]
        let pipe = Pipe()
        process.standardOutput = pipe
        guard (try? process.run()) != nil else { return [] }
        let found = await withTaskCancellationHandler {
            var paths: [String] = []
            var read = 0
            do {
                for try await line in pipe.fileHandleForReading.bytes.lines {
                    if isUserPath(line, home: home) { paths.append(line) }
                    read += 1
                    if read == scanCap { break }
                }
            } catch {}
            if process.isRunning { process.terminate() }
            return paths
        } onCancel: {
            if process.isRunning { process.terminate() }
        }
        return Task.isCancelled ? [] : best(found, for: query, limit: limit)
    }

    /// Name matches ahead of word-start and mid-word ones, then shallower paths first, so a project's own file beats one buried in a vendored folder.
    nonisolated static func best(_ paths: [String], for query: String, limit: Int) -> [String] {
        paths.map { path -> (path: String, rank: Int, depth: Int) in
            let name = URL(fileURLWithPath: path).lastPathComponent
            return (path, MentionMatcher.hit(name, query)?.rank ?? 3, path.utf8.count { $0 == UInt8(ascii: "/") })
        }
        .sorted { ($0.rank, $0.depth, $0.path) < ($1.rank, $1.depth, $1.path) }
        .prefix(limit)
        .map(\.path)
    }

    /// Skips hidden items, the Library folder, app bundles, which the Apps group already lists, and dependency and build folders.
    nonisolated static func isUserPath(_ path: String, home: String) -> Bool {
        !path.dropFirst(home.count).split(separator: "/").contains { $0.hasPrefix(".") || $0 == "Library" || $0.hasSuffix(".app") || junkFolders.contains(String($0)) }
    }
}
