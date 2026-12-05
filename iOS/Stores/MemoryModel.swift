import Foundation
import RChat
import RHome

/// What Rick remembers, read only while the Memory page is open and dropped on a memory warning: what is always in mind, everything else, recent changes, lessons, and how learning is going.
@MainActor @Observable
final class MemoryModel {
    private(set) var profile: [String] = []
    private(set) var mind = MemoryCore()
    /// Every fact the store lists, newest first. The page's `List` draws only the rows on screen, so thousands stay cheap and search covers them all.
    private(set) var facts: [MemoryFact] = []
    private(set) var lessons: [MemoryFact] = []
    /// Newest first, undos left out.
    private(set) var changes: [MemoryJournalEntry] = []
    /// The ids of the changes Undo can take back.
    private(set) var undoable: Set<String> = []
    /// The ids of the changes an undo of their fact took back since.
    private(set) var undone: Set<String> = []
    /// Nil until the learner reports, and on a phone that never learns on its own it stays idle.
    private(set) var learner: LearnerState?
    /// Moves once after a burst of writes by sync, the learner or an edit, so an open page reads again with everything in.
    private(set) var revision = 0

    @ObservationIgnored private var store: MemoryStore?
    @ObservationIgnored private var lessonStore: MemoryStore?
    @ObservationIgnored private var settings: ConfigFile<RickSettings>?
    @ObservationIgnored private var reader: MemoryLearner?
    @ObservationIgnored private var signalPending = false

    private static let changesShown = 20

    func attach(memory: MemoryStore, lessons: MemoryStore?, settings: ConfigFile<RickSettings>, learner: MemoryLearner) {
        store = memory
        lessonStore = lessons
        self.settings = settings
        reader = learner
        let changed: @Sendable (String) -> Void = { [weak self] _ in Task { @MainActor in self?.signalChange() } }
        Task {
            await memory.whenChanged(changed)
            await lessons?.whenChanged(changed)
        }
    }

    private func signalChange() {
        guard !signalPending else { return }
        signalPending = true
        Task {
            try? await Task.sleep(for: .milliseconds(150))
            signalPending = false
            revision += 1
        }
    }

    /// Reads the store's files on its own actor: O(F log F) for F facts, at most `MemoryStore.scanLimit`.
    func refresh() async {
        guard let store else { return }
        let lines = await store.profileLines()
        let all = await store.list()
        let core = await store.core(instructions: settings?.value.customInstructions ?? "", limit: MemoryStore.alwaysOnCeiling)
        let journal = await store.journal(limit: Self.changesShown)
        let taught = await lessonStore?.facts() ?? []
        profile = lines
        mind = core
        facts = all
        lessons = taught
        // Undo takes back a fact's newest change (`undoChange`), so only that row offers it; an undo counts as one, a move out of mind does not. O(J).
        var seen = Set<String>()
        undoable = Set(journal.compactMap { entry in entry.operation != "move_out" && seen.insert(entry.factID).inserted && entry.operation != "undo" ? entry.id : nil })
        var undoing = Set<String>()
        undone = Set(journal.compactMap { entry in
            if entry.operation == "undo" { undoing.insert(entry.factID); return nil }
            return entry.operation != "move_out" && undoing.remove(entry.factID) != nil ? entry.id : nil
        })
        changes = journal.filter { $0.operation != "undo" }
    }

    /// Follows the learner's state while the page is open.
    func followLearner() async {
        guard let reader else { return }
        for await state in reader.states { learner = state }
    }

    func retryLearning() async {
        await reader?.retry()
        await refresh()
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

    func pin(_ id: String, _ on: Bool) async throws {
        guard let store else { return }
        _ = try await store.pin(id: id, on)
        await refresh()
    }

    func forget(_ id: String, reason: String = "") async throws {
        guard let owner = await owner(of: id) else { return }
        try await owner.forget(id: id, reason: reason, device: "iPhone")
        await refresh()
    }

    func undo(_ entry: MemoryJournalEntry) async throws {
        guard let store else { return }
        try await store.undoChange(to: entry.factID)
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

    /// The profile as the edited `Label: value` lines (a label left out is removed, a new or changed line set) and how Rick should work, which syncs to the Mac, when it changed.
    /// A line without a label, or instructions past their share of About you, stop the save before anything is written. O(P²) for P profile lines, at most about 60.
    func saveAboutYou(profile: String, instructions: String) async throws {
        guard let store else { return }
        let wanted = profile.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let label = { (line: String) in line.firstIndex(of: ":").map { line[..<$0].trimmingCharacters(in: .whitespaces).lowercased() } }
        guard wanted.allSatisfy({ label($0)?.isEmpty == false }) else { throw MemoryError.profileLine }
        let limit = Self.aboutYouLimit - MemoryStore.profileLimit
        guard instructions.count <= limit else { throw MemoryError.tooLong(limit) }
        let old = await store.profileLines()
        for line in old where label(line).map({ kept in !wanted.contains { label($0) == kept } }) ?? false { try await store.updateProfile(String(line.prefix { $0 != ":" }) + ":") }
        for line in wanted where !old.contains(line) { try await store.updateProfile(line) }
        if instructions != settings?.value.customInstructions { try settings?.update { $0.customInstructions = instructions } }
        await refresh()
    }

    /// About you is the profile and how Rick should work together, as on the Mac.
    static let aboutYouLimit = 4_000

    func trim() {
        (profile, facts, lessons, changes, undoable, undone, mind) = ([], [], [], [], [], [], MemoryCore())
    }
}
