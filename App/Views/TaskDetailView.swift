import AppKit
import RChat
import RComputer
import SwiftUI

/// One delegated task opened up: its plan, a live look at the window it works in, the timeline of what happened, and the result.
struct TaskDetailView: View {
    let inbox: DelegateInbox
    let id: TaskID
    let canResumeInChat: Bool
    let onResumeInChat: (TaskRecord) -> Void
    @State private var events: [EventEnvelope] = []
    @Environment(\.rickContentHidden) private var hidden
    @Environment(\.settingsReport) private var report

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.lg) {
            Button { inbox.opened = nil } label: { Label("Tasks", systemImage: "chevron.left") }
                .buttonStyle(.rick(.ghost, size: .compact)).accessibilityHint("Back to the task list")
            if let record = inbox.records.first(where: { $0.id == id }) {
                content(record)
            } else {
                RickEmptyState(symbol: "questionmark.folder", title: "This task is gone", message: "Rick keeps the latest tasks only.")
            }
        }
        .task(id: TimelineFeed(hidden: hidden, active: inbox.records.first { $0.id == id }.map(inbox.isActive) == true)) {
            while !hidden, !Task.isCancelled {
                let fresh = await inbox.events(of: id, since: events.last?.seq)
                if !fresh.isEmpty { events = Array((events + fresh).suffix(200)) }
                guard inbox.records.first(where: { $0.id == id }).map(inbox.isActive) == true else { return }
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
    }

    /// What restarts the timeline poll: the view coming back on screen, or the task becoming active again after Resume.
    private struct TimelineFeed: Equatable { let hidden: Bool; let active: Bool }

    @ViewBuilder private func content(_ record: TaskRecord) -> some View {
        let digest = inbox.digest(id)
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            HStack(alignment: .firstTextBaseline) {
                Text(InboxText.statusLine(record, inbox: inbox)).font(.rickCaption).foregroundStyle(Color.rickTextSecondary)
                Spacer(minLength: RickSpacing.sm)
                TargetBadge(target: inbox.target(of: record))
            }
            Text(record.goal).font(.rickRow).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: RickSpacing.sm) {
                Elapsed(record: record, live: inbox.isActive(record)).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                Text("Attempt \(record.attempts)").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
            }
            TaskDecisions(inbox: inbox, record: record)
            TakeoverBanner(inbox: inbox, id: id)
            controls(record)
        }
        .controlSize(.small)
        switch inbox.target(of: record) {
        case .sandbox: if inbox.isActive(record) { TaskLiveView(inbox: inbox, id: id, sandboxed: true) }
        default: if inbox.controllable.contains(id) { TaskLiveView(inbox: inbox, id: id) }
        }
        if !digest.plan.isEmpty { plan(digest.plan) }
        result(record)
        timeline
    }

    private func controls(_ record: TaskRecord) -> some View {
        HStack(spacing: RickSpacing.sm) {
            if inbox.controllable.contains(id), inbox.holds[id] == nil { Button("Take over") { inbox.takeOver(id) } }
            if record.status != .completed, inbox.isActive(record) || record.status == .needsInput { Button("Stop") { report.perform { try await inbox.stop(id) } } }
            if inbox.canResume(record) {
                Button("Resume with fresh observation") {
                    if record.origin == TaskRecord.backgroundOrigin { report.perform { try await inbox.resume(id) } } else { onResumeInChat(record) }
                }
                .disabled(record.origin != TaskRecord.backgroundOrigin && !canResumeInChat)
            }
        }
    }

    private func plan(_ steps: [DelegateInbox.PlanItem]) -> some View {
        SettingsSection("Plan") {
            ForEach(steps) { step in
                HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                    Image(systemName: step.state == .done ? "checkmark.circle.fill" : step.state == .active ? "circle.dotted.circle" : "circle")
                        .foregroundStyle(step.state == .done ? Color.rickSuccess : step.state == .active ? Color.rickAccent : Color.rickTextTertiary).accessibilityHidden(true)
                    Text(step.text).font(.rickCaption).foregroundStyle(step.state == .pending ? Color.rickTextSecondary : Color.rickTextPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
                .accessibilityValue(step.state == .done ? "Done" : step.state == .active ? "In progress" : "To do")
            }
        }
    }

    @ViewBuilder private func result(_ record: TaskRecord) -> some View {
        if !record.report.isEmpty || record.verification != nil || !inbox.isActive(record) {
            SettingsSection("Result") {
                if record.report.isEmpty && !inbox.isActive(record) {
                    Text(record.progress).font(.rickCaption).foregroundStyle(Color.rickTextSecondary).textSelection(.enabled)
                } else if !record.report.isEmpty {
                    Text(record.report).font(.rickCaption).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                if let review = record.verification {
                    Text("Completion review: \(review.evidence)").font(.rickCaption).foregroundStyle(review.satisfied ? Color.rickSuccess : Color.rickWarning).textSelection(.enabled)
                }
            }
        }
    }

    @ViewBuilder private var timeline: some View {
        let rows = TimelineRow.rows(from: events)
        SettingsSection("Timeline") {
            if rows.isEmpty { Text("Nothing yet.").settingsFootnote() }
            ForEach(rows) { row in
                HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                    Text(row.at, style: .time).font(.rickFootnote).monospacedDigit().foregroundStyle(Color.rickTextTertiary)
                    Image(systemName: row.symbol).font(.rickGlyph).foregroundStyle(row.tone.color).accessibilityHidden(true)
                    Text(row.text).font(.rickCaption).foregroundStyle(Color.rickTextPrimary).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                .accessibilityElement(children: .combine)
            }
        }
    }
}

/// A look at the window the task is working in, or at its sandbox VM's screen, a still every couple of seconds while this view is on screen.
struct TaskLiveView: View {
    let inbox: DelegateInbox
    let id: TaskID
    var sandboxed = false
    @State private var image: NSImage?
    @State private var latest: Data?
    @State private var app: String?
    @State private var problem: String?
    @Environment(\.rickContentHidden) private var hidden

    private static let interval = Duration.seconds(2)

    var body: some View {
        SettingsSection("Live view") {
            if let image {
                Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous))
                    .accessibilityLabel(app.map { "Live view of \($0)" } ?? "Live view")
            }
            Text(problem ?? (image == nil ? String(localized: "Waiting for the first look.") : (app.map { String(localized: "\($0), updated every couple of seconds while this is open.") } ?? "")))
                .settingsFootnote(problem == nil ? .rickTextTertiary : .rickWarning)
        }
        .task(id: hidden) {
            while !hidden, !Task.isCancelled {
                await look()
                do { try await Task.sleep(for: Self.interval) } catch { return }
            }
        }
    }

    private func look() async {
        do {
            let png: Data, name: String?
            if sandboxed {
                guard let data = try await inbox.sandboxScreen(of: id) else { problem = String(localized: "The sandbox VM is not running yet."); return }
                (png, name) = (data, String(localized: "Sandbox VM"))
            } else {
                guard let target = TaskControl.shared.target(for: id) else { problem = String(localized: "This task has not opened an app window yet."); return }
                let shot = try await LiveWindow.shot(of: target)
                (png, name) = (shot.png, shot.appName)
            }
            guard !Task.isCancelled else { return }
            if png != latest { latest = png; image = NSImage(data: png) }
            app = name
            problem = nil
        } catch is CancellationError {
        } catch {
            problem = error.localizedDescription
        }
    }
}

