import RChat
import RStore
import SwiftUI

/// One routine: its name, schedule, next run and last result at a glance. Tapping it opens the editor, the actions and the run history in place.
struct RoutineRow: View {
    let routine: Routine
    let model: RoutinesModel
    let expanded: Bool
    let onToggle: () -> Void
    let onOpenTask: (String) -> Void
    let onRemove: () -> Void
    @State private var form = RoutineForm()
    @State private var saved = RoutineForm()
    @State private var runs: [RoutineRun] = []

    private var historyKey: String { "\(expanded) \(routine.lastRun?.id ?? 0) \(routine.lastRun?.taskStatus?.rawValue ?? "")" }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            header
            if expanded { details.transition(.opacity) }
        }
        .rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
        .rickAnimation(.morph, value: expanded)
        .onChange(of: expanded, initial: true) { _, open in
            guard open else { return }
            form = RoutineForm(routine)
            saved = form
        }
        .task(id: historyKey) {
            guard expanded else { return }
            runs = await model.runs(of: routine)
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
            Button(action: onToggle) {
                HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                    HealthDot(health: routine.lastRun.map(RoutinesModel.health))
                    VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                        Text(routine.name).font(.rickRow).lineLimit(expanded ? nil : 2).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        Text(routine.schedule.summary(in: routine.timeZone(system: .autoupdatingCurrent)) + " · " + RoutinesModel.nextLine(routine))
                            .font(.rickCaption).foregroundStyle(Color.rickTextSecondary).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        Text(RoutinesModel.lastLine(routine)).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? Text("Expanded") : Text("Collapsed"))
            Toggle("On", isOn: Binding(get: { routine.enabled }, set: { value in Task { await model.setEnabled(routine, value) } })).labelsHidden()
                .accessibilityLabel("\(routine.name) on or off")
        }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            RoutineFormFields(form: $form)
            HStack(spacing: RickSpacing.sm) {
                Button("Run now") { Task { await model.runNow(routine) } }.disabled(!routine.enabled)
                    .help(routine.enabled ? "" : String(localized: "Turn the routine on to run it now."))
                Button("Run with me") { Task { await model.runWithMe(routine) } }
                Spacer(minLength: 0)
                Button("Remove", role: .destructive, action: onRemove)
                Button("Save") { Task { if await model.update(routine, form.draft()) { saved = form } } }
                    .buttonStyle(.rick(.primary)).disabled(form == saved || form.problem != nil)
            }.controlSize(.small)
            grants
            history
        }
    }

    private var grants: some View {
        let live = routine.grants.filter { $0.isLive(at: .now) }
        return VStack(alignment: .leading, spacing: RickSpacing.xs) {
            RickSectionHeader(title: "Allowed while you’re away", actionTitle: live.isEmpty ? nil : "Remove all") { Task { await model.revoke(routine) } }
            if live.isEmpty { Text("Nothing allowed yet. Routines stop when they need you.").settingsFootnote() }
            ForEach(live) { grant in GrantChip(grant: grant) { Task { await model.revoke(routine, grant: grant) } } }
        }
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            RickSectionHeader(title: "Run history")
            if runs.isEmpty { Text("Has not run yet").settingsFootnote() }
            ForEach(runs) { run in
                HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                    HealthDot(health: RoutinesModel.health(run))
                    VStack(alignment: .leading, spacing: RickSpacing.hair) {
                        Text(RoutinesModel.outcome(run, check: routine.check)).font(.rickCaption).fixedSize(horizontal: false, vertical: true)
                        Text(run.startedAt.formatted(date: .abbreviated, time: .shortened)).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                        if let blocked = run.taskBlocked { Text(blocked).settingsFootnote(.rickTextSecondary).textSelection(.enabled) }
                    }
                    Spacer(minLength: 0)
                    VStack(alignment: .trailing, spacing: RickSpacing.xs) {
                        if let task = run.taskID { Button("Open") { onOpenTask(task) } }
                        if run.taskBlocked != nil { Button("Run with me") { Task { await model.runWithMe(routine) } } }
                    }.controlSize(.small)
                }
            }
        }
    }
}

/// One thing a routine may do on its own, tinted warning when it ends on its own.
private struct GrantChip: View {
    let grant: ApprovalGrant
    let onRemove: () -> Void

    private var tone: SettingsTone { if case .until = grant.lifetime { .warning } else { .neutral } }

    var body: some View {
        HStack(spacing: RickSpacing.xxs) {
            Text(grant.title).font(.rickCaption).lineLimit(2).truncationMode(.middle)
            if case .until(let end) = grant.lifetime { Text("until \(end.formatted(date: .omitted, time: .shortened))").font(.rickFootnote) }
            Button(action: onRemove) {
                Image(systemName: "xmark").font(.rickClose).frame(width: RickSize.iconButton, height: RickSize.iconButton).contentShape(Circle())
            }
            .buttonStyle(.rick(.ghost, size: .bare))
            .accessibilityLabel("Remove \(grant.title)")
        }
        .foregroundStyle(tone.color)
        .padding(.leading, RickSpacing.sm)
        .padding(.trailing, RickSpacing.hair)
        .padding(.vertical, RickSpacing.xxs)
        .background(Capsule().fill(Color.rickSurface))
    }
}

/// How a run ended, as a colored dot; an outline when there is no run yet.
private struct HealthDot: View {
    let health: RoutinesModel.Health?
    @ScaledMetric(relativeTo: .caption) private var side = 8

    var body: some View {
        Group {
            if let health { Circle().fill(health.color) } else { Circle().strokeBorder(Color.rickTextTertiary) }
        }
        .frame(width: side, height: side)
        .alignmentGuide(.firstTextBaseline) { $0[.bottom] }
        .accessibilityLabel(health?.label ?? String(localized: "Has not run yet"))
    }
}
