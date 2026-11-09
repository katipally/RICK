import RChat
import SwiftUI

/// The Tasks inbox: what needs you, what Rick is doing, and what it finished.
struct DelegateInboxView: View {
    let inbox: DelegateInbox
    let canResumeInChat: Bool
    let onResumeInChat: (TaskRecord) -> Void
    @State private var showAllDone = false
    @Environment(\.settingsReport) private var report

    private static let doneShown = 8

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.lg) {
            if inbox.records.isEmpty {
                RickEmptyState(symbol: "tray", title: "Nothing delegated yet", message: "Ask Rick to start a task and carry on. It shows up here, and only interrupts you for a decision or when it is done.")
            }
            section(.needsYou, title: "Needs you")
            section(.running, title: "Running")
            section(.done, title: "Done")
        }
    }

    @ViewBuilder private func section(_ kind: DelegateInbox.Section, title: LocalizedStringKey) -> some View {
        let all = inbox.rows(kind)
        let shown = kind == .done && !showAllDone ? Array(all.prefix(Self.doneShown)) : all
        if !all.isEmpty {
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                RickSectionHeader(title: title)
                ForEach(shown) { record in
                    InboxRow(inbox: inbox, record: record, canResumeInChat: canResumeInChat, onResumeInChat: onResumeInChat)
                }
                if kind == .done, all.count > Self.doneShown {
                    Button(showAllDone ? "Show fewer" : "Show \(all.count - Self.doneShown) more") { showAllDone.toggle() }
                        .buttonStyle(.rick(.ghost, size: .compact))
                }
            }
        }
    }
}

/// One delegated task: its goal, what it is doing now, its steps, and what the person can do about it.
struct InboxRow: View {
    let inbox: DelegateInbox
    let record: TaskRecord
    let canResumeInChat: Bool
    let onResumeInChat: (TaskRecord) -> Void
    @Environment(\.settingsReport) private var report
    @ScaledMetric(relativeTo: .body) private var iconSide = RickSize.rowMark

    var body: some View {
        let digest = inbox.digest(record.id)
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            HStack(alignment: .top, spacing: RickSpacing.sm) {
                icon.accessibilityHidden(true)
                VStack(alignment: .leading, spacing: RickSpacing.hair) {
                    Text(record.goal).font(.rickRow).lineLimit(2)
                    Text(InboxText.statusLine(record, inbox: inbox)).font(.rickCaption).foregroundStyle(statusColor).lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                TargetBadge(target: inbox.target(of: record))
            }
            if !digest.plan.isEmpty { PlanProgress(plan: digest.plan) }
            TaskDecisions(inbox: inbox, record: record)
            TakeoverBanner(inbox: inbox, id: record.id)
            HStack(spacing: RickSpacing.sm) {
                Elapsed(record: record, live: inbox.isActive(record)).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                Spacer(minLength: 0)
                actions
            }
        }
        .controlSize(.small)
        .rickCard()
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var icon: some View {
        if record.status == .running, inbox.holds[record.id] == nil {
            RickMark(state: .working).frame(width: iconSide, height: iconSide)
        } else {
            Image(systemName: inbox.holds[record.id] != nil ? "hand.raised.fill" : BackgroundTasksStrip.symbol(record.status, outcome: record.outcome))
                .foregroundStyle(inbox.holds[record.id] != nil ? Color.rickWarning : BackgroundTasksStrip.tint(record.status, outcome: record.outcome))
        }
    }

    private var statusColor: Color {
        if inbox.holds[record.id] != nil { return .rickWarning }
        return record.status == .completed ? .rickSuccess : .rickTextSecondary
    }

    @ViewBuilder private var actions: some View {
        if inbox.controllable.contains(record.id), inbox.holds[record.id] == nil {
            Button("Take over") { inbox.takeOver(record.id) }.accessibilityHint("Pauses this task so you can use the Mac yourself")
        }
        if record.status != .completed, inbox.isActive(record) || record.status == .needsInput {
            Button("Stop") { report.perform { try await inbox.stop(record.id) } }.accessibilityHint("Stops this task")
        }
        if inbox.canResume(record) {
            Button("Resume") { resume() }.accessibilityHint("Starts again from a fresh look at where it left off")
                .disabled(record.origin != TaskRecord.backgroundOrigin && !canResumeInChat)
        }
        Button("Open") { inbox.opened = record.id }.accessibilityHint("Shows the plan, timeline and result")
    }

    private func resume() {
        if record.origin == TaskRecord.backgroundOrigin { report.perform { try await inbox.resume(record.id) } } else { onResumeInChat(record) }
    }
}

/// The approvals and the question a task waits on, answerable in place.
struct TaskDecisions: View {
    let inbox: DelegateInbox
    let record: TaskRecord

