import RHome
import RMCP
import SwiftUI

@MainActor @Observable
final class LearnedModel {
    /// Rows past this many are left out, so a busy day or a long list never builds a huge view.
    static let rowLimit = 50
    /// Today's learning: one learning pass with the facts it saved that the list shows, or a single fact saved outside any pass (`pass` nil).
    struct Batch: Identifiable {
        let id: String
        let date: Date
        let pass: MemoryPass?
        let facts: [MemoryFact]
    }
    private(set) var today: [MemoryFact] = []
    private(set) var batches: [Batch] = []
    private(set) var lessons: [MemoryFact] = []
    private(set) var usage: [String: MemoryUsage] = [:]
    private(set) var skills: [LearnedSkill] = []
    private(set) var routes: [LearnedRoute] = []
    var error: String?
    /// True for the first load after the pane appears, which rescans the folders so edits made by hand show; a store's own saves keep its index current.
    var rescan = true
    private let core: RickCore

    init(core: RickCore) { self.core = core }

    func load() async {
        let memory = core.toolSystem.memory
        let start = Calendar.current.startOfDay(for: .now)
        if rescan {
            rescan = false
            await memory?.refresh()
            await core.lessons.refresh()
        }
        today = await memory?.learned(since: start) ?? []
        batches = Self.batches(today.prefix(Self.rowLimit), passes: Self.merged(await memory?.passes(since: start) ?? [], await core.lessons.passes(since: start)))
        lessons = await core.lessons.facts()
        usage = await core.lessons.usage()
        skills = await core.skillLibrary.learnedSkills()
        let saved = core.routes
        routes = await Task.detached(priority: .utility) { saved.all() }.value
    }

    /// A pass that wrote to both stores comes back from each under the same group, so the two halves become one pass. O(P log P).
    static func merged(_ facts: [MemoryPass], _ lessons: [MemoryPass]) -> [MemoryPass] {
        var byID: [String: MemoryPass] = [:]
        for pass in facts + lessons {
            guard var known = byID[pass.id] else { byID[pass.id] = pass; continue }
            known.entries += pass.entries
            known.date = max(known.date, pass.date)
            byID[pass.id] = known
        }
        return byID.values.sorted { $0.date > $1.date }
    }

    /// Each fact goes under the newest pass that touched it; passes with no shown fact (an update of an older fact, a lesson) still get a row so they can be undone.
    /// Passes come from the journal, at most `journalLimit` entries, so they need no cap of their own. O(F + J log J).
    static func batches(_ facts: ArraySlice<MemoryFact>, passes: [MemoryPass]) -> [Batch] {
        var passOf: [String: String] = [:]
        for pass in passes { for entry in pass.entries where passOf[entry.factID] == nil { passOf[entry.factID] = pass.id } }
        let grouped = Dictionary(grouping: facts) { passOf[$0.id] ?? "" }
        let loose = (grouped[""] ?? []).map { Batch(id: $0.id, date: $0.created, pass: nil, facts: [$0]) }
        let held = passes.map { Batch(id: $0.id, date: $0.date, pass: $0, facts: grouped[$0.id] ?? []) }
        return (held + loose).sorted { $0.date > $1.date }
    }

