import AppKit
import RHome
import RMeetings
import SwiftUI

/// The Meetings subtab: what is recording now, the meetings Rick kept, and one opened with its summary, transcript and offers.
struct MeetingsPane: View {
    @Bindable var core: RickCore
    @State private var list: MeetingsModel?
    @State private var openID: String?
    @State private var showingSettings = false

    var body: some View {
        if let controller = core.meetings {
            content(controller)
                .task(id: ObjectIdentifier(controller)) { list = MeetingsModel(store: controller.store) }
        } else {
            RickEmptyState(symbol: "exclamationmark.triangle", title: "Meetings isn’t available", message: "Rick couldn’t open its meetings. Restart Rick to try again.")
        }
    }

    @ViewBuilder private func content(_ controller: MeetingController) -> some View {
        if let openID {
            MeetingDetailView(core: core, controller: controller, id: openID, onClose: { self.openID = nil })
                .id(openID)
        } else if let list {
            VStack(spacing: RickSpacing.sm) {
                HStack {
                    Spacer(minLength: 0)
                    Button { showingSettings.toggle() } label: { Image(systemName: showingSettings ? "gearshape.fill" : "gearshape") }
                        .buttonStyle(.rick(.ghost, size: .bare)).help("Meetings settings")
                        .accessibilityLabel("Meetings settings").accessibilityAddTraits(showingSettings ? .isSelected : [])
                }
                ZStack {
                    Group {
                        if showingSettings { SettingsPage { MeetingSettingsView(core: core) } } else { MeetingListView(core: core, controller: controller, list: list, onOpen: { openID = $0 }) }
                    }
                    .rickSwap(showingSettings, forward: showingSettings)
                }
            }
        } else {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Whether Rick offers to record calls, what it needs from macOS for that, and how long meetings are kept, shown from the gear in the Meetings subtab.
private struct MeetingSettingsView: View {
    private static let accessibilityChanged = Notification.Name("com.apple.accessibility.api")
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report
    @State private var accessibilityAllowed: Bool?
    @Environment(\.rickContentHidden) private var hidden

    var body: some View {
        let settings = core.settingsFile.value
        SettingsSection("Meetings") {
            SettingsToggle("Offer to record meetings",
                           footnote: "When a call starts in Zoom, Teams, FaceTime, Meet and similar apps, Rick asks before it records, every time. It records your microphone and the call app's sound, then writes a transcript, a summary and action items on this Mac. macOS asks for Microphone access now and for System Audio Recording the first time a meeting records.",
                           isOn: Binding(get: { settings.meetingsEnabled }, set: { value in
                               report.attempt { try core.setMeetingsEnabled(value) }
                               if value, SystemAccess.microphone.status != .allowed { Task { await SystemAccess.microphone.request() } }
                           }))
            if settings.meetingsEnabled {
                SettingsRow("Accessibility", footnote: "Lets Rick see call windows open and close. Without it, Rick relies on the microphone and your calendar to spot a meeting.") {
                    switch accessibilityAllowed {
                    case true: StatusLabel(text: "Allowed", tone: .success)
                    case false: Button("Allow") { Task { await SystemAccess.accessibility.request(); NSWorkspace.shared.open(SystemAccess.accessibility.settings) } }
                    case nil: StatusLabel(text: "Checking", tone: .neutral)
                    }
                }
                SettingsRow("A meeting recorded only my side", footnote: "Allow Rick under Screen & System Audio Recording in System Settings, then record the next meeting.") {
                    Button("Open System Settings") { NSWorkspace.shared.open(SystemAccess.systemAudio.settings) }
                }
            }
            SettingsRow("Keep meetings for", footnote: "Older recordings, transcripts, summaries and action items are deleted.") {
                SettingsMenu(selection: Binding(get: { settings.meetingsRetentionDays }, set: { value in report.attempt { try core.setMeetingsRetentionDays(value) } }),
                             options: [3, 7, 14, 30, 60], title: DataSettingsView.days)
            }
        }
        .task(id: hidden) {
            guard !hidden else { return }
            // The system announces a change to Accessibility, which is the one status here that can change without Rick doing it.
            await ChangeFeed.follow([Self.accessibilityChanged], in: DistributedNotificationCenter.default()) {
                accessibilityAllowed = await Task.detached { SystemAccess.accessibility.status == .allowed }.value
            }
        }
    }
}

/// What a meeting says about itself in a few words, for a row and a card.
extension MeetingRecord {
    var stateLabel: LocalizedStringKey? {
        switch state {
        case .recording: "Recording"
        case .transcribing: "Transcribing"
        case .summarizing: "Summarizing"
        case .failed: "Needs attention"
        case .done: nil
        }
    }

    var length: String? {
        guard let ended, ended > started else { return nil }
        return Duration.seconds(Int(ended.timeIntervalSince(started))).formatted(.units(allowed: [.hours, .minutes, .seconds], width: .abbreviated, maximumUnitCount: 2))
    }
}

/// Meetings is off, which is how it starts: how a meeting is found and the one button that turns it on.
private struct MeetingsOffView: View {
    @Bindable var core: RickCore
    @Environment(\.settingsReport) private var report

    var body: some View {
        ScrollView {
            VStack(spacing: RickSpacing.md) {
                Image(systemName: "person.2.wave.2").font(Font.rickIcon.weight(.light)).foregroundStyle(Color.rickTextTertiary).accessibilityHidden(true)
                Text("Let Rick write up your meetings").font(.rickRow).foregroundStyle(Color.rickTextPrimary)
                Text("When a call starts in Zoom, Teams, FaceTime, Meet or a similar app, Rick asks before it records. It keeps the audio, a transcript, a summary and action items for \(core.settingsFile.value.meetingsRetentionDays) days, only on this Mac.")
                    .font(.rickCaption).foregroundStyle(Color.rickTextSecondary).multilineTextAlignment(.center)
                VStack(alignment: .leading, spacing: RickSpacing.xs) {
                    Label("Always asks first, every time", systemImage: "hand.raised")
                    Label("Records your side and the call app’s sound, not the rest of your Mac", systemImage: "waveform")
                    Label("Never leaves this Mac unless you allow it", systemImage: "lock")
                }
                .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                Button("Turn on") {
                    report.attempt { try core.setMeetingsEnabled(true) }
                    if SystemAccess.microphone.status != .allowed { Task { await SystemAccess.microphone.request() } }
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

private struct MeetingListView: View {
    @Bindable var core: RickCore
    let controller: MeetingController
    let list: MeetingsModel
    let onOpen: (String) -> Void
    @Environment(\.settingsReport) private var report

    private var enabled: Bool { core.settingsFile.value.meetingsEnabled }

    var body: some View {
        Group {
            if !enabled && list.loaded && list.records.isEmpty && controller.state == .idle {
                MeetingsOffView(core: core)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: RickSpacing.sm) {
                        if !enabled { offNotice }
                        LiveMeetingCard(controller: controller)
                        if list.loaded && list.records.isEmpty && enabled && controller.state == .idle { none }
                        ForEach(list.records) { record in
                            Button { onOpen(record.id) } label: { MeetingRow(record: record) }
                                .buttonStyle(.plain)
                                .accessibilityHint("Opens the transcript")
                                .onAppear { if record.id == list.records.last?.id { Task { await list.more() } } }
                        }
                    }
                    .padding(.vertical, RickSpacing.xs)
                }
                .scrollBounceBehavior(.basedOnSize)
                .rickScrollEdges()
            }
        }
        .task(id: controller.state) { await list.reload() }
    }

    private var offNotice: some View {
        HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
            StatusLabel(text: "Meetings is off, so Rick won’t offer to record.", tone: .neutral, symbol: "pause.circle")
            Spacer(minLength: RickSpacing.sm)
            Button("Turn on") { report.attempt { try core.setMeetingsEnabled(true) } }.buttonStyle(.rick(.secondary, size: .compact))
        }
        .rickCard()
    }

    private var none: some View {
        VStack(spacing: RickSpacing.xs) {
            Image(systemName: "person.2.wave.2").font(Font.rickIcon.weight(.light)).foregroundStyle(Color.rickTextTertiary).accessibilityHidden(true)
            Text("No meetings yet").font(.rickRow).foregroundStyle(Color.rickTextSecondary)
            Text("When a call starts in a call app, Rick asks if you want it recorded. It never records without a yes.")
                .font(.rickCaption).foregroundStyle(Color.rickTextTertiary).multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, RickSpacing.xl)
    }
}

/// The meeting recording now, with Stop, or the one being written up.
private struct LiveMeetingCard: View {
    let controller: MeetingController

    var body: some View {
        switch controller.state {
        case .idle:
            EmptyView()
        case .recording(_, let title, let since):
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                HStack(spacing: RickSpacing.sm) {
                    Image(systemName: "record.circle.fill").foregroundStyle(Color.rickError).symbolEffect(.pulse).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: RickSpacing.hair) {
                        Text(title).font(.rickRow).lineLimit(1)
                        Text(since, style: .timer).font(.rickFootnote).monospacedDigit().foregroundStyle(Color.rickTextSecondary)
                    }
                    Spacer(minLength: RickSpacing.sm)
                    Button("Stop") { controller.stop() }.buttonStyle(.rick(.secondary, size: .compact)).accessibilityHint("Ends the recording and writes it up")
                }
                if let problem = controller.micProblem { StatusLabel(text: "\(problem)", tone: .warning) }
            }
            .rickCard()
            .accessibilityElement(children: .contain)
        case .processing(_, let title):
            HStack(spacing: RickSpacing.sm) {
                ProgressView().controlSize(.small)
                Text("Writing up “\(title)”").font(.rickRow).lineLimit(1)
                Spacer(minLength: 0)
            }
            .rickCard()
            .accessibilityElement(children: .combine)
        }
    }
}

private struct MeetingRow: View {
    let record: MeetingRecord

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xxs) {
            HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                Text(record.title).font(.rickRow).foregroundStyle(Color.rickTextPrimary).lineLimit(1)
                if let label = record.stateLabel {
                    Text(label).font(.rickFootnote).foregroundStyle(record.state == .failed ? Color.rickWarning : Color.rickTextSecondary).lineLimit(1)
                }
                Spacer(minLength: RickSpacing.sm)
                Text(record.started, format: .dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute())
                    .font(.rickFootnote).monospacedDigit().foregroundStyle(Color.rickTextTertiary).lineLimit(1).layoutPriority(1)
                if let length = record.length { Text(length).font(.rickFootnote).monospacedDigit().foregroundStyle(Color.rickTextTertiary).lineLimit(1).layoutPriority(1) }
            }
            if let summary = record.summary, !summary.isEmpty {
                Text(summary).font(.rickCaption).foregroundStyle(Color.rickTextSecondary).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .rickCard()
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}