    var body: some View {
        ForEach(inbox.approvals(for: record.id)) { ApprovalCard(inbox: inbox, approval: $0) }
        if let question = inbox.question(of: record) { QuestionCard(inbox: inbox, id: record.id, question: question, options: inbox.digest(record.id).options) }
    }
}

struct ApprovalCard: View {
    let inbox: DelegateInbox
    let approval: PendingApproval
    @State private var armed = false
    @State private var textHeight: CGFloat = 0
    @ScaledMetric(relativeTo: .caption) private var reviewCap: CGFloat = 180

    var body: some View {
        let request = approval.request
        let domain = request.tool == "sentinel"
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            Text(domain ? "Wants to reach a new website" : "Asks to allow \(request.tool) \(request.action)").font(.rickCaption.weight(.semibold))
            ScrollView {
                Text(request.summary).font(request.tool == "shell" ? .rickMono : .rickCaption).foregroundStyle(Color.rickTextSecondary)
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { textHeight = $0 }
            }
            .frame(maxHeight: min(textHeight, reviewCap))
            .scrollBounceBehavior(.basedOnSize)
            .accessibilityLabel(request.tool == "shell" ? "Exact command: \(request.summary)" : request.summary)
            Text("\(request.summary.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count) lines, \(request.summary.count) characters")
                .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
            HStack(spacing: RickSpacing.sm) {
                Button("Deny", role: .destructive) { inbox.answer(approval, .deny) }
                Button(domain ? "Allow once" : "Approve") { inbox.answer(approval, .allowOnce) }.buttonStyle(.rick(.primary)).disabled(!armed)
                if domain, !request.askEveryTime { Button("Allow this domain") { inbox.answer(approval, .alwaysAllow) }.disabled(!armed) }
            }
        }
        .padding(RickSpacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous).fill(Color.rickWarning.opacity(RickOpacity.wash)))
        .task(id: approval.id) {
            inbox.markShown(approval)
            armed = inbox.armed(approval)
            if !armed { try? await Task.sleep(for: Risk.armingDelay); armed = true }
        }
    }
}

struct QuestionCard: View {
    let inbox: DelegateInbox
    let id: TaskID
    let question: String
    let options: [String]
    @State private var reply = ""

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            Text("Asks you").font(.rickCaption.weight(.semibold))
            Text(question).font(.rickCaption).foregroundStyle(Color.rickTextSecondary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            ForEach(options, id: \.self) { option in Button(option) { inbox.reply(id, option) } }
            HStack(spacing: RickSpacing.sm) {
                TextField("Your answer", text: $reply).rickField().onSubmit(send)
                Button("Answer", action: send).buttonStyle(.rick(.primary)).disabled(reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(RickSpacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous).fill(Color.rickWarning.opacity(RickOpacity.wash)))
    }

    private func send() {
        inbox.reply(id, reply)
        reply = ""
    }
}

/// "You have control" while the person holds a task, with the way to give it back.
struct TakeoverBanner: View {
    let inbox: DelegateInbox
    let id: TaskID

