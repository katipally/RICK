import AppIntents
import CoreSpotlight
import Foundation
import RHome
import UniformTypeIdentifiers

/// One thing system search can find. `link` is what opening the result does, a `rick://` URL handled by `DeepLink`, and it is also the item's identifier, so one link is one item.
///
/// To index something new, such as an installed App CLI, build items with a domain of its own and a link `DeepLink` can show, then call
/// `SpotlightIndex.shared.upsert` when they appear or change and `remove(links:)` when they go. `remove(domain:)` clears a whole kind.
struct SpotlightItem: Sendable {
    static let titleLimit = 200
    static let detailLimit = 300

    let domain: String
    let link: URL
    let title: String
    let detail: String?
    var keywords: [String] = []
    var modified: Date?
    /// Set for chats and memories, so Siri and Shortcuts know the result is the same thing their intents take.
    var entity: (any IndexedEntity)?

    init(domain: String, link: URL, title: String, detail: String? = nil, keywords: [String] = [], modified: Date? = nil, entity: (any IndexedEntity)? = nil) {
        self.domain = domain
        self.link = link
        self.title = String(title.prefix(Self.titleLimit))
        self.detail = detail.map { String($0.prefix(Self.detailLimit)) }
        self.keywords = keywords
        self.modified = modified
        self.entity = entity
    }

    var searchable: CSSearchableItem {
        let attributes = CSSearchableItemAttributeSet(contentType: .content)
        attributes.title = title
        attributes.contentDescription = detail
        attributes.keywords = keywords
        attributes.contentModificationDate = modified
        let item = CSSearchableItem(uniqueIdentifier: link.absoluteString, domainIdentifier: domain, attributeSet: attributes)
        // The default lifetime is a month, after which a chat nobody touched would stop being found.
        item.expirationDate = .distantFuture
        if let entity { item.associateAppEntity(entity) }
        return item
    }
}

/// Rick's slice of the system search index. Calls queue here, so batches never overlap, and none runs on the main thread.
actor SpotlightIndex {
    static let shared = SpotlightIndex()
    static let pageSize = 100

    private static let versionKey = "spotlightIndexVersion"

    /// The default index: it is the one entity association and the system's reindex requests work against, and it does not support batching, so the version mark is kept in UserDefaults.
    private let index = CSSearchableIndex.default()
    private let defaults: UserDefaults

    init(suiteName: String? = nil) { defaults = suiteName.flatMap(UserDefaults.init(suiteName:)) ?? .standard }

    /// Adds the items or replaces those with the same link, `pageSize` to a call. O(n).
    func upsert(_ items: [SpotlightItem]) async throws {
        guard !TestRun.isolated else { return }
        for page in stride(from: 0, to: items.count, by: Self.pageSize) {
            try await index.indexSearchableItems(items[page..<min(page + Self.pageSize, items.count)].map(\.searchable))
        }
    }

    func remove(links: [URL]) async throws {
        guard !TestRun.isolated else { return }
        for page in stride(from: 0, to: links.count, by: Self.pageSize) {
            try await index.deleteSearchableItems(withIdentifiers: links[page..<min(page + Self.pageSize, links.count)].map(\.absoluteString))
        }
    }

    func remove(domain: String) async throws { guard !TestRun.isolated else { return }; try await index.deleteSearchableItems(withDomainIdentifiers: [domain]) }

    /// Everything Rick indexed, and the version mark with it.
    func removeAll() async throws {
        guard !TestRun.isolated else { return }
        defaults.removeObject(forKey: Self.versionKey)
        try await index.deleteAllSearchableItems()
    }

    /// Whether the index was last filled by a different version of the indexing, or never. Wiping the index clears the mark too.
    func needsRebuild(version: Data) -> Bool { !TestRun.isolated && defaults.data(forKey: Self.versionKey) != version }

    func markBuilt(version: Data) { guard !TestRun.isolated else { return }; defaults.set(version, forKey: Self.versionKey) }
}
