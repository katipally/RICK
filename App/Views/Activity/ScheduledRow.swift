import RChat
import RStore
import SwiftUI

/// What an open row is editing: the form and the form as saved. The list keeps it, so a row that scrolls out of a lazy list and back keeps its draft.
struct ReminderEdit: Equatable {
    var form: ReminderForm
    var saved: ReminderForm
    init(_ item: AgendaItem) { form = ReminderForm(item); saved = form }
}

/// One reminder, timer or follow-up: its title, when it comes and its note at a glance. One that is due can be finished or snoozed right here.
/// Tapping it opens its form in place, with links to where it came from.
struct ScheduledRow: View {
    let item: AgendaItem
    let model: ActivityModel
    let expanded: Bool
    let onToggle: () -> Void
    let onOpenTask: (String) -> Void
    let onOpenChat: (String) -> Void
    let onRemove: () -> Void
    @Binding var edit: ReminderEdit?

    private var form: Binding<ReminderForm> { Binding(get: { edit?.form ?? ReminderForm(item) }, set: { edit?.form = $0 }) }
    private var editable: Bool { item.isLive || item.status == .paused }
    private var isDue: Bool { item.isDue(at: .now) }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            header
            if expanded { details.transition(.opacity) }
        }
        .rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
        .rickAnimation(.morph, value: expanded)
        .contextMenu {
            if editable {
                if isDue, item.kind != .followUp { remindActions }
                Button(item.status == .paused ? "Resume" : "Pause") { Task { await model.setPaused(item, item.status != .paused) } }
            }
            links
            Button("Remove", role: .destructive, action: onRemove)
        }
        .onChange(of: expanded, initial: true) { _, open in
            if open, edit == nil, editable { edit = ReminderEdit(item) } else if !open, edit != nil { edit = nil }
        }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
            Button(action: onToggle) {
                HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                    ReminderMark(item: item, due: isDue)
                    VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                        Text(item.title).font(.rickRow).lineLimit(expanded ? nil : 2).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true).strikethrough(item.status == .done)
                        Text(scheduleLine).font(.rickCaption).foregroundStyle(isDue ? Color.rickWarning : Color.rickTextSecondary).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        if !item.note.isEmpty { Text(item.note).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).multilineTextAlignment(.leading).lineLimit(expanded ? nil : 3).fixedSize(horizontal: false, vertical: true) }
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(expanded ? Text("Expanded") : Text("Collapsed"))
            if editable {
                if isDue, item.kind != .followUp { remindActions }
                Toggle("On", isOn: Binding(get: { item.status != .paused }, set: { value in Task { await model.setPaused(item, !value) } })).toggleStyle(RickToggleStyle(showsLabel: false))
                    .accessibilityLabel("\(item.title) on or off")
            }
        }
    }

    /// A once item says when it happens; one that repeats says how often too.
    private var scheduleLine: String {
        let next = ActivityModel.nextLine(item)
        return item.cadence.repeats ? item.cadence.summary(in: item.timeZone()) + " · " + next : next
    }

    @ViewBuilder private var remindActions: some View {
        Button("Done") { Task { await model.complete(item) } }.buttonStyle(.rick(.primary)).controlSize(.small).accessibilityHint("Marks this reminder done")
        Menu("Snooze") {
            ForEach(SnoozeChoice.allCases) { choice in Button(choice.label) { Task { await model.snooze(item, choice) } } }
        }
        .menuStyle(.button).fixedSize().controlSize(.small).accessibilityHint("Brings this reminder back later")
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            if editable { ReminderFormFields(form: form) }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: RickSpacing.sm) { links; Spacer(minLength: 0); trailingActions }
                VStack(alignment: .leading, spacing: RickSpacing.sm) { links; trailingActions }
            }.controlSize(.small)
        }
    }

    @ViewBuilder private var links: some View {
        if let chat = item.chatID { Button("Chat", systemImage: "bubble.left") { onOpenChat(chat) }.accessibilityHint("Opens the chat that set this") }
        if let task = item.taskID { Button("Task", systemImage: "checklist") { onOpenTask(task) }.accessibilityHint("Shows the task that set this") }
    }

    @ViewBuilder private var trailingActions: some View {
        Button("Remove", role: .destructive, action: onRemove)
        if editable {
            Button("Save") { Task { if await model.edit(item, form.wrappedValue) { edit?.saved = form.wrappedValue } } }
                .buttonStyle(.rick(.primary)).disabled(edit.map { $0.form == $0.saved || !$0.form.canSave } ?? true)
        }
    }
}

/// A reminder's state as a mark: done, dismissed, due or coming, and whether it repeats or is a timer or follow-up.
private struct ReminderMark: View {
    let item: AgendaItem
    let due: Bool
    @ScaledMetric(relativeTo: .caption) private var side = 14

    var body: some View {
        Image(systemName: symbol).font(.rickCaption).foregroundStyle(tint).frame(width: side, height: side)
            .alignmentGuide(.firstTextBaseline) { $0[.bottom] }.accessibilityHidden(true)
    }

    private var symbol: String {
        switch item.status {
        case .done: "checkmark.circle.fill"
        case .dismissed: "xmark.circle"
        case .open, .snoozed, .paused:
            due ? "bell.badge.fill" : item.cadence.repeats ? "repeat" : item.kind == .timer ? "timer" : item.kind == .followUp ? "arrow.uturn.forward" : "bell"
        }
    }
    private var tint: Color { item.status == .done ? .rickSuccess : due ? .rickWarning : .rickTextSecondary }
}
