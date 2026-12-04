import RCore
import RDesign
import RPhone
import RStore
import SwiftUI
import UIKit

/// Where a routine stands when it needs a look. On, Off and Done are the switch and the next line, so they are not here.
enum RoutineAttention: Equatable {
    case broken, needsApproval, waitingForMac, newFile, managed

    init?(_ routine: Routine) {
        guard let file = routine.file else {
            if routine.isManaged { self = .managed } else { return nil }
            return
        }
        if file.summary.isBroken { self = .broken }
        else if file.summary.needsApproval { self = .needsApproval }
        else if file.proposalPending { self = .waitingForMac }
        else if routine.isLive, !routine.enabled, routine.lastRun == nil { self = .newFile }
        else { return nil }
    }

    var title: LocalizedStringKey {
        switch self {
        case .broken: "Broken"
        case .needsApproval: "Needs approval"
        case .waitingForMac: "Waiting for your Mac"
        case .newFile: "New file, switch on to start"
        case .managed: "Managed by Rick"
        }
    }

    var tone: RickTone {
        switch self {
        case .broken: .error
        case .needsApproval: .warning
        case .waitingForMac, .newFile, .managed: .neutral
        }
    }

    var symbol: String {
        switch self {
        case .broken: "exclamationmark.triangle.fill"
        case .needsApproval: "hand.raised.fill"
        case .waitingForMac: "macbook"
        case .newFile: "doc.badge.plus"
        case .managed: "gearshape"
        }
    }
}

/// One scheduled routine: its name, when it runs in plain words, where, and when next. A tap opens its sheet.
struct RoutineRow: View {
    let routine: Routine
    @Environment(AppModel.self) private var app

    var body: some View {
        Button { app.sheet = .routine(routine.id) } label: {
            HStack(spacing: RickSpacing.sm) {
                VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                    Text(verbatim: routine.name).font(.rickRowEmphasis).foregroundStyle(Color.rickTextPrimary).multilineTextAlignment(.leading)
                    Text(verbatim: scheduleLine).font(.rickCaption).foregroundStyle(Color.rickTextSecondary)
                    if let attention = RoutineAttention(routine) { Label { Text(attention.title) } icon: { Image(systemName: attention.symbol) }.font(.rickFootnote).foregroundStyle(attention.tone.color) }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: RickSpacing.md) { place; next }
                        VStack(alignment: .leading, spacing: RickSpacing.xxs) { place; next }
                    }
                    .font(.rickFootnote)
                    .foregroundStyle(Color.rickTextTertiary)
                }
                Spacer(minLength: RickSpacing.sm)
                RickChevron(open: false)
            }
            .frame(minHeight: RickSize.hitTarget)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityHint(Text("Opens the routine"))
    }

    /// A broken file has no schedule to speak of, so it says where the file is.
    private var scheduleLine: String {
        if let file = routine.file, file.summary.isBroken { return file.summary.displayPath }
        return routine.schedule.summary(in: routine.timeZone(system: .autoupdatingCurrent))
    }

    @ViewBuilder
    private var place: some View {
        if routine.options.location == .anyDevice { Label("Mac or iPhone", systemImage: "macbook.and.iphone") } else { Label("On your Mac", systemImage: "macbook") }
    }

    @ViewBuilder
    private var next: some View {
        if !routine.enabled {
            Label("Off", systemImage: "pause.circle")
        } else if routine.status == .snoozed {
            Label("Snoozed", systemImage: "moon.zzz")
        } else if let date = routine.nextAt {
            HStack(spacing: RickSpacing.xxs) { Text("Next"); NextRunText(date: date) }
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

/// One thing Rick is doing or waiting on for the person: a Mac task, an approval, or a routine that is due. Deny and Review for an approval, Stop for a task that runs.
struct WorkRow: View {
    let item: RoutinesModel.Item
    @Environment(AppModel.self) private var app
    @State private var denying = false
    @State private var confirmingStop = false

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            Button(action: open) { summary }.buttonStyle(.plain)
            actions
        }
        .padding(.vertical, RickSpacing.xs)
        .accessibilityElement(children: .contain)
    }

    private var summary: some View {
        HStack(alignment: .top, spacing: RickSpacing.sm) {
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                stateLabel
                Text(verbatim: item.title).font(.rickRowEmphasis).foregroundStyle(Color.rickTextPrimary).multilineTextAlignment(.leading)
                if !item.detail.isEmpty { Text(verbatim: item.detail).font(.rickCaption).foregroundStyle(Color.rickTextSecondary).lineLimit(3).multilineTextAlignment(.leading) }
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: RickSpacing.md) { placeLabel; started }
                    VStack(alignment: .leading, spacing: RickSpacing.xxs) { placeLabel; started }
                }
                .fixedSize(horizontal: false, vertical: true)
                .font(.rickFootnote)
                .foregroundStyle(Color.rickTextTertiary)
            }
            Spacer(minLength: 0)
            RickChevron(open: false).frame(minHeight: RickSize.hitTarget)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint(Text("Opens the details"))
    }

    private func open() {
        if let task = item.task { app.sheet = .macWork(task.id) }
        else if let approval = item.approval { app.sheet = .approval(approval.id) }
        else if let routine = item.routine { app.sheet = .routine(routine.id) }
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
