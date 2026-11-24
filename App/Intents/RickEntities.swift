import AppIntents
import CoreSpotlight
import RHome
import RStore

extension SessionManager.SegmentSummary {
    /// The chat's name as History shows it, cut to a length one row can hold.
    var displayTitle: String { String((title ?? (preview.isEmpty ? String(localized: "Conversation") : preview)).prefix(120)) }
}

struct ChatEntity: IndexedEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Chat"
    static let defaultQuery = ChatEntityQuery()

    let id: String
    @Property(title: "Title") var title: String
    @Property(title: "Last Active") var lastActive: Date

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)") }

    init(_ summary: SessionManager.SegmentSummary) {
        id = summary.id
        title = summary.displayTitle
        lastActive = summary.lastActivityAt
    }
}

struct ChatEntityQuery: EntityStringQuery, IndexedEntityQuery {
    static let listed = 10, found = 20, titleScan = 100

    func entities(for identifiers: [String]) async throws -> [ChatEntity] {
        let sessions = try await RickRuntime.shared.sessions()
        var chats: [ChatEntity] = []
        for id in identifiers { if let summary = await sessions.segment(id) { chats.append(ChatEntity(summary)) } }
        return chats
    }

    func suggestedEntities() async throws -> [ChatEntity] { try await Self.recent(in: RickRuntime.shared.sessions()) }
    func entities(matching string: String) async throws -> [ChatEntity] { try await Self.find(string, in: RickRuntime.shared.sessions()) }

    static func recent(in sessions: SessionManager) async throws -> [ChatEntity] {
        try await sessions.segments(limit: listed, switcherOnly: true).items.map(ChatEntity.init)
    }

    /// Chats whose messages hold every word, then the newest ones whose name has the text, without repeats.
    static func find(_ text: String, in sessions: SessionManager) async throws -> [ChatEntity] {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return try await recent(in: sessions) }
        let said = try await sessions.search(text, limit: found).hits.map(\.summary)
        let named = try await sessions.segments(limit: titleScan, switcherOnly: true).items.filter { $0.displayTitle.localizedStandardContains(text) }
        var seen: Set<String> = []
        return (said + named).filter { seen.insert($0.id).inserted }.prefix(found).map(ChatEntity.init)
    }

    func reindexEntities(for identifiers: [String], indexDescription: CSSearchableIndexDescription) async throws {
        let spotlight = try await RickRuntime.shared.spotlight()
        for id in identifiers { await spotlight.chatChanged(id) }
    }

    func reindexAllEntities(indexDescription: CSSearchableIndexDescription) async throws {
        try await RickRuntime.shared.spotlight().reindex(domain: SpotlightItem.chatDomain)
    }
}

struct MemoryEntity: IndexedEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Memory"
    static let defaultQuery = MemoryEntityQuery()

    let id: String
    @Property(title: "Text") var text: String

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(text)") }

    init(_ fact: MemoryFact) {
        id = fact.id
        text = fact.text
    }
}

struct MemoryEntityQuery: EntityStringQuery, IndexedEntityQuery {
    static let listed = 10, found = 20

    func entities(for identifiers: [String]) async throws -> [MemoryEntity] {
        guard let memory = try await RickRuntime.shared.memory() else { return [] }
        var facts: [MemoryEntity] = []
        for id in identifiers { if let fact = await memory.fact(id: id) { facts.append(MemoryEntity(fact)) } }
        return facts
    }

    func suggestedEntities() async throws -> [MemoryEntity] { try await Self.recent(in: RickRuntime.shared.memory()) }
    func entities(matching string: String) async throws -> [MemoryEntity] { try await Self.find(string, in: RickRuntime.shared.memory()) }

    static func recent(in memory: MemoryStore?) async -> [MemoryEntity] {
        await memory?.facts().prefix(listed).map(MemoryEntity.init) ?? []
    }

    /// By shared words and by meaning, best first.
    static func find(_ text: String, in memory: MemoryStore?) async -> [MemoryEntity] {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return await recent(in: memory) }
        return await memory?.search(text, limit: found).map(MemoryEntity.init) ?? []
    }

    func reindexEntities(for identifiers: [String], indexDescription: CSSearchableIndexDescription) async throws {
        let spotlight = try await RickRuntime.shared.spotlight()
        for id in identifiers { await spotlight.memoryChanged(id) }
    }

    func reindexAllEntities(indexDescription: CSSearchableIndexDescription) async throws {
        try await RickRuntime.shared.spotlight().reindex(domain: SpotlightItem.memoryDomain)
    }
}

struct RoutineEntity: IndexedEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Routine"
    static let defaultQuery = RoutineEntityQuery()

    let id: String
    @Property(title: "Name") var name: String
    @Property(title: "Prompt") var prompt: String

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(name)", subtitle: "\(prompt)") }

    init(_ routine: Routine) {
        id = routine.id
        name = routine.name
        prompt = SecretGuard.looksSecret(routine.prompt) ? "" : routine.prompt
    }
}

struct RoutineEntityQuery: EntityStringQuery, IndexedEntityQuery {
    func entities(for identifiers: [String]) async throws -> [RoutineEntity] {
        let wanted = Set(identifiers)
        return try await RickRuntime.shared.routines().list(promptsOnly: true).filter { wanted.contains($0.id) }.map(RoutineEntity.init)
    }

    func suggestedEntities() async throws -> [RoutineEntity] { try await RickRuntime.shared.routines().list(promptsOnly: true).map(RoutineEntity.init) }
    func entities(matching string: String) async throws -> [RoutineEntity] { try await Self.find(string, in: RickRuntime.shared.routines()) }

    static func find(_ text: String, in routines: RoutineStore) async throws -> [RoutineEntity] {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return try await routines.list(promptsOnly: true).filter { text.isEmpty || $0.name.localizedStandardContains(text) || $0.prompt.localizedStandardContains(text) }.map(RoutineEntity.init)
    }

    func reindexEntities(for identifiers: [String], indexDescription: CSSearchableIndexDescription) async throws {
        try await RickRuntime.shared.spotlight().reindex(domain: SpotlightItem.routineDomain)
    }

    func reindexAllEntities(indexDescription: CSSearchableIndexDescription) async throws {
        try await RickRuntime.shared.spotlight().reindex(domain: SpotlightItem.routineDomain)
    }
}

extension RickRuntime {
    func sessions() async throws -> SessionManager { try await ready().chat.sessions }
    func memory() async throws -> MemoryStore? { try await ready().core.toolSystem.memory }
    func routines() async throws -> RoutineStore { try await ready().core.routineStore }
    func spotlight() async throws -> SpotlightSync { try await ready().spotlight }
}