    var body: some View {
        if let hold = inbox.holds[id] {
            HStack(spacing: RickSpacing.sm) {
                Image(systemName: "hand.raised.fill").foregroundStyle(Color.rickWarning).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: RickSpacing.hair) {
                    Text(hold.parked ? "You have control" : "Pausing after this step").font(.rickCaption.weight(.semibold))
                    Text(hold.reason == .hand ? "Rick saw your keyboard or mouse and stopped. It carries on after \(Int(TaskControl.handQuiet)) quiet seconds or when you hand back." : "Rick does nothing until you hand it back.").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                Button("Hand back") { inbox.handBack(id) }.buttonStyle(.rick(.primary)).accessibilityHint("Rick looks at the screen again, then carries on")
            }
            .padding(RickSpacing.sm)
            .background(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous).fill(Color.rickWarning.opacity(RickOpacity.wash)))
            .accessibilityElement(children: .contain)
        }
    }
}

struct PlanProgress: View {
    let plan: [DelegateInbox.PlanItem]

    var body: some View {
        let done = plan.filter { $0.state == .done }.count
        VStack(alignment: .leading, spacing: RickSpacing.hair) {
            ProgressView(value: Double(done), total: Double(max(plan.count, 1)))
            Text("\(done) of \(plan.count) steps" + (plan.first { $0.state == .active }.map { " · " + $0.text } ?? ""))
                .font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

struct TargetBadge: View {
    let target: TaskTarget

    var body: some View {
        let sandbox = target == .sandbox
        Label(sandbox ? "Sandbox" : "Mac", systemImage: sandbox ? "shippingbox" : "desktopcomputer")
            .font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).labelStyle(.titleAndIcon)
            .padding(.horizontal, RickSpacing.xs).padding(.vertical, RickSpacing.hair)
            .background(Capsule().fill(Color.rickSurfaceHover))
            .accessibilityLabel(sandbox ? "Runs in a sandbox" : "Runs on this Mac")
    }
}

/// Time since the task began, counting up while it works and fixed once it ended.
struct Elapsed: View {
    let record: TaskRecord
    let live: Bool

    var body: some View {
        if live {
            TimelineView(.periodic(from: .now, by: 1)) { context in Text(Self.format(context.date.timeIntervalSince(record.createdAt))) }
        } else {
            Text(Self.format(record.updatedAt.timeIntervalSince(record.createdAt)))
        }
    }

    static func format(_ seconds: TimeInterval) -> String {
        Duration.seconds(max(Int(seconds), 0)).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2))
    }
}

enum InboxText {
    /// What the task is doing or how it ended, in one line.
    @MainActor static func statusLine(_ record: TaskRecord, inbox: DelegateInbox) -> String {
        if let hold = inbox.holds[record.id] { return hold.parked ? String(localized: "You have control") : String(localized: "Pausing after this step") }
        if let approval = inbox.approvals(for: record.id).first { return String(localized: "Waiting for your approval: \(approval.request.headline)") }
        if let question = inbox.question(of: record) { return String(localized: "Asking you: \(question)") }
        if record.status.isWorking || record.status == .queued {
            if let tool = record.pendingTool { return String(localized: "Using \(tool). \(firstLine(record.progress))") }
            return firstLine(record.progress)
        }
        return label(record)
    }

    static func firstLine(_ text: String) -> String { text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text }

    static func label(_ record: TaskRecord) -> String {
        switch (record.status, record.outcome) {
        case (.completed, _): String(localized: "Completed with end-state evidence")
        case (_, .interrupted?): String(localized: "Interrupted: review before resuming")
        case (_, .needsReview?): String(localized: "Needs review: completion unconfirmed")
        case (.queued, _): String(localized: "Restarted before acting: ready to rerun")
        case (.running, _): String(localized: "Running")
        case (.needsApproval, _): String(localized: "Waiting for your approval")
        case (.cancelled, _): String(localized: "Stopped")
        case (.failed, .limitReached?): String(localized: "Stopped at its limit")
        case (.failed, _): String(localized: "Failed")
        default: String(localized: "Waiting: continues by itself when its wait ends")
        }
    }
}
