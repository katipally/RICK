import Foundation
import RApps
import RHome
import RStore

extension SpotlightItem {
    static let chatDomain = "com.katipally.rick.chat", memoryDomain = "com.katipally.rick.memory", routineDomain = "com.katipally.rick.routine", appDomain = "com.katipally.rick.app-cli"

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

    /// One result per enabled command, so a search for an app or a task finds what Rick can do there. Opening one only puts a request in the composer.
    static func commands(of map: AppMap) -> [SpotlightItem] {
        map.groups.flatMap { group in
            group.commands.filter(\.enabled).map { command in
                SpotlightItem(domain: appDomain, link: DeepLink.app(bundleID: map.bundleID, command: command.name).url, title: command.title(in: map), detail: command.summary,
                              keywords: [map.appName, group.name] + command.name.split(separator: "-").map(String.init) + map.useWhen)
            }
        }
    }
}

extension AppCommand {
    func title(in map: AppMap) -> String { "\(map.appName): \(name.replacing("-", with: " "))" }
}

/// Keeps the system search index in step with chats, memories and routines. Changes are collected for `settle` and written together, so a busy chat costs one write, not one per message.
/// The whole index is rebuilt only when it was never filled or `version` changed.
actor SpotlightSync {
    /// Bump when what is indexed, or how, changes, so the next launch rebuilds.
    static let version = Data("4".utf8)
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
    private var appMaps: [AppMap] = []
    private var appSignatures: [URL: Int] = [:]
    private var busy = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var pending: Task<Void, Never>?
    private var watching: Task<Void, Never>?
    private var stopped = false

    init(sessions: SessionManager, memory: MemoryStore?, routines: RoutineStore, index: SpotlightIndex = .shared) {
        self.sessions = sessions
        self.memory = memory
        self.routines = routines
        self.index = index
    }

    func start() async {
        await sessions.whenChanged { [weak self] id in Task { await self?.chatChanged(id) } }
        await memory?.whenChanged { [weak self] id in Task { await self?.memoryChanged(id) } }
        watching = Task { [weak self] in
            for await _ in NotificationCenter.default.notifications(named: .rickScheduleChanged) { await self?.routinesChanged() }
        }
        if await index.needsRebuild(version: Self.version) { await exclusive { await rebuild() } }
    }

    /// Stops all writing and returns once the work in flight has ended, so nothing is indexed after Rick's data is deleted.
    func stop() async {
        stopped = true
        pending?.cancel(); watching?.cancel()
        pending = nil
        (dirtyChats, dirtyMemories, routinesDirty) = ([], [], false)
        await exclusive {}
    }

    /// Runs one job at a time, in the order asked: a job that waits across an await cannot be overtaken by another that would write older data after it.
    private func exclusive(_ job: () async -> Void) async {
        if busy { await withCheckedContinuation { waiting.append($0) } } else { busy = true }
        await job()
        if waiting.isEmpty { busy = false } else { waiting.removeFirst().resume() }
    }

    private func writable() throws { if stopped { throw CancellationError() } }

    func chatChanged(_ id: String) { dirtyChats.insert(id); schedule() }
    func memoryChanged(_ id: String) { dirtyMemories.insert(id); schedule() }
    func routinesChanged() { routinesDirty = true; schedule() }

    func appsChanged(_ maps: [AppMap]) async { appMaps = maps; await exclusive { await syncApps() } }

    func reindex(domain: String) async {
        await exclusive {
            switch domain {
            case SpotlightItem.chatDomain: await rebuild(only: .chats)
            case SpotlightItem.memoryDomain: await rebuild(only: .memories)
            case SpotlightItem.appDomain: appSignatures = [:]; await syncApps()
            default: routineMark = nil; await syncRoutines()
            }
        }
    }

    private func schedule() {
        guard !stopped, pending == nil else { return }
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
        guard !stopped else { return }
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
            try writable()
            try await index.remove(links: gone)
            try writable()
            try await index.upsert(put)
        } catch where !stopped { RickLog.error("Spotlight could not update: \(error.localizedDescription)") } catch {}
        if routinesDue { await syncRoutines() }
    }

    private enum Part { case all, chats, memories }

    private func rebuild(only part: Part = .all) async {
        do {
            try writable()
            if part == .all { try await index.removeAll() }
            if part != .memories {
                try writable()
                try await index.remove(domain: SpotlightItem.chatDomain)
                var cursor: SessionManager.SegmentCursor?, seen = 0
                repeat {
                    let page = try await sessions.segments(after: cursor, limit: SpotlightIndex.pageSize, switcherOnly: true)
                    try writable()
                    try await index.upsert(page.items.compactMap(SpotlightItem.chat))
                    (cursor, seen) = (page.next, seen + page.items.count)
                } while cursor != nil && seen < Self.maxChats && !stopped
            }
            if part != .chats {
                try writable()
                try await index.remove(domain: SpotlightItem.memoryDomain)
                let facts = (await memory?.facts() ?? []).filter { !$0.origin.hasPrefix("agent:") }
                try writable()
                try await index.upsert(facts.compactMap(SpotlightItem.memory))
            }
            if part == .all {
                routineMark = nil
                appSignatures = [:]
                await syncRoutines()
                await syncApps()
                await index.markBuilt(version: Self.version)
            }
        } catch where !stopped { RickLog.error("Spotlight could not index: \(error.localizedDescription)") } catch {}
    }

    /// Routines are few, so a change rewrites them all, unless none differs from what is indexed.
    private func syncRoutines() async {
        guard !stopped else { return }
        do {
            let all = try await routines.list(promptsOnly: true)
            let mark = all.reduce(into: Hasher()) { $0.combine($1.id); $0.combine($1.name); $0.combine($1.prompt); $0.combine($1.lastRun?.startedAt) }.finalize()
            guard mark != routineMark else { return }
            try writable()
            try await index.remove(domain: SpotlightItem.routineDomain)
            try writable()
            try await index.upsert(all.map(SpotlightItem.routine))
            routineMark = mark
        } catch where !stopped { RickLog.error("Spotlight could not index routines: \(error.localizedDescription)") } catch {}
    }

    /// Writes the commands that are new or changed and removes the links that are gone. O(commands).
    private func syncApps() async {
        guard !stopped else { return }
        let items = appMaps.flatMap(SpotlightItem.commands)
        let signatures = Dictionary(items.map { ($0.link, $0.signature) }, uniquingKeysWith: { $1 })
        do {
            try writable()
            try await index.remove(links: appSignatures.keys.filter { signatures[$0] == nil })
            try writable()
            try await index.upsert(items.filter { appSignatures[$0.link] != signatures[$0.link] })
            appSignatures = signatures
        } catch where !stopped { RickLog.error("Spotlight could not index app commands: \(error.localizedDescription)") } catch {}
    }
}

extension SpotlightItem {
    /// Changes when anything the index shows for the item changes.
    var signature: Int {
        var hasher = Hasher()
        hasher.combine(title); hasher.combine(detail); hasher.combine(keywords)
        return hasher.finalize()
    }
}
