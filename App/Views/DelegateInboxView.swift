import RChat
import SwiftUI

/// The Tasks inbox: what needs you, what Rick is doing, and what it finished.
struct DelegateInboxView: View {
    let inbox: DelegateInbox
    var query = ""
    let canResumeInChat: Bool
    let onResumeInChat: (TaskRecord) -> Void
    @State private var showAllDone = false
    @Environment(\.settingsReport) private var report

    private static let doneShown = 8

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.lg) {
            if !query.isEmpty, DelegateInbox.Section.allCases.allSatisfy({ rows($0).isEmpty }) {
                RickEmptyState(symbol: "magnifyingglass", title: "No matches")
            } else if inbox.records.isEmpty {
                RickEmptyState(symbol: "tray", title: "Nothing delegated yet", message: "Ask Rick to start a task and carry on. It shows up here, and only interrupts you for a decision or when it is done.")
            }
            section(.needsYou, title: "Needs you")
            section(.running, title: "Running")
            section(.done, title: "Done")
        }
    }

    private func rows(_ kind: DelegateInbox.Section) -> [TaskRecord] {
        let all = inbox.rows(kind)
        let words = query.split(separator: " ")
        return words.isEmpty ? all : all.filter { record in words.allSatisfy { record.goal.localizedCaseInsensitiveContains($0) } }
    }

    @ViewBuilder private func section(_ kind: DelegateInbox.Section, title: LocalizedStringKey) -> some View {
        let all = rows(kind)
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

    var body: some View {
        let digest = inbox.digest(record.id)
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            HStack(alignment: .top, spacing: RickSpacing.sm) {
                InboxIcon(inbox: inbox, record: record).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: RickSpacing.hair) {
                    Text(record.goal).font(.rickRow).lineLimit(2)
                    Text(InboxText.statusLine(record, inbox: inbox)).font(.rickCaption).foregroundStyle(statusColor).lineLimit(2)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if !digest.plan.isEmpty { PlanProgress(plan: digest.plan) }
            if record.origin == TaskRecord.crewOrigin { CrewHelpers(inbox: inbox, crew: record) }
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

    private var statusColor: Color { InboxIcon.statusColor(record, inbox: inbox) }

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
                .help(record.origin != TaskRecord.backgroundOrigin && !canResumeInChat ? InboxText.resumeBlocked : "")
        }
        Button("Open") { inbox.opened = record.id }.accessibilityHint("Shows the plan, timeline and result")
    }

    private func resume() {
        if record.origin == TaskRecord.backgroundOrigin { report.perform { try await inbox.resume(record.id) } } else { onResumeInChat(record) }
    }
}

/// The helpers of a crew, one compact row each, and when Rick puts their results together.
struct CrewHelpers: View {
    let inbox: DelegateInbox
    let crew: TaskRecord

    var body: some View {
        let helpers = inbox.workers(of: crew)
        if !helpers.isEmpty {
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                ForEach(helpers) { CrewHelperRow(inbox: inbox, helper: $0, title: InboxText.helperTitle($0, among: helpers)) }
                if inbox.isActive(crew) {
                    Text("\(helpers.filter { !inbox.isActive($0) }.count) of \(helpers.count) done. Rick combines results when all finish").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                }
            }
        }
    }
}

struct CrewHelperRow: View {
    let inbox: DelegateInbox
    let helper: TaskRecord
    let title: String

    var body: some View {
        Button { inbox.opened = helper.id } label: {
            HStack(spacing: RickSpacing.sm) {
                InboxIcon(inbox: inbox, record: helper).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 0) {
                    Text(title).font(.rickRow).lineLimit(1)
                    Text(helper.status == .queued ? String(localized: "Waiting for a free slot") : InboxText.statusLine(helper, inbox: inbox))
                        .font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, RickSpacing.sm).padding(.vertical, RickSpacing.xs)
            .background(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous).fill(Color.rickWell))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityHint("Shows this helper's plan, timeline and result")
    }
}

/// Rick's mark while a task runs, a hand while it is held, else the symbol of its state.
struct InboxIcon: View {
    let inbox: DelegateInbox
    let record: TaskRecord
    @ScaledMetric(relativeTo: .body) private var iconSide = RickSize.rowMark

    var body: some View {
        if record.status == .running, inbox.holds[record.id] == nil {
            RickMark(state: .working).frame(width: iconSide, height: iconSide)
        } else {
            Image(systemName: inbox.holds[record.id] != nil ? "hand.raised.fill" : BackgroundTasksStrip.symbol(record.status, outcome: record.outcome))
                .foregroundStyle(inbox.holds[record.id] != nil ? Color.rickWarning : BackgroundTasksStrip.tint(record.status, outcome: record.outcome))
        }
    }

