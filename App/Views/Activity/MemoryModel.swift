import Foundation
import RChat
import RHome
import RMCP

/// Everything the Memory segment shows: what is always in mind, everything else Rick knows, what changed lately with a way back, lessons, learned skills and routes, and how learning is going.
@MainActor @Observable
final class MemoryModel {
    /// About you is the profile and the custom instructions together; each keeps its own 2,000.
    static let aboutYouLimit = 4_000
    static let instructionsLimit = aboutYouLimit - MemoryStore.profileLimit
    /// Journal entries read for Recent changes. Older ones stay in the journal.
    static let changesRead = 40
    /// Rows past this many are reached in the folder or in Connections, Skills.
    static let rowLimit = 50

    /// One row of Recent changes: a single change, or a whole learning pass.
    struct Change: Identifiable, Equatable {
        enum Undo: Equatable { case fact(String), pass(String) }
        let id: String
        let date: Date
        let title: String
        /// Nil when the change cannot be taken back here: a move out of mind, a change already undone, or an older change to a fact that changed again since.
        let undo: Undo?
        /// A single change that an undo took back since.
        var undone = false
    }

    private(set) var mind = MemoryCore()
    /// Every saved fact, newest first.
    private(set) var facts: [MemoryFact] = []
    private(set) var letGo: [MemoryFact] = []
    private(set) var changes: [Change] = []
    private(set) var lessons: [MemoryFact] = []
    private(set) var usage: [String: MemoryUsage] = [:]
    private(set) var skills: [LearnedSkill] = []
    private(set) var routes: [LearnedRoute] = []
    private(set) var learner: LearnerState?
    private(set) var loaded = false
    var error: String?
    /// True for the first load after the pane appears, which rescans the folders so edits made by hand show; a store's own saves keep its index current.
    var rescan = true
    private let core: RickCore
    private var store: MemoryStore? { core.toolSystem.memory }

    init(core: RickCore) { self.core = core }

    var hasStore: Bool { store != nil }
    /// Nothing to export or forget.
    var isEmpty: Bool { facts.isEmpty && letGo.isEmpty && lessons.isEmpty && mind.aboutYou.isEmpty }
    var aboutYouUsed: Int { mind.aboutYou.count + mind.howRickWorks.count }
    /// What the facts in mind take, each as its line in the prompt. O(F).
    var factsUsed: Int { mind.facts.reduce(0) { $0 + $1.labeled.count + 3 } }

    func load() async {
        if rescan {
            rescan = false
            await store?.refresh()
            await core.lessons.refresh()
        }
        if let store {
            mind = await store.core(instructions: core.customInstructions, limit: MemoryStore.alwaysOnCeiling)
            facts = await store.facts()
            letGo = await store.archived()
            changes = Self.changes(await store.journal(limit: Self.changesRead), lessons: await core.lessons.journal(limit: Self.changesRead))
        }
        lessons = await core.lessons.facts()
        usage = await core.lessons.usage()
        skills = await core.skillLibrary.learnedSkills()
        let saved = core.routes
        routes = await Task.detached(priority: .utility) { saved.all() }.value
        loaded = true
    }

    /// Follows the learner's state while the pane is on screen.
    func followLearner() async {
        guard let learner = core.memoryPass?.learner else { return }
        for await state in learner.states { self.learner = state }
    }

    func retryLearning() async { await core.memoryPass?.learner?.retry() }

    /// Learning reads chats while either switch is on, so both move together here.
    func setLearning(_ on: Bool) {
        do {
            try core.setMemorySuggestions(on)
            try core.setLearnAutomatically(on)
        } catch { self.error = error.localizedDescription }
    }

    /// Facts whose text or quote holds `query`, ignoring case, in their order. O(F).
    static func matching(_ facts: [MemoryFact], _ query: String) -> [MemoryFact] {
        let wanted = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return wanted.isEmpty ? facts : facts.filter { $0.text.localizedCaseInsensitiveContains(wanted) || $0.source.localizedCaseInsensitiveContains(wanted) }
    }

