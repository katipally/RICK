import RDesign
import RStore
import SwiftUI

/// What the person is working toward, each with its progress, next step and deadline. A row opens the goal; swipe to finish or pause it. Goals are made by telling Rick.
struct GoalsScreen: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let goals = app.goals
        ZStack {
            Color.rickSolid.ignoresSafeArea()
            if goals.open.isEmpty, goals.finished.isEmpty {
                if goals.loaded {
                    RickEmptyState(symbol: "target", title: "No goals yet", message: "Tell Rick “make this a goal”. Rick can then check in on it.").ignoresSafeArea(edges: .top)
                } else {
                    ProgressView()
                }
            } else {
                List {
                    if let failure = goals.failure {
                        Label { Text(verbatim: failure) } icon: { Image(systemName: RickTone.error.symbol) }
                            .font(.rickCaption)
                            .foregroundStyle(Color.rickError)
                            .listRowBackground(Color.rickError.opacity(RickOpacity.wash))
                    }
                    section("Goals", goals.open)
                    section("Done", goals.finished)
                }
                .listStyle(.insetGrouped)
                .scrollContentBackground(.hidden)
                .readableColumn()
            }
        }
        .navigationTitle("Goals")
        .navigationBarTitleDisplayMode(.large)
        .task { await goals.refresh() }
    }

    @ViewBuilder
    private func section(_ title: LocalizedStringKey, _ goals: [Goal]) -> some View {
        if !goals.isEmpty {
            Section { ForEach(goals) { GoalRow(goal: $0) } } header: { RickSectionHeader(title: title).textCase(nil) }
                .listRowBackground(Color.rickSurface)
        }
    }
}

private struct GoalRow: View {
    let goal: Goal
    @Environment(AppModel.self) private var app
    @State private var confirmingDelete = false

    var body: some View {
        NavigationLink(value: AppModel.PanelPage.goal(goal.id)) {
            HStack(spacing: RickSpacing.md) {
                RickProgressRing(value: goal.progress, tone: goal.status == .done ? .success : .accent)
                VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                    Text(verbatim: goal.title).font(.rickRowEmphasis).foregroundStyle(Color.rickTextPrimary).multilineTextAlignment(.leading)
                    if let line = goal.summaryLine { Text(verbatim: line).font(.rickCaption).foregroundStyle(Color.rickTextSecondary).multilineTextAlignment(.leading) }
                    GoalTags(goal: goal)
                }
            }
            .frame(minHeight: RickSize.hitTarget)
        }
        .swipeActions(edge: .trailing) {
            if goal.status == .done {
                Button("Reopen", systemImage: "arrow.uturn.backward") { app.choose { Task { await app.goals.setStatus(goal, .active) } } }.tint(Color.rickAccent)
            } else {
                Button("Done", systemImage: "checkmark") { app.choose { Task { await app.goals.setStatus(goal, .done) } } }.tint(Color.rickSuccess)
                Button(goal.status == .paused ? "Resume" : "Pause", systemImage: goal.status == .paused ? "play" : "pause") {
                    app.choose { Task { await app.goals.setStatus(goal, goal.status == .paused ? .active : .paused) } }
                }
                .tint(Color.rickWarning)
            }
        }
        .contextMenu { GoalActions(goal: goal, confirmingDelete: $confirmingDelete) }
        .confirmingDelete(of: goal, isPresented: $confirmingDelete)
    }
}

/// The deadline and a waiting plan change, as tags under a goal's title.
private struct GoalTags: View {
    let goal: Goal

    var body: some View {
        let deadline = goal.deadlineLabel(now: .now)
        if deadline != nil || goal.proposal != nil {
            HStack(spacing: RickSpacing.xs) {
                if let deadline { RickTag(deadline, tone: goal.deadline(now: .now).tone) }
                if goal.proposal != nil { RickTag(String(localized: "Change waiting"), tone: .accent) }
            }
        }
    }
}

/// What a context menu offers for a goal: finish or reopen it, pause or resume it, or delete it.
private struct GoalActions: View {
    let goal: Goal
    @Binding var confirmingDelete: Bool
    @Environment(AppModel.self) private var app

    var body: some View {
        if goal.status == .done {
            Button("Reopen", systemImage: "arrow.uturn.backward") { app.choose { Task { await app.goals.setStatus(goal, .active) } } }
        } else {
            Button("Done", systemImage: "checkmark") { app.choose { Task { await app.goals.setStatus(goal, .done) } } }
            Button(goal.status == .paused ? "Resume" : "Pause", systemImage: goal.status == .paused ? "play" : "pause") {
                app.choose { Task { await app.goals.setStatus(goal, goal.status == .paused ? .active : .paused) } }
            }
        }
        Button("Delete", systemImage: "trash", role: .destructive) { app.choose { confirmingDelete = true } }
    }
}

private extension View {
    /// Deleting a goal reaches every device, so it asks first.
    func confirmingDelete(of goal: Goal, isPresented: Binding<Bool>) -> some View {
        modifier(DeleteGoalDialog(goal: goal, isPresented: isPresented))
    }
}

private struct DeleteGoalDialog: ViewModifier {
    let goal: Goal
    @Binding var isPresented: Bool
    @Environment(AppModel.self) private var app