    @MainActor static func statusColor(_ record: TaskRecord, inbox: DelegateInbox) -> Color {
        if inbox.holds[record.id] != nil { return .rickWarning }
        return record.status == .completed ? .rickSuccess : .rickTextSecondary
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
            Text(domain ? "Wants to reach a new website" : "Asks to use \(InboxText.toolTitle(request.tool))").font(.rickCaption.weight(.semibold))
            ScrollView {
                Text(request.summary).font(request.tool == "shell" ? .rickMono : .rickCaption).foregroundStyle(Color.rickTextSecondary)
                    .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { textHeight = $0 }
            }
            .frame(maxHeight: min(textHeight, reviewCap))
            .scrollBounceBehavior(.basedOnSize)
            .rickScrollEdges()
            .accessibilityLabel(request.tool == "shell" ? "Exact command: \(request.summary)" : request.summary)
            Text("\(request.summary.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).count) lines, \(request.summary.count) characters")
                .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
            HStack(spacing: RickSpacing.sm) {
                Button("Deny", role: .destructive) { inbox.answer(approval, .deny) }
                Button("Allow") { inbox.answer(approval, .allowOnce) }.buttonStyle(.rick(.primary)).disabled(!armed)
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
                RickTextField("Your answer", text: $reply, onSubmit: send)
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

/// Time since the task began, counting up while it works and fixed once it ended.
struct Elapsed: View {
    let record: TaskRecord
    let live: Bool
    @Environment(\.rickContentHidden) private var hidden

    var body: some View {
        if live, !hidden {
            TimelineView(.periodic(from: .now, by: 1)) { context in Text(Self.format(context.date.timeIntervalSince(record.createdAt))) }
        } else if live {
            Text(Self.format(Date.now.timeIntervalSince(record.createdAt)))
        } else {
            Text(Self.format(record.updatedAt.timeIntervalSince(record.createdAt)))
        }
    }

    static func format(_ seconds: TimeInterval) -> String {
        Duration.seconds(max(Int(seconds), 0)).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .narrow, maximumUnitCount: 2))
    }
}

enum InboxText {
    static var resumeBlocked: String { String(localized: "Resuming a chat task needs the chat to be idle. Wait for Rick to finish its reply.") }

    /// A tool's id as a person reads it: "call_mcp_tool" is "Call mcp tool", "mcp" is "MCP".
    static func toolTitle(_ id: String) -> String {
        if id == "mcp" { return "MCP" }
        let words = id.split(separator: "_").joined(separator: " ")
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    /// Its role, numbered when several helpers share one; else how its goal begins.
    static func helperTitle(_ helper: TaskRecord, among helpers: [TaskRecord]) -> String {
        guard let role = helper.role else { return goalStart(helper) }
        let name = WorkerRole(id: role)?.title ?? toolTitle(role)
        let same = helpers.filter { $0.role == role }
        guard same.count > 1, let index = same.firstIndex(where: { $0.id == helper.id }) else { return name }
        return String(localized: "\(name) \(index + 1)")
    }

    private static func goalStart(_ record: TaskRecord) -> String {
        let words = record.goal.split(whereSeparator: \.isWhitespace).prefix(4).joined(separator: " ")
        return words.isEmpty ? String(localized: "Helper") : words
    }

    static func approvalSource(_ surface: Surface) -> String {
        switch surface {
        case .notch: String(localized: "you")
        case .cli: String(localized: "the command line")
        case .voice: String(localized: "your voice")
        case .policy: String(localized: "a saved rule")
        case .auto: String(localized: "auto-approval")
        case .timeout: String(localized: "a timeout")
        default: surface.rawValue
        }
    }

    static func resolved(_ decision: ApprovalDecision, by surface: Surface) -> String {
        let source = approvalSource(surface)
        return decision == .deny || decision == .denyAlways ? String(localized: "Denied by \(source)") : String(localized: "Allowed by \(source)")
    }

    static func helperEnded(_ outcome: TaskOutcome, summary: String) -> String {
        switch outcome {
        case .completed: String(localized: "Helper finished: \(summary)")
        case .needsReview: String(localized: "Helper finished, needs review: \(summary)")
        case .cancelled: String(localized: "Helper stopped: \(summary)")
        case .failed: String(localized: "Helper failed: \(summary)")
        case .interrupted: String(localized: "Helper was interrupted: \(summary)")
        case .modelUnavailable: String(localized: "Helper could not reach the model: \(summary)")
        case .limitReached: String(localized: "Helper stopped at its limit: \(summary)")
        }
    }

    /// What the task is doing or how it ended, in one line.
    @MainActor static func statusLine(_ record: TaskRecord, inbox: DelegateInbox) -> String {
        if let hold = inbox.holds[record.id] { return hold.parked ? String(localized: "You have control") : String(localized: "Pausing after this step") }
        if let approval = inbox.approvals(for: record.id).first { return String(localized: "Waiting for your approval: \(approval.request.headline)") }
        if let question = inbox.question(of: record) { return String(localized: "Asking you: \(question)") }
        if record.status.isWorking || record.status == .queued {
            if let tool = record.pendingTool { return String(localized: "Using \(toolTitle(tool)). \(firstLine(record.progress))") }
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
