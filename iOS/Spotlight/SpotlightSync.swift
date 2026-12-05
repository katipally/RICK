import Foundation
import RHome
import RStore

extension SpotlightItem {
    static let chatDomain = "com.katipally.rick.chat", memoryDomain = "com.katipally.rick.memory"

    /// A chat as one search result: its name, or its first message. Nil for one with nothing to show, an archived one, and one whose words look like a secret, which stay out of the index.
    static func chat(_ summary: SessionManager.SegmentSummary) -> SpotlightItem? {
        guard !summary.archived, summary.messageCount > 0 || summary.title != nil else { return nil }
        let title = summary.displayTitle
        guard !SecretGuard.looksSecret(title) else { return nil }
        return SpotlightItem(domain: chatDomain, link: DeepLink.chat(summary.id).url, title: title, modified: summary.lastActivityAt, entity: ChatEntity(summary))
    }

    static func memory(_ fact: MemoryFact) -> SpotlightItem? {
        guard !SecretGuard.looksSecret(fact.text) else { return nil }
        return SpotlightItem(domain: memoryDomain, link: DeepLink.memory(fact: fact.id).url, title: fact.text, modified: fact.created, entity: MemoryEntity(fact))
    }
}

/// Keeps the system search index in step with chats and memories, the way the Mac does (`App/Spotlight/SpotlightSync.swift`). Changes are collected for `settle` and written together, so a busy chat
/// costs one write, not one per message, and everything runs in this actor, never on the main thread. The whole index is rebuilt only when it was never filled or `version` changed.
actor SpotlightSync {
    /// Bump when what is indexed, or how, changes, so the next launch rebuilds.
    static let version = Data("ios-3".utf8)
    static let maxChats = 2_000
    static let settle: Duration = .seconds(5)

    private let sessions: SessionManager
    private let memory: MemoryStore?
    private let index: SpotlightIndex
    private var dirtyChats: Set<String> = []
    private var dirtyMemories: Set<String> = []
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var pending: Task<Void, Never>?
    private var started = false

    init(sessions: SessionManager, memory: MemoryStore?, index: SpotlightIndex = .shared) {
        self.sessions = sessions
        self.memory = memory
        self.index = index
    }

    func start() async {
        guard !started else { return }
        started = true
        await sessions.whenChanged { [weak self] id in Task { await self?.chatChanged(id) } }
        await memory?.whenChanged { [weak self] id in Task { await self?.memoryChanged(id) } }
        if await index.needsRebuild(version: Self.version) { await exclusive { await rebuild() } }
    }

    /// Runs one job at a time, in the order asked: a job that waits across an await cannot be overtaken by another that would write older data after it.
    private func exclusive(_ job: () async -> Void) async {
        if busy { await withCheckedContinuation { waiting.append($0) } } else { busy = true }
        await job()
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }

    func chatChanged(_ id: String) { dirtyChats.insert(id); schedule() }
    func memoryChanged(_ id: String) { dirtyMemories.insert(id); schedule() }

    func reindex(domain: String) async {
        await exclusive {
            switch domain {
            case SpotlightItem.chatDomain: await rebuild(only: .chats)
            case SpotlightItem.memoryDomain: await rebuild(only: .memories)
            default: break
            }
        }
    }

    private func schedule() {
        guard pending == nil else { return }
        pending = Task { [weak self] in
            try? await Task.sleep(for: Self.settle)
            await self?.flush()
        }
    }

    private func flush() async {
        pending = nil
        await exclusive { await write() }
    }

    private func write() async {
        let (chats, memories) = (dirtyChats, dirtyMemories)
        (dirtyChats, dirtyMemories) = ([], [])
        var put: [SpotlightItem] = [], gone: [URL] = []
        for id in chats {
            if let summary = await sessions.segment(id), let item = SpotlightItem.chat(summary) { put.append(item) } else { gone.append(DeepLink.chat(id).url) }
        }
        for id in memories {
            if let fact = await memory?.fact(id: id), let item = SpotlightItem.memory(fact) { put.append(item) } else { gone.append(DeepLink.memory(fact: id).url) }
        }
        do {
            try await index.remove(links: gone)
            try await index.upsert(put)
        } catch { RickLog.error("Spotlight could not update: \(error.localizedDescription)") }
    }

    private enum Part { case all, chats, memories }

    private func rebuild(only part: Part = .all) async {
        do {
            if part == .all { try await index.removeAll() }
            if part != .memories {
                try await index.remove(domain: SpotlightItem.chatDomain)
                var cursor: SessionManager.SegmentCursor?, seen = 0
                repeat {
                    let page = try await sessions.segments(after: cursor, limit: SpotlightIndex.pageSize, switcherOnly: true)
                    try await index.upsert(page.items.compactMap(SpotlightItem.chat))
                    (cursor, seen) = (page.next, seen + page.items.count)
                } while cursor != nil && seen < Self.maxChats
            }
            if part != .chats {
                try await index.remove(domain: SpotlightItem.memoryDomain)
                let facts = (await memory?.facts() ?? []).filter { !$0.origin.hasPrefix("agent:") }
                try await index.upsert(facts.compactMap(SpotlightItem.memory))
            }
            if part == .all { await index.markBuilt(version: Self.version) }
        } catch { RickLog.error("Spotlight could not index: \(error.localizedDescription)") }
    }
}
