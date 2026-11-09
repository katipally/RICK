import RHome
import RTimeline
import SwiftUI

/// Memory > Suggestions: facts Rick noticed on your screen. Each waits here until you save it, with the words it rests on, a way back to the frame, and Dismiss.
struct ScreenMemorySuggestions: View {
    @Bindable var core: RickCore
    let icons: TimelineIcons?
    /// Opens the Timeline on the frame a suggestion was seen in.
    let onShow: (ScreenMemoryCandidate) -> Void
    @Environment(\.settingsReport) private var report

    var body: some View {
        let inbox = core.screenMemory
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            RickSectionHeader(title: "Suggestions (\(inbox.pending.count))")
            if inbox.pending.isEmpty {
                Group {
                    if core.settingsFile.value.proactive.screenMemory {
                        Text("Nothing yet. When Rick notices something lasting on your screen, such as a person, a project or a preference, it waits here. Nothing is saved unless you say so.")
                    } else {
                        Text("Screen memory is off. Turn it on in Settings, General, Proactive, Advanced, and Rick will suggest things it notices on your screen.")
                    }
                }
                .font(.rickCaption).foregroundStyle(Color.rickTextTertiary).fixedSize(horizontal: false, vertical: true)
            } else {
                LazyVStack(alignment: .leading, spacing: RickSpacing.sm) {
                    ForEach(inbox.pending.reversed()) { ScreenMemoryRow(inbox: inbox, candidate: $0, icons: icons, onShow: onShow) }
                }
            }
        }
        .onChange(of: inbox.error) { if let message = inbox.error { report.fail(message) } }
    }
}

private struct ScreenMemoryRow: View {
    let inbox: ScreenMemoryInbox
    let candidate: ScreenMemoryCandidate
    let icons: TimelineIcons?
    let onShow: (ScreenMemoryCandidate) -> Void
    /// The text being edited; nil while the row only shows the suggestion.
    @State private var draft: String?
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            HStack(alignment: .top, spacing: RickSpacing.sm) {
                if let icons { SourceIcon(icons: icons, bundleID: candidate.bundleID) } else { Image(systemName: "app").frame(width: RickSize.rowMark, height: RickSize.rowMark) }
                VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                    if draft != nil {
                        TextField("Memory", text: Binding(get: { draft ?? "" }, set: { draft = $0 }), axis: .vertical).lineLimit(1...6).rickField()
                            .accessibilityLabel("Edit this memory before saving")
                    } else {
                        Text(candidate.text).font(.rickRow).lineLimit(6).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }
                    Text("Seen: “\(candidate.quote)”").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).lineLimit(2)
                    Text("\(candidate.appName), \(candidate.time.formatted(date: .abbreviated, time: .shortened))")
                        .font(.rickFootnote).foregroundStyle(Color.rickTextTertiary).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack(spacing: RickSpacing.sm) {
                if candidate.frameID != nil { Button("Show me") { onShow(candidate) }.buttonStyle(.rick(.ghost, size: .compact)).accessibilityHint("Opens the moment in Time Travel") }
                Spacer(minLength: 0)
                if draft == nil {
                    Button("Edit") { draft = candidate.text }.buttonStyle(.rick(.ghost, size: .compact))
                } else {
                    Button("Cancel") { draft = nil }.buttonStyle(.rick(.ghost, size: .compact))
                }
                Button("Dismiss") { inbox.dismiss(candidate) }.buttonStyle(.rick(.ghost, size: .compact)).accessibilityLabel("Dismiss this suggestion")
                Button("Save") {
                    saving = true
                    Task { await inbox.save(candidate, as: draft); saving = false }
                }
                .buttonStyle(.rick(.secondary, size: .compact))
                .disabled(saving || !inbox.canSave || draft?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true)
                .accessibilityLabel("Save to memory")
            }
        }
        .rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
    }
}
