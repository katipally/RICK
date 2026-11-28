import Foundation
import RHome
import RStore

extension SpotlightItem {
    static let chatDomain = "com.katipally.rick.chat", memoryDomain = "com.katipally.rick.memory", routineDomain = "com.katipally.rick.routine"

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

    static func routine(_ routine: Routine) -> SpotlightItem {
        SpotlightItem(domain: routineDomain, link: DeepLink.routine(routine.id).url, title: routine.name, detail: SecretGuard.looksSecret(routine.prompt) ? nil : routine.prompt, modified: routine.lastRun?.startedAt ?? routine.createdAt, entity: RoutineEntity(routine))
    }
}

/// Keeps the system search index in step with chats, memories and routines, the way the Mac does (`App/Spotlight/SpotlightSync.swift`). Changes are collected for `settle` and written together, so a busy chat
/// costs one write, not one per message, and everything runs in this actor, never on the main thread. The whole index is rebuilt only when it was never filled or `version` changed.
actor SpotlightSync {
    /// Bump when what is indexed, or how, changes, so the next launch rebuilds.
    static let version = Data("ios-2".utf8)
    static let maxChats = 2_000
    static let settle: Duration = .seconds(5)

    private let sessions: SessionManager
    private let memory: MemoryStore?
    private let routines: RoutineStore
    private let index: SpotlightIndex
    private var dirtyChats: Set<String> = []
    private var dirtyMemories: Set<String> = []
    private var routinesDirty = false
    private var routineMark: Int?
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var pending: Task<Void, Never>?
    private var watching: Task<Void, Never>?
    private var started = false

    init(sessions: SessionManager, memory: MemoryStore?, routines: RoutineStore, index: SpotlightIndex = .shared) {
        self.sessions = sessions
        self.memory = memory
        self.routines = routines
        self.index = index
    }

    func start() async {
        guard !started else { return }
        started = true
        await sessions.whenChanged { [weak self] id in Task { await self?.chatChanged(id) } }
        await memory?.whenChanged { [weak self] id in Task { await self?.memoryChanged(id) } }
        watching = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: .rickScheduleChanged) { await self?.routinesChanged() }
        }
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
    func routinesChanged() { routinesDirty = true; schedule() }

    func reindex(domain: String) async {
        await exclusive {
            switch domain {
            case SpotlightItem.chatDomain: await rebuild(only: .chats)
            case SpotlightItem.memoryDomain: await rebuild(only: .memories)
            default: routineMark = nil; await syncRoutines()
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
        let (chats, memories, routinesDue) = (dirtyChats, dirtyMemories, routinesDirty)
        (dirtyChats, dirtyMemories, routinesDirty) = ([], [], false)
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
        if routinesDue { await syncRoutines() }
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
            if part == .all {
                routineMark = nil
                await syncRoutines()
                await index.markBuilt(version: Self.version)
            }
        } catch { RickLog.error("Spotlight could not index: \(error.localizedDescription)") }
    }

    /// Routines are few, so a change rewrites them all, unless none differs from what is indexed.
    private func syncRoutines() async {
        do {
            let all = try await routines.list(promptsOnly: true)
            let mark = all.reduce(into: Hasher()) { $0.combine($1.id); $0.combine($1.name); $0.combine($1.prompt); $0.combine($1.lastRun?.startedAt) }.finalize()
            guard mark != routineMark else { return }
            try await index.remove(domain: SpotlightItem.routineDomain)
            try await index.upsert(all.map(SpotlightItem.routine))
            routineMark = mark
        } catch { RickLog.error("Spotlight could not index routines: \(error.localizedDescription)") }
    }
}
