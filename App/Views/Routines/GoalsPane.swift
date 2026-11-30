import RStore
import SwiftUI

/// The Goals subtab: what the person is working toward, each with its progress, next step and deadline. A goal opens to its steps, which tick off here; a plan change Rick suggests waits on its goal until it is accepted.
/// Goals are made by telling Rick, or from a promise it offers.
struct GoalsPane: View {
    let core: RickCore
    @State private var model = GoalsModel()
    @State private var expanded: String?
    @Environment(\.rickContentHidden) private var hidden

    var body: some View {
        content
            .task(id: hidden) {
                model.attach(core.goalStore)
                guard !hidden else { return }
                await model.follow()
            }
    }

    @ViewBuilder private var content: some View {
        if model.loaded, model.open.isEmpty, model.finished.isEmpty {
            RickEmptyState(symbol: "target", title: "No goals yet", message: "Tell Rick “make this a goal”, or choose Make a goal on a promise it offers. Rick can then check in on it.")
        } else if !model.loaded {
            RickLoading(slow: String(localized: "Your goals are taking a while to load.")) { Task { await model.refresh() } }
                .frame(maxHeight: .infinity)
        } else {
            SettingsPage {
                if let failure = model.failure { StatusLabel(text: LocalizedStringKey(failure), tone: .error) }
                if !model.open.isEmpty { SettingsSection("Goals") { rows(model.open) } }
                if !model.finished.isEmpty { SettingsSection("Done") { rows(model.finished) } }
            }
        }
    }

    private func rows(_ goals: [Goal]) -> some View {
        ForEach(goals) { goal in
            GoalRow(goal: goal, model: model, expanded: expanded == goal.id) { expanded = expanded == goal.id ? nil : goal.id }
        }
    }
}

private struct GoalRow: View {
    let goal: Goal
    let model: GoalsModel
    let expanded: Bool
    let onToggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            header
            if let proposal = goal.proposal { ProposalCard(proposal: proposal, accept: { Task { await model.resolve(goal, accepting: true) } }, reject: { Task { await model.resolve(goal, accepting: false) } }) }
            if expanded { details.transition(.opacity) }
        }
        .rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
        .rickAnimation(.morph, value: expanded)
    }

    private var header: some View {
        Button(action: onToggle) {
            HStack(alignment: .center, spacing: RickSpacing.md) {
                RickProgressRing(value: goal.progress, tone: goal.status == .done ? .success : .accent)
                VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                    Text(goal.title).font(.rickRow).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    if let line = subtitle { Text(line).font(.rickCaption).foregroundStyle(Color.rickTextSecondary).multilineTextAlignment(.leading).lineLimit(expanded ? nil : 2).fixedSize(horizontal: false, vertical: true) }
                }
                Spacer(minLength: 0)
                if let label = goal.deadlineLabel(now: .now) { RickTag(label, tone: goal.deadline(now: .now).tone) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(expanded ? Text("Expanded") : Text("Collapsed"))
    }

    private var subtitle: String? {
        if goal.status == .paused { return String(localized: "Paused") }
        return (goal.nextWorkable ?? goal.nextMilestone).map { String(localized: "Next: \($0.title)", comment: "Goal row: the next step that is not done yet") }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            if let why = goal.why { Text(why).font(.rickCaption).foregroundStyle(Color.rickTextSecondary).fixedSize(horizontal: false, vertical: true) }
            ForEach(Array(goal.milestones.enumerated()), id: \.offset) { index, step in
                VStack(alignment: .leading, spacing: RickSpacing.hair) {
                    Button { Task { await model.toggle(goal, step: index) } } label: {
                        Label { Text(step.title).strikethrough(step.done).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true) } icon: { Image(systemName: step.done ? "checkmark.circle.fill" : step.blocked ? "exclamationmark.circle.fill" : "circle") }
                            .font(.rickBody).foregroundStyle(step.done ? Color.rickTextSecondary : step.blocked ? Color.rickWarning : Color.rickTextPrimary)
                    }
                    .buttonStyle(.plain)
                    .disabled(goal.status == .done)
                    .accessibilityValue(step.done ? Text("Done") : step.blocked ? Text("Blocked") : Text("Not done"))
                    if let note = step.note { Text(note).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).fixedSize(horizontal: false, vertical: true) }
                }
            }
            if let note = goal.checkNote, let at = goal.checkedAt {
                Text("Last check-in \(at.formatted(date: .abbreviated, time: .omitted)): \(note)").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).fixedSize(horizontal: false, vertical: true)
            }
            if goal.cadence != .none, goal.status == .active { Text(goal.cadence.label).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
            HStack(spacing: RickSpacing.sm) {
                if goal.status == .done {
                    Button("Reopen") { Task { await model.setStatus(goal, .active) } }.buttonStyle(.rick(.secondary, size: .compact))
                } else {
                    Button("Done") { Task { await model.setStatus(goal, .done) } }.buttonStyle(.rick(.secondary, size: .compact))
                    Button(goal.status == .paused ? "Resume" : "Pause") { Task { await model.setStatus(goal, goal.status == .paused ? .active : .paused) } }.buttonStyle(.rick(.secondary, size: .compact))
                    if goal.status == .active {
                        let working = model.working.contains(goal.id)
                        Button(working ? "Stop working on it" : "Work on it daily") { Task { await model.work(goal, on: !working) } }.buttonStyle(.rick(.secondary, size: .compact))
                            .help(working ? "" : String(localized: "Rick takes one step toward it each day while you are idle, and only proposes plan changes."))
                    }
                }
                Spacer(minLength: 0)
                Button("Delete") { Task { await model.remove(goal) } }.buttonStyle(.rick(.destructive, size: .compact))
            }
        }
    }
}

/// A change Rick suggests to a goal's plan. Nothing in the goal changes until Accept.
private struct ProposalCard: View {
    let proposal: GoalProposal
    let accept: () -> Void
    let reject: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            Label("Rick suggests a change", systemImage: "sparkles").font(.rickCaption).foregroundStyle(Color.rickAccent)
            if !proposal.reason.isEmpty { Text(proposal.reason).font(.rickCaption).foregroundStyle(Color.rickTextSecondary).fixedSize(horizontal: false, vertical: true) }
            ForEach(proposal.changes, id: \.self) { Text($0).font(.rickCaption).fixedSize(horizontal: false, vertical: true) }
            HStack(spacing: RickSpacing.sm) {
                Button("Accept", action: accept).buttonStyle(.rick(.primary, size: .compact))
                Button("Reject", action: reject).buttonStyle(.rick(.secondary, size: .compact))
            }
        }
        .padding(RickSpacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.rickAccent.opacity(RickOpacity.wash), in: RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous))
    }
}

private extension GoalDeadline {
    var tone: RickTone { self == .overdue ? .error : self == .soon ? .warning : .neutral }
}
