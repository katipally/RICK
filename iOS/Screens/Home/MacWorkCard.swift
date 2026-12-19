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
            Content(task: task, mac: app.work.mac)
        } else {
            Text(verbatim: fallback).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
        }
    }

    private struct Content: View {
        let task: MacTaskView
        let mac: MacPresenceView?
        @Environment(AppModel.self) private var app
        @Environment(\.displayScale) private var displayScale
        @Environment(\.dynamicTypeSize) private var typeSize
        @State private var steps = Steps()
        @State private var width: CGFloat = 0
        @State private var moving = false
        @State private var moveFailure: String?
        @State private var stopping = false
        @State private var stopFailure: String?
        /// This task's last still, kept while another running task's card holds the one still the viewer keeps.
        @State private var picture: CGImage?

        /// The most finished steps the card lists. The full list is the sheet.
        private nonisolated static let visibleSteps = 3
        /// How often a running task's card asks for a fresh still, the same pace as the browser card's.
        private static let poll = Duration.seconds(3)

        var body: some View {
            VStack(alignment: .leading, spacing: RickSpacing.md) {
                header
                titleRow
                if waitsForMac { waiting }
                if !steps.shown.isEmpty { stepList } else if !task.state.isTerminal, !task.progress.isEmpty { Text(verbatim: task.progress).font(.rickCaption).foregroundStyle(Color.rickTextSecondary) }
                if let fraction = steps.fraction { ProgressView(value: fraction).tint(Color.rickAccent) }
                if running { live }
                if !task.state.isTerminal, !withdrawn { action }
                SheetFailure(text: stopFailure)
            }
            .rickCard(.tile, padding: RickSpacing.md, radius: RickRadius.panel)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(Text(verbatim: "\(String(localized: "On your Mac")), \(task.look.title), \(task.title)"))
            .task(id: running && app.viewer.linkUp && width > 0 ? app.viewer.wakes : -1) {
                while running, app.viewer.linkUp, !Task.isCancelled {
                    app.viewer.requestStill(of: task.id, longSide: width, scale: displayScale)
                    try? await Task.sleep(for: Self.poll)
                    if let still = app.viewer.still, still.task == task.id { picture = still.image }
                }
            }
            .task(id: task.updatedAt) {
                let loaded = Steps(await app.work.steps(of: task.id))
                guard loaded != steps else { return }
                steps = loaded
                app.thread.cardChanged(task.id)
            }
        }

        /// On the Mac now, not waiting for it.
        private var running: Bool { !task.state.isTerminal && task.state != .requested && !task.queued }

        /// Cancelled before any Mac claimed it, so no Mac will run it.
        private var withdrawn: Bool { task.state == .requested && task.cancelRequested }

        /// No Mac has picked the request up yet, whether the Mac looks asleep or has simply not answered, so the card says so and offers the iPhone.
        private var waitsForMac: Bool { task.state == .requested && !task.cancelRequested }

        /// A small frame redrawn every few seconds while the Mac is reachable, and the way into the live view.
        private var live: some View {
            let reason = app.viewer.unreachable
            return VStack(alignment: .leading, spacing: RickSpacing.sm) {
                if let image = app.viewer.still.flatMap({ $0.task == task.id ? $0.image : nil }) ?? picture {
                    Image(decorative: image, scale: 1)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity)
                        .aspectRatio(min(max(CGFloat(image.width) / CGFloat(image.height), 0.75), 2), contentMode: .fit)
                        .background(Color.rickWell)
                        .clipShape(RoundedRectangle(cornerRadius: RickRadius.card, style: .continuous))
                        .overlay(alignment: .topTrailing) {
                            if reason == nil {
                                Label { Text("Live") } icon: { Image(systemName: "circle.fill").imageScale(.small).foregroundStyle(RickTone.success.color) }
                                    .font(.rickCaptionMedium)
                                    .foregroundStyle(Color.rickTextPrimary)
                                    .padding(.horizontal, RickSpacing.sm)
                                    .padding(.vertical, RickSpacing.hair)
                                    .rickBarGlass(Capsule())
                                    .padding(RickSpacing.sm)
                                    .accessibilityHidden(true)
                            }
                        }
                        .accessibilityLabel(Text("Latest view of the task"))
                }
                Button { app.watch(.task, task: task.id) } label: {
                    Label("Watch live", systemImage: "eye").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
                }
                .buttonStyle(.rick(.secondary))
                .disabled(reason != nil)
                if let reason { Text(reason).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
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
                    Image(systemName: "chevron.forward").font(.rickGlyph).foregroundStyle(Color.rickTextTertiary).flipsForRightToLeftLayoutDirection(true).accessibilityHidden(true)
                }
                .frame(minHeight: RickSize.hitTarget)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint(Text("Opens the task"))
        }

        /// No Mac has taken the task, so it waits. Nothing failed, and the person can move it to the iPhone instead.
        private var waiting: some View {
            let name = mac?.name ?? String(localized: "your Mac")
            return VStack(alignment: .leading, spacing: RickSpacing.sm) {
                HStack(alignment: .top, spacing: RickSpacing.sm) {
                    Image(systemName: task.queued ? "moon.zzz" : "clock").font(.rickCaption).foregroundStyle(Color.rickTextTertiary).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: RickSpacing.hair) {
                        if task.queued { Text("Queued for \(name). Runs when it wakes.") } else { Text("Waiting for \(name) to pick it up.") }
                        if task.queued, let lastSeen = mac?.lastSeen {
                            HStack(spacing: RickSpacing.xxs) {
                                Text("Last seen")
                                RelativeTimeText(date: lastSeen)
                            }
                        }
                    }
                    .font(.rickCaption)
                    .foregroundStyle(Color.rickTextSecondary)
                }
                Button {
                    moving = true
                    Task {
                        moveFailure = await app.runOnPhone(task)
                        moving = false
                    }
                } label: {
                    Label("Run on iPhone instead", systemImage: "iphone").frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
                }
                .buttonStyle(.rick(.secondary))
                .disabled(moving)
                if let moveFailure { Text(verbatim: moveFailure).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
            }
        }

        private var stepList: some View {
            VStack(alignment: .leading, spacing: RickSpacing.sm) {
                if steps.earlier > 0 { Text("\(steps.earlier) earlier steps").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
                ForEach(steps.shown) { step in
                    let look = step.look
                    HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                        Image(systemName: look.symbol).foregroundStyle(look.tint).frame(minWidth: RickSize.rowIcon).accessibilityHidden(true)
                        let elapsed = step.elapsed?.font(.rickFootnote).monospacedDigit().foregroundStyle(Color.rickTextTertiary)
                        if typeSize.isAccessibilitySize {
                            VStack(alignment: .leading, spacing: RickSpacing.hair) { title(of: step); elapsed }
                        } else {
                            title(of: step)
                            Spacer(minLength: RickSpacing.sm)
                            elapsed
                        }
                    }
                    .font(.rickCaption)
                    .accessibilityElement(children: .combine)
                }
            }
        }

        private func title(of step: MacStepView) -> some View {
            Text(verbatim: step.title).foregroundStyle(step.kind == .plan ? Color.rickTextSecondary : Color.rickTextPrimary)
        }

        private var action: some View {
            let queued = task.state == .requested || task.queued
            return Button(role: queued ? nil : .destructive) {
                stopping = true
                Task {
                    await app.work.cancel(task.id)
                    stopFailure = app.work.failure
                    stopping = false
                }
            } label: {
                (queued ? Text("Cancel") : Text("Stop")).frame(maxWidth: .infinity, minHeight: RickSize.hitTarget)
            }
            .buttonStyle(.rick(.secondary))
            .disabled(task.cancelRequested || stopping)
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