    func undoPass(_ id: String) async {
        let undone = await (core.toolSystem.memory?.undoGroup(id) ?? 0) + core.lessons.undoGroup(id)
        error = undone == 0 ? String(localized: "Nothing to undo. Everything from that pass changed since.") : nil
        core.memoryChanges += 1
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

    /// Undoes the fact's newest change, then brings back each fact that change archived into it (an update's old fact, both halves of a merge).
    /// An archive file written since that change has a newer journal entry, so the newest `index` archive files hold them all. O(J + A log A) for J journal entries and A archive files.
    func undo(_ fact: MemoryFact) async {
        await change(core.toolSystem.memory) { store in
            let journal = await store.journal()
            guard let index = journal.firstIndex(where: { $0.factID == fact.id && $0.operation != "undo" }) else { throw MemoryError.unknown(fact.id) }
            var replaced = Set(await store.archived(limit: index).filter { $0.archive?.by == fact.id }.map(\.id))
            try await store.undo(journal[index].id)
            for entry in journal[..<index] where entry.operation == "archive" && replaced.remove(entry.factID) != nil { try await store.undo(entry.id) }
        }
    }
    func forget(_ fact: MemoryFact, lesson: Bool) async { await change(lesson ? core.lessons : core.toolSystem.memory) { _ = try await $0.forget(id: fact.id) } }
    func revise(_ fact: MemoryFact, to text: String) async { await change(core.lessons) { _ = try await $0.revise(id: fact.id, text: text, writer: MemoryWriter(path: .settings)) } }

    private func change(_ store: MemoryStore?, _ work: (MemoryStore) async throws -> Void) async {
        guard let store else { return }
        do { try await work(store); error = nil } catch { self.error = error.localizedDescription }
        core.memoryChanges += 1
    }
}

extension MemoryFact {
    /// What kind of fact it is and when it holds, such as "Preference, until 2026-12-01"; nil for a plain, lasting fact.
    var kindLine: String? {
        let kindName: String? = switch kind {
        case .fact: nil
        case .preference: String(localized: "Preference")
        case .plan: String(localized: "Plan")
        case .event: String(localized: "Event")
        case .possession: String(localized: "Possession")
        }
        let parts = [kindName, on.map { String(localized: "on \($0)") }, until.map { String(localized: "until \($0)") }, status == .tentative ? String(localized: "not sure") : nil].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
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
        case .manual: String(localized: "Archived by hand")
        }
    }
}

/// Memory > What Rick learned: what Rick saved on its own today, grouped by learning pass with a way back, the rules it kept from your corrections, and the skills and routes it learned.
struct LearnedMemory: View {
    @Bindable var core: RickCore
    @State private var lazyModel: LazyModel<LearnedModel>
    @State private var routeToForget: LearnedRoute?
    @Environment(\.settingsReport) private var report
    private var model: LearnedModel { lazyModel.value }

