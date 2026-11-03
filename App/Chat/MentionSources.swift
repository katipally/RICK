import AppKit
import Foundation
import Observation
import RHome
import RModels
import RTools
import Synchronization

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

extension MentionItem {
    init(_ hit: FileHit) {
        self.init(group: .files, title: hit.name, detail: hit.path, snippet: hit.snippet, viaContent: hit.via != .name)
    }
}

/// Files that match a query, best first, found by Spotlight. Cancelling the caller's task stops the query.
enum FileSearch {
    /// The Search inside files setting a search reads; `apply` keeps it current.
    private nonisolated static let inside = Mutex(true)

    @MainActor static func apply(_ settings: RickSettings) {
        inside.withLock { $0 = settings.searchInsideFiles }
    }

    /// Files for the `@` list, best first, with where each was found. Names answer first; words inside files join them when Search inside files is on.
    nonisolated static func findHits(_ query: String, limit: Int = 50, search: SpotlightSearch = SpotlightSearch()) async -> [FileHit] {
        await search.search(query, limit: limit, mode: .interactive, inside: inside.withLock { $0 })
    }
}
