import RStore
import SwiftUI

private struct DueWatch: Equatable { let hidden: Bool; let next: Date? }

/// Routines > One-time: Rick's own reminders. What is due now comes first, then what is coming, then what is finished.
struct RemindersView: View {
    let model: RemindersModel
    let onOpenChat: (String) -> Void
    let onOpenTask: (String) -> Void
    @Environment(\.rickContentHidden) private var hidden

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: RickSpacing.lg) {
                if model.isLoaded, model.isEmpty {
                    RickEmptyState(symbol: "bell", title: "No reminders", message: "Ask Rick to remind you of something, or to follow up later. It shows up here.")
                        .frame(minHeight: 180)
                }
                if let failure = model.failure { StatusLabel(text: "\(failure)", tone: .error) }
                section(.due, title: "Due")
                section(.upcoming, title: "Upcoming")
                section(.finished, title: "Done")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, RickSpacing.xs)
        }
        .scrollBounceBehavior(.basedOnSize)
        .rickScrollEdges()
        .task(id: hidden) {
            guard !hidden else { return }
            await ChangeFeed.follow([.rickRemindersChanged]) { await model.refresh() }
        }
        // The clock moves a reminder from Upcoming to Due with no event, so one sleep waits for the next due time and re-arms when the lists change.
        .task(id: DueWatch(hidden: hidden, next: model.upcoming.items.first?.dueAt)) {
            guard !hidden, let next = model.upcoming.items.first?.dueAt else { return }
            try? await Task.sleep(for: .seconds(max(next.timeIntervalSinceNow, 0)))
            guard !Task.isCancelled else { return }
            await model.refresh()
        }
    }

    @ViewBuilder private func section(_ scope: ReminderStore.Scope, title: LocalizedStringKey) -> some View {
        let bucket = model.bucket(scope)
        if !bucket.items.isEmpty {
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                RickSectionHeader(title: title)
                ForEach(bucket.items) { reminder in
                    ReminderRow(reminder: reminder, model: model, onOpenChat: onOpenChat, onOpenTask: onOpenTask)
                        .onAppear { if reminder.id == bucket.items.last?.id { model.loadMore(scope) } }
                }
            }
        }
    }
}

/// One reminder: its words, when it is due, why Rick set it, where it came from, and what the person can do about it.
struct ReminderRow: View {
    let reminder: Reminder
    let model: RemindersModel
    let onOpenChat: (String) -> Void
    let onOpenTask: (String) -> Void
    @Environment(\.settingsReport) private var report
    @ScaledMetric(relativeTo: .body) private var iconSide = RickSize.rowMark
    @State private var confirmingDelete = false

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            HStack(alignment: .top, spacing: RickSpacing.sm) {
                Image(systemName: symbol).foregroundStyle(tint).frame(width: iconSide, height: iconSide).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: RickSpacing.hair) {
                    Text(reminder.title).font(.rickRow).lineLimit(3).strikethrough(reminder.status == .done)
                    Text(whenLine).font(.rickCaption).foregroundStyle(tint).lineLimit(2)
                    if !reminder.why.isEmpty { Text(reminder.why).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).lineLimit(3) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: RickSpacing.sm) {
                links
                Spacer(minLength: 0)
                actions
            }
        }
        .controlSize(.small)
        .rickCard()
        .accessibilityElement(children: .contain)
    }

    private var isDue: Bool { reminder.isLive && reminder.dueAt <= .now }
    private var symbol: String { reminder.status == .done ? "checkmark.circle.fill" : reminder.status == .dismissed ? "xmark.circle" : isDue ? "bell.badge.fill" : reminder.recurrence == nil ? "bell" : "repeat" }
    private var tint: Color { reminder.status == .done ? .rickSuccess : isDue ? .rickWarning : .rickTextSecondary }

    private var whenLine: String {
        let time = reminder.dueAt.formatted(date: .abbreviated, time: .shortened)
        switch reminder.status {
        case .done: return String(localized: "Done \((reminder.completedAt ?? reminder.dueAt).formatted(date: .abbreviated, time: .shortened))")
        case .dismissed: return String(localized: "Dismissed")
        case .snoozed: return String(localized: "Snoozed until \(time)")
        case .open:
            let base = isDue ? String(localized: "Due \(time)") : time
            return reminder.recurrence.map { base + ", " + $0.summary(in: .autoupdatingCurrent) } ?? base
        }
    }

    @ViewBuilder private var links: some View {
        if let chat = reminder.chatID { Button("Chat", systemImage: "bubble.left") { onOpenChat(chat) }.accessibilityHint("Opens the chat that set this reminder") }
        if let task = reminder.taskID { Button("Task", systemImage: "checklist") { onOpenTask(task) }.accessibilityHint("Shows the task that set this reminder") }
    }

    @ViewBuilder private var actions: some View {
        if reminder.isLive {
            Button("Done") { report.perform { try await model.complete(reminder.id) } }.buttonStyle(.rick(.primary)).accessibilityHint("Marks this reminder done")
            Menu("Snooze") {
                ForEach(SnoozeChoice.allCases) { choice in Button(choice.label) { report.perform { try await model.snooze(reminder.id, choice) } } }
            }
            .menuStyle(.button).fixedSize().accessibilityHint("Brings this reminder back later")
        }
        Button("Delete", role: .destructive) { confirmingDelete = true }.accessibilityHint("Removes this reminder for good")
            .holdsNotchOpen(confirmingDelete)
            .confirmationDialog("Delete this reminder?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) { report.perform { try await model.delete(reminder.id) } }
            } message: { Text("It is removed for good.") }
    }
}
