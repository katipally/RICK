import AppKit
import RTimeline
import SwiftUI

/// Time Travel is off, which is how it starts: what it keeps and where, and the one button that turns it on.
struct TimeTravelOffView: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report

    var body: some View {
        ScrollView {
            VStack(spacing: RickSpacing.md) {
                Image(systemName: "timeline.selection").font(Font.rickIcon.weight(.light)).foregroundStyle(Color.rickTextTertiary).accessibilityHidden(true)
                Text("Let Rick remember your screen").font(.rickRow).foregroundStyle(Color.rickTextPrimary)
                Text("Rick keeps screenshots of what you do and the text on them for \(core.settingsFile.value.timelineRetentionDays) days, only on this Mac, so you can scroll back and search.")
                    .font(.rickCaption).foregroundStyle(Color.rickTextSecondary).multilineTextAlignment(.center)
                VStack(alignment: .leading, spacing: RickSpacing.xs) {
                    Label("Skips password managers, banks and private windows", systemImage: "eye.slash")
                    Label("Never leaves this Mac unless you allow it", systemImage: "lock")
                }
                .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                Button("Turn on") {
                    report.attempt { try core.setTimelineEnabled(true) }
                    if SystemAccess.screenRecording.status != .allowed { Task { await SystemAccess.screenRecording.request() } }
                }
                .buttonStyle(.rick(.primary))
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, RickSpacing.md)
        }
        .scrollBounceBehavior(.basedOnSize)
        .rickScrollEdges()
    }
}

/// Above the Timeline and Search while capture is not running: why, and the way to fix it where a person can.
struct TimeTravelBanner: View {
    @Bindable var core: RickCore
    let status: TimelineStatus
    @Environment(\.settingsReport) private var report

    var body: some View {
        switch status {
        case .off, .capturing: EmptyView()
        case .paused: banner(StatusLabel(text: "Time Travel is paused", tone: .neutral, symbol: "pause.circle"), action: "Resume") { report.attempt { try core.setTimelinePaused(false) } }
        case .away(let reason): banner(StatusLabel(text: "\(reason)", tone: .neutral, symbol: "moon.zzz"))
        case .permissionMissing: banner(StatusLabel(text: "Capture paused: permission lapsed", tone: .warning), action: "Allow in System Settings", fix)
        }
    }

    private func banner(_ label: StatusLabel, action: LocalizedStringKey? = nil, _ run: @escaping () -> Void = {}) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
            label
            Spacer(minLength: RickSpacing.sm)
            if let action { Button(action, action: run).buttonStyle(.rick(.secondary, size: .compact)) }
        }
        .padding(.horizontal, RickSpacing.md).padding(.vertical, RickSpacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.rickSurface, in: .rect(cornerRadius: RickRadius.card))
        .accessibilityElement(children: .combine)
    }

    /// Asks for whichever grant is missing and opens its pane, since macOS shows the prompt only once.
    private func fix() {
        Task {
            let missing = await Task.detached { [SystemAccess.screenRecording, SystemAccess.accessibility].first { $0.status != .allowed } }.value ?? .screenRecording
            await missing.request()
            NSWorkspace.shared.open(missing.settings)
        }
    }
}
