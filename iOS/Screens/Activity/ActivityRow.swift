import RCore
import RDesign
import RPhone
import RStore
import SwiftUI
import UIKit

/// One watch, reminder, timer or follow-up: its title, when it comes round in plain words and, for a watch, how its last check went and what it has cost.
/// The menu pauses or resumes a watch and deletes any of them; a watch is changed by asking Rick in chat.
struct AgendaRow: View {
    let item: AgendaItem
    @Environment(AppModel.self) private var app
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var confirmingDelete = false

    var body: some View {
        HStack(alignment: .top, spacing: RickSpacing.sm) {
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                Text(verbatim: item.title).font(.rickRowEmphasis).foregroundStyle(Color.rickTextPrimary).lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                if let line { Text(verbatim: line).font(.rickCaption).foregroundStyle(Color.rickTextSecondary) }
                if let outcome = item.outcome { lastCheck(outcome) }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: RickSpacing.md) { place; next; cost }
                    VStack(alignment: .leading, spacing: RickSpacing.xxs) { place; next; cost }
                }
                .labelStyle(.titleAndIcon)
                .font(.rickFootnote)
                .foregroundStyle(Color.rickTextTertiary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Spacer(minLength: RickSpacing.sm)
            menu
        }
        .frame(minHeight: RickSize.hitTarget)
        .accessibilityElement(children: .contain)
        .confirmationDialog(isWatch ? Text("Delete this watch?") : Text("Delete this reminder?"), isPresented: $confirmingDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { Task { await app.activity.delete(item.id) } }
            Button("Keep it", role: .cancel) {}
        } message: {
            Text("It is removed on every device and cannot be undone.")
        }
    }

    private var isWatch: Bool { item.kind == .watch }
    private var zone: TimeZone { item.timeZone() }

    /// A watch says how often it checks; a reminder says so only when it repeats, since its next time is below.
    private var line: String? {
        switch item.kind {
        case .watch: item.cadence.summary(in: zone)
        case .timer: String(localized: "Timer")
        case .followUp: String(localized: "Follow-up on your Mac")
        case .reminder: item.cadence.repeats ? item.cadence.summary(in: zone) : nil
        }
    }

    /// The outcome and its note share a line, until accessibility sizes leave the note no room beside it.
    private func lastCheck(_ outcome: WatchOutcome) -> some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: RickSpacing.xxs)) : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: RickSpacing.xxs))
        return layout {
            Label { Text(outcome.title) } icon: { Image(systemName: outcome.symbol) }.foregroundStyle(outcome.tone.color).layoutPriority(1)
            if let note = item.outcomeNote, !note.isEmpty { Text(verbatim: note).foregroundStyle(Color.rickTextSecondary).lineLimit(2) }
        }
        .font(.rickFootnote)
    }

    @ViewBuilder
    private var place: some View {
        if isWatch { Label("On your Mac", systemImage: "macbook") }
        else if item.kind != .followUp { Label("On this \(UIDevice.current.localizedModel)", systemImage: UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone") }
    }

    @ViewBuilder
    private var next: some View {
        if item.status == .paused {
            Label("Paused", systemImage: "pause.circle")
        } else if item.status == .snoozed, let date = item.nextAt {
            HStack(spacing: RickSpacing.xxs) { Label("Snoozed until", systemImage: "moon.zzz"); NextRunText(date: date) }
        } else if let date = item.nextAt {
            HStack(spacing: RickSpacing.xxs) { Text("Next"); NextRunText(date: date) }
        }
    }

    @ViewBuilder
    private var cost: some View {
        if isWatch, item.costUSD > 0 { Text(item.costUSD, format: .currency(code: "USD")) }
    }

    private var menu: some View {
        Menu {
            if isWatch {
                let paused = item.status == .paused
                Button { Task { await app.activity.setPaused(item.id, !paused) } } label: {
                    paused ? Label("Resume", systemImage: "play.circle") : Label("Pause", systemImage: "pause.circle")
                }
            }
            Button(role: .destructive) { confirmingDelete = true } label: { Label("Delete", systemImage: "trash") }
        } label: {
            Image(systemName: "ellipsis.circle").font(.rickIcon).foregroundStyle(Color.rickTextSecondary).frame(minWidth: RickSize.hitTarget, minHeight: RickSize.hitTarget)
        }
        .accessibilityLabel(isWatch ? Text("Actions for this watch") : Text("Actions for this reminder"))
    }
}

private extension WatchOutcome {
    var title: LocalizedStringKey {
        switch self {
        case .noChange: "No change"
        case .progress: "Progress"
        case .done: "Done"
        case .blocked: "Blocked"
        case .needsAttention: "Needs attention"
        }
    }

    var symbol: String {
        switch self {
        case .noChange: "minus.circle"
        case .progress: "arrow.up.circle"
        case .done: "checkmark.circle.fill"
        case .blocked: "exclamationmark.triangle.fill"
        case .needsAttention: "hand.raised.fill"
        }
    }

    var tone: RickTone {
        switch self {
        case .noChange: .neutral
        case .progress: .accent
        case .done: .success
        case .blocked, .needsAttention: .warning
        }
    }
}

/// A coming time: the weekday and clock within a week, the date and clock after that. Fixed text, so it never wakes the view.
struct NextRunText: View {
    let date: Date

    private static let weekdaySpan: TimeInterval = 7 * 24 * 60 * 60

    var body: some View {
        let format: Date.FormatStyle = date.timeIntervalSinceNow < Self.weekdaySpan ? .dateTime.weekday(.abbreviated).hour().minute() : .dateTime.month(.abbreviated).day().hour().minute()
        Text(date, format: format)
    }
}

/// One thing Rick is doing or waiting on for the person: a Mac task, an approval, or a reminder that went off. Deny and Review for an approval, Stop for a task that runs, Done for a reminder.
struct WorkRow: View {
    let item: ActivityModel.Item
    @Environment(AppModel.self) private var app
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var denying = false
    @State private var confirmingStop = false

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            if item.reminder == nil { Button(action: open) { summary }.buttonStyle(.plain) } else { summary }
            actions
        }
        .padding(.vertical, RickSpacing.xs)
        .accessibilityElement(children: .contain)
    }

    private var summary: some View {
        HStack(alignment: .top, spacing: RickSpacing.sm) {
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                stateLabel
                Text(verbatim: item.title).font(.rickRowEmphasis).foregroundStyle(Color.rickTextPrimary).lineLimit(typeSize.isAccessibilitySize ? nil : 2).multilineTextAlignment(.leading)
                if !item.detail.isEmpty { Text(verbatim: item.detail).font(.rickCaption).foregroundStyle(Color.rickTextSecondary).lineLimit(typeSize.isAccessibilitySize ? nil : 3).multilineTextAlignment(.leading) }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: RickSpacing.md) { placeLabel; started }
                    VStack(alignment: .leading, spacing: RickSpacing.xxs) { placeLabel; started }
                }
                .labelStyle(.titleAndIcon)
                .fixedSize(horizontal: false, vertical: true)
                .font(.rickFootnote)
                .foregroundStyle(Color.rickTextTertiary)
            }
            Spacer(minLength: 0)
            if item.reminder == nil { RickChevron(open: false).frame(minHeight: RickSize.hitTarget) }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint(item.reminder == nil ? Text("Opens the details") : Text(""))
    }

    private func open() {
        if let task = item.task { app.sheet = .macWork(task.id) }
        else if let approval = item.approval { app.sheet = .approval(approval.id) }
    }

    private var look: StateLook {
        if let approval = item.approval, approval.state == .pending { return approval.state.look }
        guard let task = item.task else { return StateLook(title: String(localized: "Due"), symbol: "bell.fill", tone: .warning) }
        return task.look
    }

    private var stateLabel: some View {
        Label { Text(verbatim: look.title) } icon: { Image(systemName: look.symbol) }.font(.rickCaptionMedium).foregroundStyle(look.tone.color)
    }

    @ViewBuilder
    private var placeLabel: some View {
        if item.onMac { Label("On your Mac", systemImage: "macbook") } else { Label("On this \(UIDevice.current.localizedModel)", systemImage: UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone") }
    }

    @ViewBuilder
    private var started: some View {
        if let task = item.task, !task.state.isTerminal { HStack(spacing: RickSpacing.xxs) { Text("Started"); RelativeTimeText(date: task.createdAt) } }
    }

    @ViewBuilder
    private var actions: some View {
        if let approval = item.approval, approval.state == .pending {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: RickSpacing.sm) { deny(approval); review(approval) }
                VStack(spacing: RickSpacing.sm) { deny(approval); review(approval) }
            }
        } else if let reminder = item.reminder {
            Button { Task { await app.activity.complete(reminder.id) } } label: {
                Text("Done").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
            }
            .buttonStyle(.rick(.secondary))
        } else if let task = item.task, Self.stoppable.contains(task.state) {
            let queued = task.state != .running && task.state != .claimed
            Button(role: .destructive) { confirmingStop = true } label: {
                (queued ? Text("Cancel") : Text("Stop")).frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
            }
            .buttonStyle(.rick(.secondary))
            .disabled(task.cancelRequested)
            .confirmationDialog(queued ? Text("Cancel this task?") : Text("Stop this task?"), isPresented: $confirmingStop, titleVisibility: .visible) {
                Button(role: .destructive) { Task { await app.work.cancel(task.id) } } label: { queued ? Text("Cancel task") : Text("Stop task") }
                Button("Keep going", role: .cancel) {}
            } message: {
                Text(verbatim: task.title)
            }
        }
    }

    private static let stoppable: Set<MacTaskState> = [.running, .claimed, .requested, .waiting]

    private func deny(_ approval: ApprovalView) -> some View {
        Button {
            denying = true
            Task {
                await app.work.decide(approval.id, .deny, holdMs: 0)
                denying = false
            }
        } label: {
            Text("Deny").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
        }
        .buttonStyle(.rick(.secondary))
        .disabled(denying)
    }

    private func review(_ approval: ApprovalView) -> some View {
        Button { app.sheet = .approval(approval.id) } label: {
            Text("Review").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
        }
        .buttonStyle(.rick(.primary))
    }
}
