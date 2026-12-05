import RCore
import RDesign
import RPhone
import SwiftUI

/// One piece of Mac work in full: where it runs and how it is going, what done means, every step with how long it took, and the way to stop it.
struct MacWorkSheet: View {
    private let taskID: TaskID
    @Environment(AppModel.self) private var app
    @State private var steps: [MacStepView] = []
    @State private var sending = false
    @State private var failure: String?

    init(task: TaskID) { taskID = task }

    private var task: MacTaskView? { app.work.snapshot.tasks.first { $0.id == taskID } }

    var body: some View {
        Group {
            if let task, !task.state.isTerminal {
                RickSheet("Mac work") { content(task) } actions: { actions(task) }
            } else if let task {
                RickSheet("Mac work") { content(task) }
            } else {
                RickSheet("Mac work") {
                    Text("This task is no longer available.").font(.rickBody).foregroundStyle(Color.rickTextSecondary)
                }
            }
        }
        .task(id: task?.updatedAt) { steps = await app.work.steps(of: taskID) }
        .liveWhilePresented(task.map { !$0.state.isTerminal } ?? false, work: app.work)
    }

    private func content(_ task: MacTaskView) -> some View {
        VStack(alignment: .leading, spacing: RickSpacing.lg) {
            VStack(alignment: .leading, spacing: RickSpacing.sm) {
                Text(verbatim: task.title).font(.rickTitle).foregroundStyle(Color.rickTextPrimary)
                header(task)
                if task.queued { waiting }
                if !task.state.isTerminal, !task.progress.isEmpty { Text(verbatim: task.progress).font(.rickCaption).foregroundStyle(Color.rickTextSecondary) }
            }
            if let doneWhen = task.doneWhen, !doneWhen.isEmpty {
                VStack(alignment: .leading, spacing: RickSpacing.xs) {
                    Text("Done when").font(.rickCaptionMedium).foregroundStyle(Color.rickTextSecondary)
                    Text(verbatim: doneWhen).font(.rickBody).foregroundStyle(Color.rickTextPrimary).textSelection(.enabled)
                }
            }
            if !steps.isEmpty { timeline(task) }
            if !task.state.isTerminal {
                Label("If you touch the Mac's keyboard or trackpad, Rick pauses and hands control back.", systemImage: "keyboard")
                    .font(.rickFootnote)
                    .foregroundStyle(Color.rickTextSecondary)
            }
        }
        .accessibilityElement(children: .contain)
    }

    private func header(_ task: MacTaskView) -> some View {
        let look = task.look
        let device = task.deviceName ?? app.work.mac?.name
        let state = Label(look.title, systemImage: look.symbol).font(.rickCaptionMedium).foregroundStyle(look.tone.color)
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: RickSpacing.sm) { place(device); state }
            VStack(alignment: .leading, spacing: RickSpacing.xxs) { place(device); state }
        }
    }

    @ViewBuilder
    private func place(_ device: String?) -> some View {
        if let device { Text("On \(device)").font(.rickCaption).foregroundStyle(Color.rickTextSecondary) }
    }

    /// The Mac is not answering, so the task waits. Nothing failed.
    private var waiting: some View {
        HStack(alignment: .top, spacing: RickSpacing.sm) {
            Image(systemName: "moon.zzz").foregroundStyle(Color.rickTextTertiary)
            VStack(alignment: .leading, spacing: RickSpacing.hair) {
                Text("Waiting for your Mac.")
                if let lastSeen = app.work.mac?.lastSeen {
                    HStack(spacing: RickSpacing.xxs) {
                        Text("Last seen")
                        RelativeTimeText(date: lastSeen)
                    }
                }
            }
        }
        .font(.rickCaption)
        .foregroundStyle(Color.rickTextSecondary)
    }

    private func timeline(_ task: MacTaskView) -> some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            Text("Steps").font(.rickCaptionMedium).foregroundStyle(Color.rickTextSecondary)
            if task.stepCount > steps.count { Text("\(task.stepCount - steps.count) earlier steps").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
            LazyVStack(alignment: .leading, spacing: RickSpacing.md) {
                ForEach(steps) { StepRow(step: $0) }
            }
        }
    }

    // MARK: stopping

    @ViewBuilder
    private func actions(_ task: MacTaskView) -> some View {
        let queued = task.state == .requested || task.queued
        let label: LocalizedStringKey = task.cancelRequested ? "Stopping" : queued ? "Cancel" : "Stop"
        VStack(spacing: RickSpacing.sm) {
            SheetFailure(text: failure)
            if task.state == .requested && !task.cancelRequested {
                Button { runOnPhone(task) } label: {
                    Label("Run on iPhone instead", systemImage: "iphone").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
                }
                .buttonStyle(.rick(.secondary))
                .disabled(sending)
            }
            Button(role: queued ? nil : .destructive) { stop(task.id) } label: {
                Text(label).frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
            }
            .buttonStyle(.rick(.secondary))
            .disabled(task.cancelRequested || sending)
        }
    }

    private func stop(_ id: TaskID) {
        guard !sending else { return }
        sending = true
        Task {
            await app.work.cancel(id)
            failure = app.work.failure
            sending = false
        }
    }

    /// The same move as the card's: on success the request is back here and its chat is showing, so the sheet closes.
    private func runOnPhone(_ task: MacTaskView) {
        guard !sending else { return }
        sending = true
        Task {
            failure = await app.runOnPhone(task)
            sending = false
            if failure == nil { app.sheet = nil }
        }
    }

    private struct StepRow: View {
        let step: MacStepView
        @Environment(\.dynamicTypeSize) private var typeSize

        var body: some View {
            let look = step.look
            let elapsed = step.elapsed?.font(.rickFootnote).monospacedDigit().foregroundStyle(Color.rickTextTertiary).fixedSize()
            return HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                Image(systemName: look.symbol).foregroundStyle(look.tint).frame(minWidth: RickSize.rowIcon).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: RickSpacing.hair) {
                    Text(verbatim: step.title).font(.rickCaption).foregroundStyle(step.kind == .plan ? Color.rickTextSecondary : Color.rickTextPrimary)
                    if let detail = step.detail, !detail.isEmpty { Text(verbatim: detail).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
                    if typeSize.isAccessibilitySize { elapsed }
                }
                if !typeSize.isAccessibilitySize {
                    Spacer(minLength: RickSpacing.sm)
                    elapsed
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityValue(look.word)
        }
    }
}
