import AppKit
import Foundation
import Observation
import RApps
import RHome
import RModels
import RTools
import Synchronization

/// Installed apps, one row per name. Each open of the panel asks again, which costs a scan only after something in the app folders changed (see `InstalledAppsCache`),
/// and the list is replaced only when it differs, so an unchanged list never redraws the composer.
@MainActor @Observable
final class AppCatalog {
    static let shared = AppCatalog()
    private(set) var apps: [MentionItem] = []
    @ObservationIgnored private var scan: Task<Void, Never>?

    func refresh() {
        guard scan == nil else { return }
        scan = Task {
            var seen = Set<String>()
            let fresh = await RickCore.installedApps.apps().compactMap { app in seen.insert(app.name).inserted ? MentionItem(group: .apps, title: app.name, detail: app.path) : nil }
            if fresh != apps { apps = fresh }
            scan = nil
        }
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