    /// Journal entries newest first become rows: a learning pass's entries, from both stores, fold into one row at its newest entry; a single change gets Undo only while it is the newest
    /// change to its fact that `undoChange` would take back (an undo counts as one, a move out of mind does not), and reads as undone when an undo of its fact followed it. O(J log J).
    static func changes(_ entries: [MemoryJournalEntry], lessons: [MemoryJournalEntry]) -> [Change] {
        var rows: [Change] = [], passes: [String: [MemoryJournalEntry]] = [:], seen = Set<String>(), undoing = Set<String>()
        for entry in (entries + lessons.filter { $0.group != nil }).sorted(by: { $0.id > $1.id }) {
            let newest = entry.operation != "move_out" && seen.insert(entry.factID).inserted
            guard entry.operation != "undo" else { undoing.insert(entry.factID); continue }
            let undone = entry.operation != "move_out" && undoing.remove(entry.factID) != nil
            if let group = entry.group {
                if passes[group] == nil { rows.append(Change(id: group, date: entry.date, title: "", undo: .pass(group))) }
                passes[group, default: []].append(entry)
            } else {
                rows.append(Change(id: entry.id, date: entry.date, title: title(entry), undo: newest ? .fact(entry.factID) : nil, undone: undone))
            }
        }
        return rows.map { row in
            guard case .pass(let group) = row.undo, let held = passes[group] else { return row }
            let when = row.date.formatted(date: .omitted, time: .shortened)
            return Change(id: row.id, date: row.date, title: held.count == 1 ? title(held[0]) : String(localized: "\(held.count) changes at \(when)"), undo: row.undo)
        }
    }

    private static func title(_ entry: MemoryJournalEntry) -> String {
        let text = entry.factID == MemoryStore.profileID ? String(localized: "About you") : body(entry.after).isEmpty ? body(entry.before) : body(entry.after)
        switch entry.operation {
        case "remember": return String(localized: "Saved “\(text)”")
        case "pin": return field("pinned", in: entry.after) == "true" ? String(localized: "Pinned “\(text)”") : String(localized: "Unpinned “\(text)”")
        case "forget": return String(localized: "Forgot “\(text)”")
        case "archive":
            let reason = field("reason", in: entry.archived).flatMap(MemoryArchiveReason.init(rawValue:))
            return reason.map { String(localized: "Let go “\(text)”: \($0.label)") } ?? String(localized: "Let go “\(text)”")
        case "restore": return String(localized: "Brought back “\(text)”")
        case "move_out": return String(localized: "Moved out of mind: “\(text)”")
        default: return String(localized: "Changed “\(text)”")
        }
    }

