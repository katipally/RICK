import AppKit
import ImageIO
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
            Button { inbox.opened = nil } label: { Label("Activity", systemImage: "chevron.left") }
                .buttonStyle(.rick(.ghost, size: .compact)).accessibilityHint("Back to Activity")
            if let record = inbox.records.first(where: { $0.id == id }) {
                content(record)
            } else {
                RickEmptyState(symbol: "questionmark.folder", title: "This task is gone", message: "Rick keeps the latest tasks only.")
            }
        }
        .task(id: TimelineFeed(hidden: hidden, active: inbox.records.first { $0.id == id }.map(inbox.isActive) == true)) {
            guard !hidden else { return }
            await ChangeFeed.follow([.rickTasksChanged]) {
                let fresh = await inbox.events(of: id, since: events.last?.seq)
                if !fresh.isEmpty { events = Array((events + fresh).suffix(200)) }
            }
        }
    }

    /// What restarts the timeline feed: the view coming back on screen, or the task becoming active again after Resume.
    private struct TimelineFeed: Equatable { let hidden: Bool; let active: Bool }

    @ViewBuilder private func content(_ record: TaskRecord) -> some View {
        let digest = inbox.digest(id)
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            Text(InboxText.statusLine(record, inbox: inbox)).font(.rickCaption).foregroundStyle(Color.rickTextSecondary)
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
        if inbox.controllable.contains(id) { TaskLiveView(inbox: inbox, id: id) }
        if record.origin == TaskRecord.crewOrigin, !inbox.workers(of: record).isEmpty { SettingsSection("Helpers") { CrewHelpers(inbox: inbox, crew: record) } }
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
                .help(record.origin != TaskRecord.backgroundOrigin && !canResumeInChat ? InboxText.resumeBlocked : "")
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
            if rows.isEmpty { RickEmptyState(inline: "Nothing yet.") }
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

/// A look at the window the task is working in, a still every couple of seconds while this view is on screen.
struct TaskLiveView: View {
    let inbox: DelegateInbox
    let id: TaskID
    @State private var image: NSImage?
    /// Identifies the PNG on screen, so a frame that has not changed is never decoded again.
    @State private var latest: Int?
    @State private var width: CGFloat = 0
    @State private var app: String?
    @State private var problem: String?
    @Environment(\.rickContentHidden) private var hidden
    @Environment(\.displayScale) private var displayScale

    private static let interval = Duration.seconds(2)

    var body: some View {
        SettingsSection("Live view") {
            if let image {
                Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: .infinity)
                    .clipShape(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous))
                    .accessibilityLabel(app.map { String(localized: "Live view of \($0)") } ?? String(localized: "Live view"))
            }
            Text(problem ?? (image == nil ? String(localized: "Waiting for the first look.") : (app.map { String(localized: "\($0), updated every couple of seconds while this is open.") } ?? "")))
                .settingsFootnote(problem == nil ? .rickTextTertiary : .rickWarning)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .task(id: hidden) {
            while !hidden, !Task.isCancelled {
                await look()
                do { try await Task.sleep(for: Self.interval) } catch { return }
            }
        }
    }

    private func look() async {
        do {
            guard let target = TaskControl.shared.target(for: id) else { problem = String(localized: "This task has not opened an app window yet."); return }
            guard let shot = try await LiveWindow.shot(of: target), !Task.isCancelled else { return }
            let (png, last, pixels) = (shot.png, latest, max(width, NotchMetrics.readingWidth) * displayScale)
            if let frame = await Task.detached(priority: .utility, operation: { Self.decode(png, unless: last, maxPixels: pixels) }).value {
                latest = frame.stamp
                image = NSImage(cgImage: frame.image, size: NSSize(width: CGFloat(frame.image.width) / displayScale, height: CGFloat(frame.image.height) / displayScale))
            }
            app = shot.appName
            problem = nil
        } catch is CancellationError {
        } catch {
            problem = error.localizedDescription
        }
    }
}

extension TaskLiveView {
    /// The frame downsampled to what the view can show, or nil when it is the one `last` stands for. The stamp is the byte count and a hash, so a still window costs one pass over the bytes and no decode. O(bytes).
    fileprivate nonisolated static func decode(_ png: Data, unless last: Int?, maxPixels: CGFloat) -> (stamp: Int, image: CGImage)? {
        var hasher = Hasher()
        hasher.combine(png.count)
        hasher.combine(png)
        let stamp = hasher.finalize()
        guard stamp != last, let source = CGImageSourceCreateWithData(png as CFData, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: maxPixels]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { (stamp, $0) }
    }
}

/// One line of a task's story, made from an event.
struct TimelineRow: Identifiable {
    let id: UInt64
    let at: Date
    let symbol: String
    let tone: RickTone
    let text: String

    static func rows(from events: [EventEnvelope]) -> [TimelineRow] {
        events.compactMap { envelope -> TimelineRow? in
            func row(_ symbol: String, _ text: String, _ tone: RickTone = .neutral) -> TimelineRow {
                TimelineRow(id: envelope.seq, at: envelope.at, symbol: symbol, tone: tone, text: String(text.prefix(220)))
            }
            switch envelope.event {
            case .taskCreated: return row("play.circle", String(localized: "Started"))
            case .turnStarted(let attempt) where attempt > 1: return row("arrow.clockwise", String(localized: "Attempt \(attempt) started"))
            case .toolFinished(let name, _, let status, let result, let ms):
                let took = ms.map { " · " + Duration.milliseconds($0).formatted(.units(allowed: [.seconds, .milliseconds], width: .narrow, maximumUnitCount: 1)) } ?? ""
                let failed = status == .failed || status == .denied
                return row(failed ? "xmark.circle" : "checkmark.circle", InboxText.toolTitle(name) + (result.map { $0.isEmpty ? "" : ": " + InboxText.firstLine($0) } ?? "") + took, failed ? .warning : .neutral)
            case .approvalRequested(_, let tool, _, let summary, _, _): return row("hand.raised", String(localized: "Asked to allow \(InboxText.toolTitle(tool)): \(InboxText.firstLine(summary))"), .warning)
            case .approvalResolved(_, let decision, let by): return row("checkmark.shield", InboxText.resolved(decision, by: by))
            case .question(_, let text, _): return row("questionmark.bubble", String(localized: "Asked you: \(text)"), .warning)
            case .steered(let text): return row("arrowshape.turn.up.left", String(localized: "You added: \(text)"))
            case .notice(let text): return row("info.circle", text)
            case .childStarted(_, let goal): return row("person.2", String(localized: "Started a helper: \(goal)"))
            case .childEnded(_, let outcome, let summary): return row("person.2", InboxText.helperEnded(outcome, summary: summary))
            case .retrying(_, _, let reason): return row("arrow.clockwise", String(localized: "Trying again: \(reason)"))
            case .failed(let message): return row("exclamationmark.triangle", message, .error)
            case .turnEnded(let status, _): return row(status == .completed ? "checkmark.circle.fill" : "stop.circle", BackgroundTasksStrip.status(status), status == .completed ? .success : .neutral)
            default: return nil
            }
        }
    }
}
