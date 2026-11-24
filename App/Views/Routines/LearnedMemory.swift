import RHome
import SwiftUI

@MainActor @Observable
final class LearnedModel {
    /// Rows past this many are left out, so a busy day or a long list never builds a huge view.
    static let rowLimit = 50
    private(set) var today: [MemoryFact] = []
    private(set) var lessons: [MemoryFact] = []
    var error: String?
    private let core: RickCore

    init(core: RickCore) { self.core = core }

    func load() async {
        await core.toolSystem.memory?.refresh()
        await core.lessons.refresh()
        today = await core.toolSystem.memory?.learned(since: Calendar.current.startOfDay(for: .now)) ?? []
        lessons = await core.lessons.facts()
    }

    func undo(_ fact: MemoryFact) async { await change(core.toolSystem.memory) { try await $0.undoChange(to: fact.id) } }
    func forget(_ fact: MemoryFact, lesson: Bool) async { await change(lesson ? core.lessons : core.toolSystem.memory) { _ = try await $0.forget(id: fact.id) } }
    func revise(_ fact: MemoryFact, to text: String) async { await change(core.lessons) { _ = try await $0.revise(id: fact.id, text: text) } }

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

/// Memory > Learned today and Lessons: what Rick saved on its own, with a way back, and the rules it kept from your corrections.
struct LearnedMemory: View {
    @Bindable var core: RickCore
    @State private var lazyModel: LazyModel<LearnedModel>
    @Environment(\.settingsReport) private var report
    private var model: LearnedModel { lazyModel.value }

    init(core: RickCore) {
        self.core = core
        _lazyModel = State(initialValue: LazyModel { LearnedModel(core: core) })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.lg) {
            VStack(alignment: .leading, spacing: RickSpacing.sm) {
                RickSectionHeader(title: "Learned today (\(model.today.count))")
                if model.today.isEmpty {
                    Text(core.learnAutomatically ? "Nothing yet today. When Rick picks up something lasting from your chats, it shows here and you can undo it."
                         : "Learn automatically is off. Turn it on in Settings, General, and Rick will save low-stakes facts on its own.")
                        .font(.rickCaption).foregroundStyle(Color.rickTextTertiary).fixedSize(horizontal: false, vertical: true)
                } else {
                    LazyVStack(alignment: .leading, spacing: RickSpacing.sm) {
                        ForEach(model.today.prefix(LearnedModel.rowLimit)) { LearnedRow(model: model, fact: $0) }
                    }
                    if model.today.count > LearnedModel.rowLimit { Text("\((model.today.count - LearnedModel.rowLimit).formatted()) more in the list below.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
                }
            }
            VStack(alignment: .leading, spacing: RickSpacing.sm) {
                RickSectionHeader(title: "Lessons (\(model.lessons.count))")
                if model.lessons.isEmpty {
                    Text(!core.learnAutomatically ? "Learn automatically is off, so Rick keeps no rules from your corrections. Turn it on in Settings, General."
                         : core.selectedModel == nil ? "Lessons need a model. Pick one in Settings, Brain, and Rick will keep rules from times you correct it."
                         : "Nothing yet. When you correct Rick, such as “next time ask first”, the rule it keeps shows here.")
                        .font(.rickCaption).foregroundStyle(Color.rickTextTertiary).fixedSize(horizontal: false, vertical: true)
                } else {
                    LazyVStack(alignment: .leading, spacing: RickSpacing.sm) {
                        ForEach(model.lessons.prefix(LearnedModel.rowLimit)) { LessonRow(model: model, lesson: $0) }
                    }
                    if model.lessons.count > LearnedModel.rowLimit { Text("\((model.lessons.count - LearnedModel.rowLimit).formatted()) older lessons stay in the folder.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
                }
            }
        }
        .task(id: core.memoryChanges) { await model.load() }
        .onChange(of: model.error) { if let message = model.error { report.fail(message); model.error = nil } }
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
                Text([fact.kindLine, fact.origin == "screen" ? String(localized: "From your screen, \(when)") : String(localized: "From chat, \(when)")].compactMap { $0 }.joined(separator: ". "))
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
    /// The text being edited; nil while the row only shows the lesson.
    @State private var draft: String?

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                if draft != nil {
                    RickTextField("Edit this lesson", text: Binding(get: { draft ?? "" }, set: { draft = $0 }), prompt: "Lesson", lines: 1...6, writingTools: true)
                } else {
                    Text(lesson.text).font(.rickRow).lineLimit(6).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                }
                if !lesson.source.isEmpty { Text("You said: “\(lesson.source)”").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).lineLimit(2) }
                Text("From a correction, \(lesson.created.formatted(date: .abbreviated, time: .omitted))").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).lineLimit(1)
            }
            HStack(spacing: RickSpacing.sm) {
                Spacer(minLength: 0)
                if draft == nil {
                    Button("Edit") { draft = lesson.text }.buttonStyle(.rick(.ghost, size: .compact))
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