    init(core: RickCore) {
        self.core = core
        _lazyModel = State(initialValue: LazyModel { LearnedModel(core: core) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.lg) {
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                RickSectionHeader(title: "What Rick learned")
                Text("Everything Rick picked up on its own. Undo a whole learning pass, or undo or forget one item.").settingsFootnote(.rickTextSecondary)
            }
            VStack(alignment: .leading, spacing: RickSpacing.sm) {
                RickSectionHeader(title: "Learned today (\(model.today.count))", size: .compact)
                if model.batches.isEmpty {
                    RickEmptyState(inline: core.learnAutomatically ? "Nothing yet today. When Rick picks up something lasting from your chats, it shows here and you can undo it."
                                   : "Learn automatically is off. Turn it on under Learning above, and Rick will save low-stakes facts on its own.")
                } else {
                    LazyVStack(alignment: .leading, spacing: RickSpacing.sm) {
                        ForEach(model.batches) { batch in
                            if let pass = batch.pass { PassHeader(model: model, pass: pass, shown: batch.facts.count) }
                            ForEach(batch.facts) { LearnedRow(model: model, fact: $0) }
                        }
                    }
                    if model.today.count > LearnedModel.rowLimit { Text("\((model.today.count - LearnedModel.rowLimit).formatted()) more in the list below.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
                }
            }
            VStack(alignment: .leading, spacing: RickSpacing.sm) {
                RickSectionHeader(title: "Lessons (\(model.lessons.count))", size: .compact)
                if model.lessons.isEmpty {
                    RickEmptyState(inline: !core.learnAutomatically ? "Learn automatically is off, so Rick keeps no rules from your corrections. Turn it on under Learning above."
                                   : core.selectedModel == nil ? "Lessons need a model. Pick one in Settings, Brain, and Rick will keep rules from times you correct it."
                                   : "Nothing yet. When you correct Rick, such as “next time ask first”, the rule it keeps shows here.")
                } else {
                    LazyVStack(alignment: .leading, spacing: RickSpacing.sm) {
                        ForEach(model.lessons.prefix(LearnedModel.rowLimit)) { LessonRow(model: model, lesson: $0, usage: model.usage[$0.id]) }
                    }
                    if model.lessons.count > LearnedModel.rowLimit { Text("\((model.lessons.count - LearnedModel.rowLimit).formatted()) older lessons stay in the folder.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
                }
            }
            VStack(alignment: .leading, spacing: RickSpacing.sm) {
                RickSectionHeader(title: "Learned skills (\(model.skills.count))", size: .compact)
                if model.skills.isEmpty {
                    RickEmptyState(inline: "Nothing yet. After Rick finishes a new kind of task you asked for, it may save the steps as a skill, and it shows here.")
                } else {
                    LazyVStack(alignment: .leading, spacing: RickSpacing.sm) {
                        ForEach(model.skills.prefix(LearnedModel.rowLimit)) { SkillRow(model: model, skill: $0) }
                    }
                    if model.skills.count > LearnedModel.rowLimit { Text("\((model.skills.count - LearnedModel.rowLimit).formatted()) more in Connections, Skills.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
                }
            }
            VStack(alignment: .leading, spacing: RickSpacing.sm) {
                RickSectionHeader(title: "Learned routes (\(model.routes.count))", size: .compact)
                if model.routes.isEmpty {
                    RickEmptyState(inline: "Nothing yet. After Rick finishes and checks a task in your apps, it saves the route and offers it when a similar goal comes back.")
                } else {
                    LazyVStack(alignment: .leading, spacing: RickSpacing.sm) {
                        ForEach(model.routes.prefix(LearnedModel.rowLimit)) { route in RouteRow(route: route) { routeToForget = route } }
                    }
                }
            }
        }
        .task(id: core.memoryChanges) { await model.load() }
        .onDisappear { model.rescan = true }
        .onChange(of: model.error) { if let message = model.error { report.fail(message); model.error = nil } }
        .heldConfirmationDialog("Forget this route?", item: $routeToForget) { route in
            Button("Forget route", role: .destructive) { model.forgetRoute(route) }
        } message: { route in Text("Rick will no longer offer the steps for “\(route.goal)”. This cannot be undone.") }
    }
}

/// One learning pass: when it ran, how many changes it made, and one button that undoes them all.
private struct PassHeader: View {
    let model: LearnedModel
    let pass: MemoryPass
    /// How many of its facts the list shows below this header.
    let shown: Int

    var body: some View {
        let when = pass.date.formatted(date: .omitted, time: .shortened)
        let changes = pass.entries.count
        HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
            Text(changes == 1 ? String(localized: "One change at \(when)") : String(localized: "\(changes) changes at \(when)"))
                .font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            if changes > 1 || shown == 0 {
                Button("Undo this pass") { Task { await model.undoPass(pass.id) } }.buttonStyle(.rick(.ghost, size: .compact))
                    .help("Reverses every change this pass made, unless you changed it since")
                    .accessibilityLabel("Undo the learning pass at \(when), \(changes) changes")
            }
        }
        .padding(.top, RickSpacing.xs)
        .accessibilityElement(children: .contain)
    }
}

private struct SkillRow: View {
    let model: LearnedModel
    let skill: LearnedSkill

    var body: some View {
        // Saving touches the marker too, so a read within the first minute is the save itself.
        let used = skill.lastRead > skill.saved.addingTimeInterval(60) ? String(localized: "last used \(skill.lastRead.formatted(date: .abbreviated, time: .omitted))") : String(localized: "not used yet")
        let details = [String(localized: "Saved \(skill.saved.formatted(date: .abbreviated, time: .omitted))"), used, skill.patched ? String(localized: "changed by Rick since") : nil].compactMap { $0 }
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                Text(skill.name).font(.rickRow).lineLimit(2).textSelection(.enabled)
                if !skill.description.isEmpty { Text(skill.description).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).lineLimit(4).fixedSize(horizontal: false, vertical: true) }
                if !skill.request.isEmpty { Text("From: “\(skill.request)”").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).lineLimit(3).fixedSize(horizontal: false, vertical: true) }
                Text(details.joined(separator: ", ")).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: RickSpacing.sm) {
                Spacer(minLength: 0)
                if skill.patched {
                    Button("Undo change") { Task { await model.revertSkill(skill) } }.buttonStyle(.rick(.ghost, size: .compact))
                        .help("Puts back the skill as it was before Rick last changed it").accessibilityLabel("Undo the last change to skill \(skill.name)")
                }
                Button("Forget") { Task { await model.forgetSkill(skill) } }.buttonStyle(.rick(.ghost, size: .compact))
                    .help("Moves it to Archived skills in Connections, where you can restore it").accessibilityLabel("Forget skill \(skill.name)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
    }
}

private struct RouteRow: View {
    let route: LearnedRoute
    let forget: () -> Void

    var body: some View {
        let used = route.uses == 0 ? String(localized: "not used yet") : route.uses == 1 ? String(localized: "used once") : String(localized: "used \(route.uses) times")
        let details = [route.apps.joined(separator: ", "), String(localized: "saved \(route.saved.formatted(date: .abbreviated, time: .omitted))"), used,
                       route.demoted ? String(localized: "stopped working, no longer offered") : nil].compactMap { $0 }.filter { !$0.isEmpty }
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                Text(route.goal).font(.rickRow).lineLimit(4).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                Text(details.joined(separator: ", ")).font(.rickFootnote).foregroundStyle(route.demoted ? Color.rickWarning : Color.rickTextTertiary).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: RickSpacing.sm) {
                Spacer(minLength: 0)
                Button("Forget…", action: forget).buttonStyle(.rick(.ghost, size: .compact)).accessibilityLabel("Forget route \(route.goal)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
    }
}

private struct LearnedRow: View {
    let model: LearnedModel
    let fact: MemoryFact

    var body: some View {
        let when = fact.created.formatted(date: .omitted, time: .shortened)
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                Text(fact.text).font(.rickRow).lineLimit(6).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                Text([fact.kindLine, fact.origin == "screen" ? String(localized: "From your screen, \(when)")
                      : fact.writer?.path == .retrospective ? String(localized: "Learned after a task, \(when)") : String(localized: "From chat, \(when)")].compactMap { $0 }.joined(separator: ". "))
                    .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).lineLimit(2)
            }
            HStack(spacing: RickSpacing.sm) {
                Spacer(minLength: 0)
                Button("Undo") { Task { await model.undo(fact) } }.buttonStyle(.rick(.ghost, size: .compact)).help("Reverses this save, and brings back what it replaced").accessibilityLabel("Undo learning \(fact.text)")
                Button("Forget") { Task { await model.forget(fact, lesson: false) } }.buttonStyle(.rick(.ghost, size: .compact)).help("Deletes this fact for good").accessibilityLabel("Forget \(fact.text)")
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
    }
}

private struct LessonRow: View {
    let model: LearnedModel
    let lesson: MemoryFact
    let usage: MemoryUsage?
    /// The text being edited; nil while the row only shows the lesson.
    @State private var draft: String?

    var body: some View {
        let created = lesson.created.formatted(date: .abbreviated, time: .omitted)
        let injected = usage?.injected ?? 0, misses = usage?.misses ?? 0
        let used = injected == 0 ? String(localized: "Not used yet") : injected == 1 ? String(localized: "Used once") : String(localized: "Used \(injected) times")
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                if draft != nil {
                    RickTextField("Edit this lesson", text: Binding(get: { draft ?? "" }, set: { draft = $0 }), prompt: "Lesson", lines: 1...6, writingTools: true)
                } else {
                    Text(lesson.text).font(.rickRow).lineLimit(6).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                if !lesson.source.isEmpty { Text("You said: “\(lesson.source)”").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).lineLimit(2) }
                if let did = lesson.did, !did.isEmpty { Text("After Rick: “\(did)”").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).fixedSize(horizontal: false, vertical: true) }
                Text(lesson.writer?.path == .retrospective ? String(localized: "Learned after a task, \(created)") : String(localized: "From a correction, \(created)"))
                    .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).fixedSize(horizontal: false, vertical: true)
                Text(misses == 0 ? used : String(localized: "\(used), you corrected Rick after \(misses)")).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: RickSpacing.sm) {
                Spacer(minLength: 0)
                if draft == nil {
                    Button("Edit") { draft = lesson.text }.buttonStyle(.rick(.ghost, size: .compact)).accessibilityLabel("Edit this lesson")
                    Button("Forget") { Task { await model.forget(lesson, lesson: true) } }.buttonStyle(.rick(.ghost, size: .compact)).accessibilityLabel("Forget this lesson")
                } else {
                    Button("Cancel") { draft = nil }.buttonStyle(.rick(.ghost, size: .compact))
                    Button("Save") {
                        let text = draft ?? ""
                        draft = nil
                        Task { await model.revise(lesson, to: text) }
                    }
                    .buttonStyle(.rick(.secondary, size: .compact))
                    .disabled(draft?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
    }
}