    /// A fact file's text without its front matter; empty for a tombstone or no file.
    private static func body(_ file: String?) -> String {
        guard let file else { return "" }
        let text = file.hasPrefix("---\n") ? file.range(of: "\n---\n").map { String(file[$0.upperBound...]) } ?? "" : file
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// One front matter value, unquoted.
    private static func field(_ key: String, in file: String?) -> String? {
        guard let file, file.hasPrefix("---\n") else { return nil }
        return file.split(separator: "\n").dropFirst().prefix { $0 != "---" }.first { $0.hasPrefix(key + ": ") }
            .map { $0.dropFirst(key.count + 2).trimmingCharacters(in: CharacterSet(charactersIn: "\" ")) }
    }

    func undo(_ row: Change) async {
        switch row.undo {
        case .fact(let id): await change(store) { try await $0.undoChange(to: id) }
        case .pass(let group):
            let undone = await (store?.undoGroup(group) ?? 0) + core.lessons.undoGroup(group)
            error = undone == 0 ? String(localized: "Nothing to undo. Everything from that pass changed since.") : nil
        case nil: break
        }
    }

    func pin(_ fact: MemoryFact, _ on: Bool) async { await change(store) { _ = try await $0.pin(id: fact.id, on) } }
    func forget(_ fact: MemoryFact, reason: String) async { await change(store) { _ = try await $0.forget(id: fact.id, reason: reason, device: "Mac") } }
    func forgetLesson(_ lesson: MemoryFact) async { await change(core.lessons) { _ = try await $0.forget(id: lesson.id, device: "Mac") } }
    func restore(_ fact: MemoryFact) async { await change(store) { _ = try await $0.restore(id: fact.id) } }

    /// Saved as written by the person, so no background pass changes it afterwards (`isProtected`).
    func revise(_ fact: MemoryFact, to text: String, lesson: Bool = false) async {
        await change(lesson ? core.lessons : store) { _ = try await $0.revise(id: fact.id, text: text, writer: MemoryWriter(path: .settings)) }
    }

    /// Writes the profile as the edited `Label: value` lines (a label left out is removed, a new or changed line set) and the instructions when they changed.
    /// A line without a label stops the save before anything is written. O(P²) for P profile lines, at most about 60.
    func saveAboutYou(profile: String, instructions: String) async {
        await change(store) { store in
            let wanted = profile.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            let label = { (line: String) in line.firstIndex(of: ":").map { line[..<$0].trimmingCharacters(in: .whitespaces).lowercased() } }
            guard wanted.allSatisfy({ label($0)?.isEmpty == false }) else { throw MemoryError.profileLine }
            let old = await store.profileLines()
            for line in old where label(line).map({ kept in !wanted.contains { label($0) == kept } }) ?? false { try await store.updateProfile(String(line.prefix { $0 != ":" }) + ":") }
            for line in wanted where !old.contains(line) { try await store.updateProfile(line) }
            if instructions != core.customInstructions {
                try await core.setInstructions(instructions)
                core.memoryChanges += 1
            }
        }
    }

    /// Tombstones both stores, so the other devices let go too. No undo: the journal goes with them.
    func forgetAll() async {
        await change(store) { store in
            _ = try await store.forgetAll(device: "Mac")
            _ = try await core.lessons.forgetAll(device: "Mac")
        }
    }

    func revertSkill(_ skill: LearnedSkill) async { await changeSkills { try await $0.revertLearned(name: skill.name) } }
    func forgetSkill(_ skill: LearnedSkill) async { await changeSkills { try await $0.archiveLearned(name: skill.name) } }

    func forgetRoute(_ route: LearnedRoute) {
        core.routes.remove(id: route.id)
        routes = core.routes.all()
    }

    private func changeSkills(_ work: (SkillLibrary) async throws -> Void) async {
        do { try await work(core.skillLibrary); error = nil } catch { self.error = error.localizedDescription }
        await core.refreshSkills()
        skills = await core.skillLibrary.learnedSkills()
    }

    private func change(_ store: MemoryStore?, _ work: (MemoryStore) async throws -> Void) async {
        guard let store else { return }
        do { try await work(store); error = nil } catch { self.error = error.localizedDescription }
    }

    /// The export reads every let-go file, not just the ones the list shows, and the profile lines that Forget all also deletes.
    func exportText() async -> String {
        Self.exported(await store?.facts() ?? [], lessons: await core.lessons.facts(), letGo: await store?.archived(limit: .max) ?? [], profile: await store?.profileLines() ?? [])
    }

    /// "## About you" first when it holds any lines (the facts then go under "## Memories"), then every fact as a Markdown list, newest first as the store lists them, with the words that led to it,
    /// then "## Lessons" and "## Let go" when they hold any. O(total text).
    static func exported(_ facts: [MemoryFact], lessons: [MemoryFact] = [], letGo: [MemoryFact] = [], profile: [String] = []) -> String {
        func indented(_ text: String) -> String { text.split(separator: "\n", omittingEmptySubsequences: false).joined(separator: "\n  ") }
        func day(_ date: Date) -> String { date.formatted(.iso8601.year().month().day()) }
        func item(_ fact: MemoryFact) -> String {
            var line = "- " + indented(fact.text) + "\n  Saved " + day(fact.created)
            if !fact.source.isEmpty { line += ". You said: " + indented(fact.source) }
            if let did = fact.did { line += "\n  After Rick: " + indented(did) }
            if let gone = fact.archive { line += "\n  Let go " + day(gone.date) + ": " + gone.reason.label }
            return line
        }
        func block(_ title: String?, _ facts: [MemoryFact]) -> String? {
            facts.isEmpty ? nil : (title.map { "## \($0)\n\n" } ?? "") + facts.map(item).joined(separator: "\n") + "\n"
        }
        let about = profile.isEmpty ? nil : "## About you\n\n" + profile.map { "- " + $0 + "\n" }.joined()
        let blocks = [about, block(about == nil ? nil : "Memories", facts), block("Lessons", lessons), block("Let go", letGo)].compactMap { $0 }
        return "# What Rick remembers\n\n" + (blocks.isEmpty ? "Nothing yet.\n" : blocks.joined(separator: "\n"))
    }
}

extension MemoryArchiveReason {
    var label: String {
        switch self {
        case .superseded: String(localized: "Replaced by a newer fact")
        case .merged: String(localized: "Merged into another")
        case .duplicate: String(localized: "Duplicate of another")
        case .expired: String(localized: "Expired")
        case .stale: String(localized: "Not mentioned again")
        case .contradicted: String(localized: "No longer true")
        case .manual: String(localized: "Let go by hand")
        }
    }
}

extension MemoryStatus {
    var label: String {
        switch self {
        case .tentative: String(localized: "tentative")
        case .learned: String(localized: "learned")
        case .confirmed: String(localized: "confirmed")
        }
    }
}

extension MemorySource {
    var label: String {
        switch self {
        case .you: String(localized: "You wrote")
        case .learned: String(localized: "Learned")
        case .outside: String(localized: "Outside content")
        }
    }
}
