import CoreSpotlight
import RHome
import RStore
import UniformTypeIdentifiers

/// Chat titles with a short preview, and saved memories, in Spotlight. Everything stays on this Mac and the whole index is empty unless the person turned it on.
/// A result opens the app through its `rick://` link. An item that is never refreshed expires on its own after a month, and the index is rebuilt at each launch.
@MainActor
final class SpotlightIndex {
    private static let chatDomain = "com.rick.app.chat", factDomain = "com.rick.app.memory"
    /// Newest chats indexed, so a long history costs one bounded read.
    private static let chatLimit = 200
    private static let titleCharacters = 120, previewCharacters = 200

    private let index = CSSearchableIndex(name: "com.rick.app")
    private let sessions: SessionManager
    private let memory: MemoryStore?
    private let isEnabled: () -> Bool
    /// Bumped by each rebuild so an older one that is still reading does not add after a newer one has cleared.
    private var generation = 0

    init(sessions: SessionManager, memory: MemoryStore?, isEnabled: @escaping () -> Bool) {
        self.sessions = sessions; self.memory = memory; self.isEnabled = isEnabled
    }

    /// Follows renames and deletions of chats and every save and forget of a fact, until the app quits.
    func start() async {
        await sessions.whenEdited { [weak self] id in await self?.update(chat: id) }
        await memory?.whenSaved { [weak self] id in await self?.update(fact: id) }
        await memory?.whenRemoved { [weak self] id in await self?.remove([Self.link(fact: id)]) }
        await apply()
    }

    /// Rebuilds the index from what exists now, or empties it when indexing is off. O(newest chats + facts).
    func apply() async {
        generation += 1
        let mine = generation
        await removeAll()
        guard isEnabled(), CSSearchableIndex.isIndexingAvailable() else { return }
        let chats = (try? await sessions.segments(limit: Self.chatLimit).items) ?? []
        let facts = await memory?.facts() ?? []
        guard isEnabled(), mine == generation else { return }
        await add(chats.compactMap(Self.item) + facts.compactMap(Self.item))
    }

    func update(chat id: String) async {
        guard isEnabled() else { return }
        let summary = await sessions.segment(id)
        guard isEnabled() else { return }
        if let summary, let item = Self.item(summary) { await add([item]) } else { await remove([Self.link(chat: id)]) }
    }

    func update(fact id: String) async {
        guard isEnabled() else { return }
        let fact = await memory?.fact(id: id)
        guard isEnabled() else { return }
        if let fact, let item = Self.item(fact) { await add([item]) } else { await remove([Self.link(fact: id)]) }
    }

    func removeAll() async {
        do { try await index.deleteSearchableItems(withDomainIdentifiers: [Self.chatDomain, Self.factDomain]) }
        catch { RickLog.error("Could not clear Spotlight: \(error.localizedDescription)") }
    }

    private func add(_ items: [CSSearchableItem]) async {
        guard !items.isEmpty else { return }
        do { try await index.indexSearchableItems(items) } catch { RickLog.error("Could not add to Spotlight: \(error.localizedDescription)") }
    }

    private func remove(_ identifiers: [String]) async {
        do { try await index.deleteSearchableItems(withIdentifiers: identifiers) } catch { RickLog.error("Could not remove from Spotlight: \(error.localizedDescription)") }
    }

    private static func link(chat id: String) -> String { DeepLink.chat(id).url.absoluteString }
    private static func link(fact id: String) -> String { DeepLink.memory(fact: id).url.absoluteString }

    /// Nil for an empty chat, and for text that looks like a key or password: Spotlight shows its words to anyone who searches.
    private static func item(_ chat: SessionManager.SegmentSummary) -> CSSearchableItem? {
        let title = chat.title.flatMap { $0.isEmpty ? nil : $0 } ?? chat.preview
        guard chat.messageCount > 0, !title.isEmpty, !SecretGuard.looksSecret(title + " " + chat.preview) else { return nil }
        return item(link(chat: chat.id), domain: chatDomain, title: String(title.prefix(titleCharacters)), detail: String(chat.preview.prefix(previewCharacters)), date: chat.lastActivityAt)
    }

    private static func item(_ fact: MemoryFact) -> CSSearchableItem? {
        guard !SecretGuard.looksSecret(fact.text) else { return nil }
        return item(link(fact: fact.id), domain: factDomain, title: String(fact.text.prefix(titleCharacters)), detail: String(localized: "Remembered by Rick"), date: fact.created)
    }

    private static func item(_ link: String, domain: String, title: String, detail: String, date: Date) -> CSSearchableItem {
        let attributes = CSSearchableItemAttributeSet(contentType: .text)
        attributes.title = title
        attributes.contentDescription = detail
        attributes.contentURL = URL(string: link)
        attributes.lastUsedDate = date
        return CSSearchableItem(uniqueIdentifier: link, domainIdentifier: domain, attributeSet: attributes)
    }
}
