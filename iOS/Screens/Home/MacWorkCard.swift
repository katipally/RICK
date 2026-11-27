import RCore
import RDesign
import RPhone
import SwiftUI

/// A task on the Mac, in the thread. It finds its own task in the work snapshot by id, so a step landing redraws this card and not the transcript around it.
struct MacWorkCard: View {
    let taskID: TaskID
    /// Shown when the task has been pruned from the snapshot.
    let fallback: String
    @Environment(AppModel.self) private var app

    var body: some View {
        if let task = app.work.snapshot.tasks.first(where: { $0.id == taskID }) {
            Content(task: task, lastSeen: app.work.mac?.lastSeen)
        } else {
            Text(verbatim: fallback).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
        }
    }

    private struct Content: View {
        let task: MacTaskView
        let lastSeen: Date?
        @Environment(AppModel.self) private var app
        @State private var steps = Steps()

        /// The most finished steps the card lists. The full list is the sheet.
        private nonisolated static let visibleSteps = 3

        var body: some View {
            VStack(alignment: .leading, spacing: RickSpacing.md) {
                header
                titleRow
                if task.queued { waiting }
                if !steps.shown.isEmpty { stepList } else if !task.state.isTerminal, !task.progress.isEmpty { Text(verbatim: task.progress).font(.rickCaption).foregroundStyle(Color.rickTextSecondary) }
                if let fraction = steps.fraction { ProgressView(value: fraction).tint(Color.rickAccent) }
                if !task.state.isTerminal { action }
            }
            .rickCard(.tile, padding: RickSpacing.md, radius: RickRadius.panel)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text(verbatim: "\(String(localized: "On your Mac")), \(task.look.title), \(task.title)"))
            .task(id: task.updatedAt) {
                steps = Steps(await app.work.steps(of: task.id))
                app.thread.cardChanged(task.id)
            }
        }

        private var header: some View {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: RickSpacing.sm) { macLabel; Spacer(minLength: RickSpacing.sm); stateLabel }
                VStack(alignment: .leading, spacing: RickSpacing.xxs) { macLabel; stateLabel }
            }
        }

        private var macLabel: some View {
            Label("On your Mac", systemImage: "macbook")
                .font(.rickCaptionMedium)
                .textCase(.uppercase)
                .foregroundStyle(Color.rickTextTertiary)
        }

        private var stateLabel: some View {
            let look = task.look
            return Label(look.title, systemImage: look.symbol)
                .font(.rickCaptionMedium)
                .foregroundStyle(look.tone.color)
        }

        private var titleRow: some View {
            Button { app.sheet = .macWork(task.id) } label: {
                HStack(spacing: RickSpacing.sm) {
                    Text(verbatim: task.title).font(.rickRowEmphasis).foregroundStyle(Color.rickTextPrimary).multilineTextAlignment(.leading)
                    Spacer(minLength: RickSpacing.sm)
                    Image(systemName: "chevron.forward").font(.rickGlyph).foregroundStyle(Color.rickTextTertiary).flipsForRightToLeftLayoutDirection(true)
                }
                .frame(minHeight: RickSize.hitTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text("Opens the task"))
        }

        /// The Mac is not answering, so the task waits. Nothing failed.
        private var waiting: some View {
            HStack(alignment: .top, spacing: RickSpacing.sm) {
                Image(systemName: "moon.zzz").font(.rickCaption).foregroundStyle(Color.rickTextTertiary)
                VStack(alignment: .leading, spacing: RickSpacing.hair) {
                    Text("Waiting for your Mac.")
                    if let lastSeen {
                        HStack(spacing: RickSpacing.xxs) {
                            Text("Last seen")
                            RelativeTimeText(date: lastSeen)
                        }
                    }
                }
                .font(.rickCaption)
                .foregroundStyle(Color.rickTextSecondary)
            }
        }

        private var stepList: some View {
            VStack(alignment: .leading, spacing: RickSpacing.sm) {
                if steps.earlier > 0 { Text("\(steps.earlier) earlier steps").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
                ForEach(steps.shown) { step in
                    let look = step.look
                    HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                        Image(systemName: look.symbol).foregroundStyle(look.tint).frame(minWidth: RickSize.rowIcon)
                        Text(verbatim: step.title).foregroundStyle(step.kind == .plan ? Color.rickTextSecondary : Color.rickTextPrimary)
                        Spacer(minLength: RickSpacing.sm)
                        step.elapsed?.font(.rickFootnote).monospacedDigit().foregroundStyle(Color.rickTextTertiary)
                    }
                    .font(.rickCaption)
                    .accessibilityElement(children: .combine)
                }
            }
        }

        private var action: some View {
            let queued = task.state == .requested || task.queued
            return Button(role: queued ? nil : .destructive) {
                Task { await app.work.cancel(task.id) }
            } label: {
                (queued ? Text("Cancel") : Text("Stop")).frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
            }
            .buttonStyle(.rick(.secondary))
            .disabled(task.cancelRequested)
        }

        /// The last few finished steps, the next planned one, and how far along the plan is. O(steps), at most `WorkLimits.maxStepsPerTask`.
        private struct Steps: Equatable {
            var shown: [MacStepView] = []
            var earlier = 0
            var fraction: Double?

            init() {}

            init(_ all: [MacStepView]) {
                let past = all.filter { $0.kind != .plan }
                let ahead = all.count - past.count
                shown = Array(past.suffix(Content.visibleSteps))
                if let next = all.first(where: { $0.kind == .plan }) { shown.append(next) }
                earlier = past.count - shown.count + (ahead == 0 ? 0 : 1)
                fraction = ahead == 0 ? nil : Double(past.filter { $0.status == .ok }.count) / Double(past.count + ahead)
            }
        }
    }
}
