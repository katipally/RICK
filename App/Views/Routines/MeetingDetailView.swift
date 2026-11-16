import AppKit
import RHome
import RMeetings
import RStore
import SwiftUI

/// One meeting: what it was, a summary, what came of it (action items, things worth remembering), and the transcript with the audio behind it.
struct MeetingDetailView: View {
    @Bindable var core: RickCore
    let controller: MeetingController
    let onClose: () -> Void
    @State private var model: MeetingDetailModel
    @State private var confirmingDelete = false
    @Environment(\.settingsReport) private var report

    init(core: RickCore, controller: MeetingController, id: String, onClose: @escaping () -> Void) {
        self.core = core
        self.controller = controller
        self.onClose = onClose
        _model = State(initialValue: MeetingDetailModel(id: id, core: core, store: controller.store))
    }

    /// The meeting being recorded or written up right now cannot be deleted or retried from under the work.
    private var busy: Bool {
        switch controller.state {
        case .idle: false
        case .recording(let id, _, _), .processing(let id, _): id == model.id
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            header
            if let record = model.record {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: RickSpacing.md) {
                        note(record)
                        summary(record)
                        actions
                        facts
                        listen
                        transcript
                    }
                    .padding(.vertical, RickSpacing.xs)
                }
                .scrollBounceBehavior(.basedOnSize)
                .rickScrollEdges()
            } else if model.loaded {
                RickEmptyState(symbol: "person.2.slash", title: "This meeting is gone", message: "It was deleted, or kept longer than your retention allows.")
            } else {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: controller.state) { await model.load() }
        .onDisappear { model.playback.stop() }
    }

    // MARK: Header

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
            Button(action: onClose) { Label("Meetings", systemImage: "chevron.left").font(.rickRow) }
                .buttonStyle(.rick(.ghost, size: .bare))
                .accessibilityLabel("Back to meetings")
            if let record = model.record {
                VStack(alignment: .leading, spacing: RickSpacing.hair) {
                    Text(record.title).font(.rickRow).lineLimit(1).truncationMode(.tail)
                    Text(record.started, format: .dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute() )
                        .font(.rickFootnote).monospacedDigit().foregroundStyle(Color.rickTextTertiary).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                if confirmingDelete {
                    Text("Delete?").font(.rickCaption).foregroundStyle(Color.rickTextSecondary)
                    Button("Delete", role: .destructive) {
                        report.perform { try await model.delete(); onClose() }
                    }
                    .buttonStyle(.rick(.destructive, size: .compact))
                    Button("Keep") { confirmingDelete = false }.buttonStyle(.rick(.secondary, size: .compact))
                } else {
                    Button { confirmingDelete = true } label: { Image(systemName: "trash").frame(minWidth: RickSize.rowIcon, minHeight: RickSize.rowIcon) }
                        .buttonStyle(.rick(.ghost, size: .bare))
                        .disabled(busy)
                        .help("Delete this meeting")
                        .accessibilityLabel("Delete this meeting")
                }
            } else {
                Spacer(minLength: 0)
            }
        }
    }

    // MARK: Card

    /// A fix-it or a failure, whichever the meeting left.
    @ViewBuilder private func note(_ record: MeetingRecord) -> some View {
        switch record.note {
        case MeetingNote.systemAudioDenied?, MeetingNote.systemAudioSilent?:
            notice(StatusLabel(text: record.note == MeetingNote.systemAudioDenied
                               ? "Rick couldn’t record the other side of the call. Allow Rick under Screen & System Audio Recording in System Settings."
                               : "The other side of the call stayed silent while the call app was playing sound, which is what a missing System Audio Recording permission looks like. Allow Rick under Screen & System Audio Recording in System Settings.",
                               tone: .warning)) {
                Button("Open System Settings") { NSWorkspace.shared.open(SystemAccess.systemAudio.settings) }
            }
        case MeetingNote.allSystemAudio?:
            notice(StatusLabel(text: "Rick couldn’t find the call app’s sound, so it recorded all the sound your Mac played, apart from Rick’s own.", tone: .neutral, symbol: "info.circle"))
        case MeetingNote.noSpeech?:
            notice(StatusLabel(text: "No speech was heard in this recording.", tone: .neutral, symbol: "info.circle"))
        case let failure? where failure.hasPrefix(MeetingNote.failedPrefix):
            notice(StatusLabel(text: "\(String(failure.dropFirst(MeetingNote.failedPrefix.count)))", tone: .error)) { retryButton }
        default:
            if record.state == .failed { notice(StatusLabel(text: "Rick couldn’t finish this meeting.", tone: .error)) { retryButton } }
        }
    }

    private var retryButton: some View {
        Button("Try again") { report.perform { await model.retry() } }.disabled(busy)
    }

    private func notice(_ label: StatusLabel, @ViewBuilder action: () -> some View = { EmptyView() }) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
            label
            Spacer(minLength: RickSpacing.sm)
            action().buttonStyle(.rick(.secondary, size: .compact))
        }
        .rickCard()
    }

    @ViewBuilder private func summary(_ record: MeetingRecord) -> some View {
        if let text = record.summary, !text.isEmpty {
            Text(text).font(.rickBody).foregroundStyle(Color.rickTextPrimary).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        } else {
            switch record.state {
            case .recording: Text("Still recording.").font(.rickCaption).foregroundStyle(Color.rickTextSecondary)
            case .transcribing, .summarizing:
                HStack(spacing: RickSpacing.sm) {
                    ProgressView().controlSize(.small)
                    Text(record.state == .transcribing ? "Writing out what was said…" : "Summarizing…").font(.rickCaption).foregroundStyle(Color.rickTextSecondary)
                }
            case .done, .failed: EmptyView()
            }
        }
    }

    // MARK: Offers

    @ViewBuilder private var actions: some View {
        let shown = model.actionItems.filter { $0.status != .dismissed }
        if !shown.isEmpty {
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                HStack {
                    Text("Action items").font(.rickCaptionMedium).foregroundStyle(Color.rickTextSecondary).accessibilityAddTraits(.isHeader)
                    Spacer(minLength: RickSpacing.sm)
                    if model.openActions.count > 1 {
                        Button("Remind me (Rick)") { let items = model.openActions; report.perform { try await model.remindMe(items) } }
                            .buttonStyle(.rick(.secondary, size: .compact))
                        Button("Add all to Reminders") { let items = model.openActions; report.perform { try await model.addReminders(items) } }
                            .buttonStyle(.rick(.secondary, size: .compact))
                    }
                }
                ForEach(shown, id: \.id) { item in actionRow(item) }
            }
        }
    }

    private func actionRow(_ item: MeetingActionItem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
            VStack(alignment: .leading, spacing: RickSpacing.hair) {
                Text(item.text).font(.rickBody).foregroundStyle(Color.rickTextPrimary).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                let detail = [item.owner.map { String(localized: "For \($0.label)") }, MeetingDetailModel.day(item.due).map { String(localized: "Due \($0.formatted(date: .abbreviated, time: .omitted))") }].compactMap { $0 }
                if !detail.isEmpty { Text(detail.joined(separator: " · ")).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
            }
            if item.status == .reminderAdded {
                StatusLabel(text: item.reminderID.map(RoutineStore.owns) == true ? "In Rick’s reminders" : "In Reminders", tone: .success)
            } else {
                Button("Remind me (Rick)") { report.perform { try await model.remindMe([item]) } }.buttonStyle(.rick(.secondary, size: .compact))
                Button("Add to Reminders") { report.perform { try await model.addReminders([item]) } }.buttonStyle(.rick(.secondary, size: .compact))
                Button { report.perform { try await model.dismiss(item) } } label: { Image(systemName: "xmark") }
                    .buttonStyle(.rick(.ghost, size: .compact))
                    .help("Dismiss")
                    .accessibilityLabel("Dismiss this action item")
            }
        }
        .rickCard()
    }

    @ViewBuilder private var facts: some View {
        let shown = model.facts.filter { $0.status != .dismissed }
        if !shown.isEmpty {
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                Text("Worth remembering").font(.rickCaptionMedium).foregroundStyle(Color.rickTextSecondary).accessibilityAddTraits(.isHeader)
                ForEach(shown, id: \.id) { fact in
                    HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                        VStack(alignment: .leading, spacing: RickSpacing.hair) {
                            Text(fact.fact).font(.rickBody).foregroundStyle(Color.rickTextPrimary).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
                            Text("“\(fact.quote)”").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).lineLimit(2).frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if fact.status == .saved {
                            StatusLabel(text: "Remembered", tone: .success)
                        } else {
                            Button("Yes") { report.perform { try await model.remember(fact) } }
                                .buttonStyle(.rick(.secondary, size: .compact))
                                .accessibilityLabel("Remember this")
                            Button("No") { report.perform { try await model.dismiss(fact) } }
                                .buttonStyle(.rick(.ghost, size: .compact))
                                .accessibilityLabel("Don’t remember this")
                        }
                    }
                    .rickCard()
                }
            }
        }
    }

    // MARK: Audio and transcript

    @ViewBuilder private var listen: some View {
        let channels = MeetingChannel.allCases.filter(model.hasAudio)
        if !channels.isEmpty {
            HStack(spacing: RickSpacing.sm) {
                ForEach(channels, id: \.self) { channel in
                    let playing = model.playback.channel == channel
                    Button {
                        if playing { model.playback.stop() } else { model.play(channel) }
                    } label: {
                        Label(playing ? "Stop" : channel == .me ? "Play my side" : "Play their side", systemImage: playing ? "stop.fill" : "play.fill")
                    }
                    .buttonStyle(.rick(.secondary, size: .compact))
                }
                if model.playback.failed { StatusLabel(text: "That audio can’t be played.", tone: .warning) }
                Spacer(minLength: 0)
            }
        }
    }

    @ViewBuilder private var transcript: some View {
        if !model.lines.isEmpty {
            let shown = model.shownLines
            VStack(alignment: .leading, spacing: RickSpacing.xs) {
                HStack(spacing: RickSpacing.sm) {
                    Text("Transcript").font(.rickCaptionMedium).foregroundStyle(Color.rickTextSecondary).accessibilityAddTraits(.isHeader)
                    RickTextField("Search this transcript", text: $model.query, font: .rickCaption)
                }
                if shown.isEmpty {
                    Text("No line says “\(model.query)”.").font(.rickCaption).foregroundStyle(Color.rickTextTertiary)
                }
                ForEach(Array(shown.enumerated()), id: \.offset) { _, line in lineRow(line) }
            }
        } else if model.record?.state == .done {
            Text("There is no transcript.").font(.rickCaption).foregroundStyle(Color.rickTextTertiary)
        }
    }

    private func lineRow(_ line: MeetingLine) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
            Button { model.play(line.channel, from: line.startMS) } label: {
                Text(Self.clock(line.startMS)).font(.rickFootnote).monospacedDigit().foregroundStyle(Color.rickTextTertiary)
            }
            .buttonStyle(.plain)
            .disabled(!model.hasAudio(line.channel))
            .help("Play from here")
            .accessibilityLabel("Play from \(Self.clock(line.startMS))")
            Text(line.channel.label).font(.rickFootnote.weight(.semibold)).foregroundStyle(line.channel == .me ? Color.rickAccent : Color.rickTextSecondary)
            Text(highlighted(line.text)).font(.rickBody).foregroundStyle(line.channel == .me ? Color.rickTextPrimary : Color.rickTextSecondary)
                .frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled)
        }
        .accessibilityElement(children: .combine)
    }

    /// The search words marked in a line.
    private func highlighted(_ text: String) -> AttributedString {
        var marked = AttributedString(text)
        let words = model.query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return marked }
        var from = marked.startIndex
        while let range = marked[from...].range(of: words, options: .caseInsensitive) {
            marked[range].backgroundColor = Color.rickAccent.opacity(RickOpacity.tint)
            from = range.upperBound
        }
        return marked
    }

    private static func clock(_ ms: Int) -> String {
        Duration.milliseconds(ms).formatted(.time(pattern: ms >= 3_600_000 ? .hourMinuteSecond : .minuteSecond))
    }
}
