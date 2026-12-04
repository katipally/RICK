import RChat
import RHome
import RStore
import SwiftUI

/// What an open row is editing: the form and the form as saved. The list keeps it, so a row that scrolls out of a lazy list and back keeps its draft.
struct RoutineEdit: Equatable {
    var form: ReminderForm
    var saved: ReminderForm
    init(_ routine: Routine) { form = ReminderForm(routine); saved = form }
}

/// One routine, reminder or follow-up: its name, schedule, where it stands and last result at a glance. A reminder that is due can be finished or snoozed right here.
/// Tapping it opens what it is in place: a form for a reminder or follow-up, a read-only description for a routine file or one Rick manages, then the actions and the run history.
struct RoutineRow: View {
    let routine: Routine
    let model: RoutinesModel
    let expanded: Bool
    let onToggle: () -> Void
    let onOpenTask: (String) -> Void
    var onOpenChat: (String) -> Void = { _ in }
    let onRemove: () -> Void
    let home: RickHome
    /// False when the last run's task is already a row of its own, so it is not told twice.
    var showsLastRun = true
    /// The selected model needs the network and there is none, so a due run waits for it.
    var offline = false
    @Binding var edit: RoutineEdit?
    @State private var runs: [RoutineRun] = []

    private var form: Binding<ReminderForm> { Binding(get: { edit?.form ?? ReminderForm(routine) }, set: { edit?.form = $0 }) }
    /// A routine that does something each time is described, not edited: its file is the truth, or Rick manages it.
    private var isDescribed: Bool { routine.action == .prompt && !routine.isFollowUp }

    private var historyKey: String { "\(expanded) \(routine.lastRun?.id ?? 0) \(routine.lastRun?.taskStatus?.rawValue ?? "")" }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            header
            if expanded { details.transition(.opacity) }
        }
        .rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
        .rickAnimation(.morph, value: expanded)
        .onChange(of: expanded, initial: true) { _, open in
            if open, edit == nil, !isDescribed { edit = RoutineEdit(routine) } else if !open, edit != nil { edit = nil }
        }
        .task(id: historyKey) {
            guard expanded else { return }
            runs = await model.runs(of: routine)
            if runs.contains(where: \.isUnread) { await model.markRead(routine) }
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
            Button(action: onToggle) {
                HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                    if routine.action == .remind { ReminderMark(routine: routine) } else { HealthDot(health: routine.lastRun.map(RoutinesModel.health)) }
                    VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                        Text(routine.name).font(.rickRow).lineLimit(expanded ? nil : 2).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true).strikethrough(routine.status == .done)
                        Text(scheduleLine).font(.rickCaption).foregroundStyle(isDue ? Color.rickWarning : Color.rickTextSecondary).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        if let attention = RoutineAttention(routine) { Label { Text(attention.title) } icon: { Image(systemName: attention.symbol) }.font(.rickFootnote).foregroundStyle(attention.tone.color) }
                        if let note = detailLine { Text(note).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).multilineTextAlignment(.leading).lineLimit(expanded ? nil : 3).fixedSize(horizontal: false, vertical: true) }
                    }
                    if routine.lastRun?.isUnread == true { RickUnreadDot() }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? Text("Expanded") : Text("Collapsed"))
            if routine.isLive {
                if routine.action == .remind, isDue { remindActions }
                Toggle("On", isOn: Binding(get: { routine.enabled }, set: { value in Task { await model.setEnabled(routine, value) } })).toggleStyle(RickToggleStyle(showsLabel: false))
                    .disabled(routine.file?.summary.isBroken == true)
                    .accessibilityLabel("\(routine.name) on or off")
            }
        }
    }

    private var isDue: Bool { routine.isDue(at: .now) }

    /// A once item says when it happens; one that repeats says how often too.
    private var scheduleLine: String {
        if let file = routine.file, file.summary.isBroken { return file.summary.displayPath }
        let next = offline && isDue && routine.action != .remind ? String(localized: "Due, waits for the network", comment: "Routine row: a run came due while this Mac is offline and starts when the connection returns") : RoutinesModel.nextLine(routine)
        return routine.repeats ? routine.schedule.summary(in: routine.timeZone(system: .autoupdatingCurrent)) + " · " + next : next
    }

    /// A reminder shows its reason; anything that runs shows how its last run went.
    private var detailLine: String? {
        if let issue = routine.file?.summary.issues.first { return issue.line.map { String(localized: "Line \($0): \(issue.message)", comment: "A problem in a routine file; the arguments are the line number and what is wrong") } ?? issue.message }
        return routine.action == .remind ? (routine.prompt.isEmpty ? nil : routine.prompt) : showsLastRun ? RoutinesModel.lastLine(routine) : nil
    }

    @ViewBuilder private var remindActions: some View {
        Button("Done") { Task { await model.complete(routine) } }.buttonStyle(.rick(.primary)).controlSize(.small).accessibilityHint("Marks this reminder done")
        Menu("Snooze") {
            ForEach(SnoozeChoice.allCases) { choice in Button(choice.label) { Task { await model.snooze(routine, choice) } } }
        }
        .menuStyle(.button).fixedSize().controlSize(.small).accessibilityHint("Brings this reminder back later")
    }

    @ViewBuilder private var links: some View {
        if let chat = routine.chatID { Button("Chat", systemImage: "bubble.left") { onOpenChat(chat) }.accessibilityHint("Opens the chat that set this") }
        if let task = routine.taskID { Button("Task", systemImage: "checklist") { onOpenTask(task) }.accessibilityHint("Shows the task that set this") }
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            if isDescribed { RoutineDefinition(routine: routine, model: model, home: home) } else if routine.isLive { ReminderFormFields(form: form) }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: RickSpacing.sm) { leadingActions; Spacer(minLength: 0); trailingActions }
                VStack(alignment: .leading, spacing: RickSpacing.sm) { leadingActions; trailingActions }
            }.controlSize(.small)
            if isDescribed { grants }
            history
        }
    }

    @ViewBuilder private var leadingActions: some View {
        links
        if routine.isLive {
            Button(routine.action == .remind ? "Remind now" : "Run now") { Task { await model.runNow(routine) } }.disabled(!routine.enabled)
                .help(routine.enabled ? "" : String(localized: "Turn it on to run it now."))
        }
        if isDescribed { RoutineFileActions(routine: routine, model: model, home: home) }
    }

    @ViewBuilder private var trailingActions: some View {
        Button("Remove", role: .destructive, action: onRemove)
        if routine.isLive, !isDescribed {
            Button("Save") { Task { if await model.update(routine, form.wrappedValue.draft()) { edit?.saved = form.wrappedValue } } }
                .buttonStyle(.rick(.primary)).disabled(edit.map { $0.form == $0.saved || !$0.form.canSave } ?? true)
        }
    }

    /// What it may do while nobody is here: what its file allows, then what it was given. A grant that came from the file is its allow entry, so it shows once.
    private var grants: some View {
        let live = routine.grants.filter { $0.isLive(at: .now) }, given = live.filter { $0.source != "file" }
        let allowed = routine.file?.summary.allow ?? []
        return VStack(alignment: .leading, spacing: RickSpacing.xs) {
            RickSectionHeader(title: "Allowed while you’re away", actionTitle: live.isEmpty ? nil : "Remove all") { Task { await model.revoke(routine) } }
            if live.isEmpty && allowed.isEmpty { RickEmptyState(inline: "Nothing allowed yet. Routines stop when they need you.") }
            ForEach(allowed, id: \.self) { entry in
                Label { Text(verbatim: entry).lineLimit(2).truncationMode(.middle) } icon: { Image(systemName: live.contains { $0.key == entry && $0.source == "file" } ? "checkmark.circle" : "circle.dashed") }
                    .font(.rickCaption).foregroundStyle(Color.rickTextSecondary)
            }
            ForEach(given) { grant in GrantChip(grant: grant) { Task { await model.revoke(routine, grant: grant) } } }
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
                        Text(RoutinesModel.outcome(run, check: routine.check, action: routine.action)).font(.rickCaption).fixedSize(horizontal: false, vertical: true)
                        Text(run.startedAt.formatted(date: .abbreviated, time: .shortened)).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                        if let blocked = run.taskBlocked { Text(blocked).settingsFootnote(.rickTextSecondary).textSelection(.enabled) }
                        if let summary = run.summary { Text(summary).settingsFootnote(.rickTextSecondary).lineLimit(6).textSelection(.enabled) }
                    }
                    Spacer(minLength: 0)
                    VStack(alignment: .trailing, spacing: RickSpacing.xs) {
                        if let task = run.taskID { Button("Open") { onOpenTask(task) } }
                        if run.taskBlocked != nil { Button("Run now") { Task { await model.runNow(routine) } } }
                    }.controlSize(.small)
                }
            }
        }
    }
}