/// One line of a task's story, made from an event.
struct TimelineRow: Identifiable {
    let id: UInt64
    let at: Date
    let symbol: String
    let tone: SettingsTone
    let text: String

    static func rows(from events: [EventEnvelope]) -> [TimelineRow] {
        events.compactMap { envelope -> TimelineRow? in
            func row(_ symbol: String, _ text: String, _ tone: SettingsTone = .neutral) -> TimelineRow {
                TimelineRow(id: envelope.seq, at: envelope.at, symbol: symbol, tone: tone, text: String(text.prefix(220)))
            }
            switch envelope.event {
            case .taskCreated: return row("play.circle", String(localized: "Started"))
            case .turnStarted(let attempt) where attempt > 1: return row("arrow.clockwise", String(localized: "Attempt \(attempt) started"))
            case .toolFinished(let name, _, let status, let result, let ms):
                let took = ms.map { " · " + Duration.milliseconds($0).formatted(.units(allowed: [.seconds, .milliseconds], width: .narrow, maximumUnitCount: 1)) } ?? ""
                let failed = status == .failed || status == .denied
                return row(failed ? "xmark.circle" : "checkmark.circle", name + (result.map { $0.isEmpty ? "" : ": " + InboxText.firstLine($0) } ?? "") + took, failed ? .warning : .neutral)
            case .approvalRequested(_, let tool, _, let summary, _, _): return row("hand.raised", String(localized: "Asked to allow \(tool): \(InboxText.firstLine(summary))"), .warning)
            case .approvalResolved(_, let decision, let by): return row("checkmark.shield", String(localized: "\(decision == .deny ? "Denied" : "Allowed") by \(by.rawValue)"))
            case .question(_, let text, _): return row("questionmark.bubble", String(localized: "Asked you: \(text)"), .warning)
            case .steered(let text): return row("arrowshape.turn.up.left", String(localized: "You added: \(text)"))
            case .notice(let text): return row("info.circle", text)
            case .childStarted(_, let goal): return row("person.2", String(localized: "Started a helper: \(goal)"))
            case .childEnded(_, let outcome, let summary): return row("person.2", String(localized: "Helper \(outcome.rawValue): \(summary)"))
            case .retrying(_, _, let reason): return row("arrow.clockwise", String(localized: "Trying again: \(reason)"))
            case .failed(let message): return row("exclamationmark.triangle", message, .error)
            case .turnEnded(let status, _): return row(status == .completed ? "checkmark.circle.fill" : "stop.circle", BackgroundTasksStrip.status(status), status == .completed ? .success : .neutral)
            default: return nil
            }
        }
    }
}
