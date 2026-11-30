import Foundation
import RHome

/// What Rick remembers, read only while the Memory page is open and dropped on a memory warning.
@MainActor @Observable
final class MemoryModel {
    private(set) var profile: [String] = []
    private(set) var facts: [MemoryFact] = []
    private(set) var lessons: [MemoryFact] = []
    /// How many the store holds, which is more than the lists when they hit `shownLimit`.
    private(set) var factsTotal = 0
    private(set) var lessonsTotal = 0

    @ObservationIgnored private var store: MemoryStore?
    @ObservationIgnored private var lessonStore: MemoryStore?

    /// The longest list the page holds. The store keeps the rest.
    private static let shownLimit = 500

    func attach(memory: MemoryStore, lessons: MemoryStore?) {
        store = memory
        lessonStore = lessons
    }

    /// Reads the store's files on its own actor: O(F) for F facts, newest first.
    func refresh() async {
        guard let store else { return }
        let lines = await store.profileLines()
        let all = await store.list()
        let taught = await lessonStore?.facts() ?? []
        profile = lines
        facts = Array(all.prefix(Self.shownLimit))
        lessons = Array(taught.prefix(Self.shownLimit))
        (factsTotal, lessonsTotal) = (all.count, taught.count)
    }

    func edit(_ id: String, text: String) async throws {
        guard let owner = await owner(of: id) else { return }
        _ = try await owner.revise(id: id, text: text, writer: MemoryWriter(path: .settings))
        await refresh()
    }

    /// A fact the person typed. Its source is its own words, since nothing in a chat said it.
    func add(_ text: String) async throws {
        guard let store else { return }
        try await store.remember(text, source: text, writer: MemoryWriter(path: .settings))
        await refresh()
    }

    func forget(_ id: String) async throws {
        guard let owner = await owner(of: id) else { return }
        try await owner.forget(id: id)
        await refresh()
    }

    /// A fact lives in the facts store or the lessons store, never both.
    private func owner(of id: String) async -> MemoryStore? {
        if let store, await store.fact(id: id) != nil { return store }
        return lessonStore
    }

    func updateProfile(_ line: String) async throws {
        guard let store else { return }
        try await store.updateProfile(line)
        await refresh()
    }

    func trim() {
        (profile, facts, lessons) = ([], [], [])
        (factsTotal, lessonsTotal) = (0, 0)
    }
}