/// One thing a routine may do on its own, tinted warning when it ends on its own.
private struct GrantChip: View {
    let grant: ApprovalGrant
    let onRemove: @MainActor () -> Void

    private var tone: RickTone { if case .until = grant.lifetime { .warning } else { .neutral } }

    var body: some View {
        RickChip(remove: Text("Remove \(grant.title)"), onRemove: onRemove) {
            Text(grant.title).font(.rickCaption).lineLimit(2).truncationMode(.middle)
            if case .until(let end) = grant.lifetime { Text("until \(end.formatted(date: .omitted, time: .shortened))").font(.rickFootnote) }
        }
        .foregroundStyle(tone.color)
    }
}

/// A reminder's state as a mark: done, dismissed, due or coming, and whether it repeats.
private struct ReminderMark: View {
    let routine: Routine
    @ScaledMetric(relativeTo: .caption) private var side = 14

    var body: some View {
        Image(systemName: symbol).font(.rickCaption).foregroundStyle(tint).frame(width: side, height: side)
            .alignmentGuide(.firstTextBaseline) { $0[.bottom] }.accessibilityHidden(true)
    }

    private var due: Bool { routine.isDue(at: .now) }
    private var symbol: String {
        switch routine.status {
        case .done: "checkmark.circle.fill"
        case .dismissed: "xmark.circle"
        case .open, .snoozed: due ? "bell.badge.fill" : routine.repeats ? "repeat" : routine.timer ? "timer" : "bell"
        }
    }
    private var tint: Color { routine.status == .done ? .rickSuccess : due ? .rickWarning : .rickTextSecondary }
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