    func body(content: Content) -> some View {
        content.confirmationDialog("Delete this goal?", isPresented: $isPresented, titleVisibility: .visible) {
            Button("Delete goal", role: .destructive) { Task { await app.goals.remove(goal) } }
            Button("Keep it", role: .cancel) {}
        } message: {
            Text("It is removed on every device and cannot be undone.")
        }
    }
}

/// One goal: its reason, a plan change waiting for an answer, its steps to tick off, and how Rick checks in.
struct GoalDetail: View {
    let id: String
    @Environment(AppModel.self) private var app
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingDelete = false

    var body: some View {
        let goal = app.goals.goals.first { $0.id == id }
        ZStack {
            Color.rickSolid.ignoresSafeArea()
            if let goal {
                content(goal).confirmingDelete(of: goal, isPresented: $confirmingDelete)
            } else if app.goals.loaded {
                RickEmptyState(symbol: "target", title: "This goal is gone").ignoresSafeArea(edges: .top)
            } else {
                ProgressView()
            }
        }
        .navigationTitle(goal?.title ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: goal != nil) { _, exists in
            if !exists, app.goals.loaded { dismiss() }
        }
    }

    private func content(_ goal: Goal) -> some View {
        List {
            Section {
                HStack(spacing: RickSpacing.md) {
                    RickProgressRing(value: goal.progress, tone: goal.status == .done ? .success : .accent)
                    VStack(alignment: .leading, spacing: RickSpacing.xs) {
                        if let line = goal.summaryLine { Text(verbatim: line).font(.rickRow).foregroundStyle(Color.rickTextPrimary) }
                        GoalTags(goal: goal)
                    }
                }
                if let why = goal.why { Text(verbatim: why).font(.rickCaption).foregroundStyle(Color.rickTextSecondary) }
            }
            .listRowBackground(Color.rickSurface)
            if let proposal = goal.proposal { proposalSection(goal, proposal) }
            if !goal.milestones.isEmpty {
                Section {
                    ForEach(Array(goal.milestones.enumerated()), id: \.offset) { index, step in
                        VStack(alignment: .leading, spacing: RickSpacing.hair) {
                            Button { app.choose { Task { await app.goals.toggle(goal, step: index) } } } label: {
                                Label { Text(verbatim: step.title).strikethrough(step.done).multilineTextAlignment(.leading) } icon: { Image(systemName: step.done ? "checkmark.circle.fill" : step.blocked ? "exclamationmark.circle.fill" : "circle") }
                                    .font(.rickRow)
                                    .foregroundStyle(step.done ? Color.rickTextSecondary : step.blocked ? Color.rickWarning : Color.rickTextPrimary)
                                    .frame(minHeight: RickSize.hitTarget, alignment: .leading)
                            }
                            .disabled(goal.status == .done)
                            .accessibilityValue(step.done ? Text("Done") : step.blocked ? Text("Blocked") : Text("Not done"))
                            if let note = step.note { Text(verbatim: note).font(.rickCaption).foregroundStyle(Color.rickTextTertiary) }
                        }
                    }
                } header: { RickSectionHeader(title: "Steps").textCase(nil) }
                    .listRowBackground(Color.rickSurface)
            }
            if goal.cadence != .none || goal.checkNote != nil {
                Section {
                    if goal.cadence != .none { Text(verbatim: goal.cadence.label).font(.rickCaption).foregroundStyle(Color.rickTextSecondary) }
                    if let note = goal.checkNote, let at = goal.checkedAt {
                        Text("Last check-in \(at.formatted(date: .abbreviated, time: .omitted)): \(note)").font(.rickCaption).foregroundStyle(Color.rickTextSecondary)
                    }
                } header: { RickSectionHeader(title: "Check-ins").textCase(nil) }
                    .listRowBackground(Color.rickSurface)
            }
            Section {
                GoalActions(goal: goal, confirmingDelete: $confirmingDelete)
                    .labelStyle(.titleAndIcon)
            }
            .listRowBackground(Color.rickSurface)
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .readableColumn()
    }

    private func proposalSection(_ goal: Goal, _ proposal: GoalProposal) -> some View {
        Section {
            if !proposal.reason.isEmpty { Text(verbatim: proposal.reason).font(.rickCaption).foregroundStyle(Color.rickTextSecondary) }
            ForEach(proposal.changes, id: \.self) { Text(verbatim: $0).font(.rickRow).foregroundStyle(Color.rickTextPrimary) }
            Button("Accept", systemImage: "checkmark") { app.choose { Task { await app.goals.resolve(goal, accepting: true) } } }
            Button("Reject", systemImage: "xmark", role: .destructive) { app.choose { Task { await app.goals.resolve(goal, accepting: false) } } }
        } header: { RickSectionHeader(title: "Rick suggests a change").textCase(nil) }
            .listRowBackground(Color.rickSurface)
    }
}

private extension Goal {
    /// The next step, "Paused", or nil: the line a row shows under the title.
    var summaryLine: String? {
        status == .paused ? String(localized: "Paused") : (nextWorkable ?? nextMilestone).map { String(localized: "Next: \($0.title)", comment: "Goal row: the next step that is not done yet") }
    }
}

private extension GoalDeadline {
    var tone: RickTone { self == .overdue ? .error : self == .soon ? .warning : .neutral }
}
