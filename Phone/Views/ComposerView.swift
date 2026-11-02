import RLink
import SwiftUI

struct ComposerView: View {
    let model: PhoneModel
    @State private var draft = ""
    @State private var sending = false
    @State private var dictation = Dictation()
    /// Nil while the Mac is still answering.
    @State private var rows: [LinkMention]?
    @State private var group: LinkMention.Group?
    @FocusState private var focused: Bool

    init(model: PhoneModel) {
        self.model = model
        #if DEBUG
        _draft = State(initialValue: ProcessInfo.processInfo.environment["RICK_DRAFT"] ?? "")
        if let mode = ProcessInfo.processInfo.environment["RICK_DICTATE"] {
            let preview = Dictation(listener: PreviewListener(denied: mode == "denied"))
            preview.begin()
            _dictation = State(initialValue: preview)
        }
        #endif
    }

    private var blank: Bool { draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var mention: MentionDraft? { MentionDraft(draft) }

    var body: some View {
        VStack(spacing: 8) {
            HStack(alignment: .bottom, spacing: 8) {
                Group {
                    if dictation.isHeld {
                        WavesView(levels: dictation.levels)
                    } else {
                        TextField("Ask Rick…", text: $draft, axis: .vertical).lineLimit(1...6).focused($focused).submitLabel(.send).onSubmit(send)
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(.quaternary, in: .rect(cornerRadius: 22, style: .continuous))
                Image(systemName: "mic.circle.fill").font(.largeTitle).symbolRenderingMode(.hierarchical)
                    .foregroundStyle(dictation.isHeld ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                    .holdToTalk(begin: { focused = false; dictation.begin() }, end: dictate)
                    .accessibilityLabel("Hold to talk")
                Button(action: send) {
                    Image(systemName: "arrow.up.circle.fill").font(.largeTitle).symbolRenderingMode(.hierarchical)
                }
                .disabled(blank || sending)
                .accessibilityLabel("Send")
            }
            if case .unavailable(let why) = dictation.state { Text(why).font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading) }
            else if dictation.isHeld { Text("Release to insert. Slide left to cancel.").font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading) }
            if mention != nil { MentionList(rows: rows, group: $group, pick: pick) }
        }
        .task(id: Search(query: mention?.query, online: model.link)) {
            guard let query = mention?.query else { rows = nil; group = nil; return }
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            rows = await model.mentions(query)
        }
    }

    private func dictate(cancelled: Bool) {
        Task {
            let heard = await dictation.finish(keep: !cancelled)
            if !heard.isEmpty { draft = draft.isEmpty ? heard : draft + " " + heard }
        }
    }

    private func pick(_ row: LinkMention) {
        guard let mention else { return }
        draft = mention.applying(row)
        rows = nil
    }

    private func send() {
        let goal = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !goal.isEmpty, !sending else { return }
        sending = true
        Task {
            if await model.send(goal) { draft = "" }
            sending = false
        }
    }
}

/// The Mac's matches, under the composer and above the keyboard, with a chip for each kind that has any.
private struct Search: Hashable {
    let query: String?
    let online: PhoneModel.Link
}

private struct MentionList: View {
    let rows: [LinkMention]?
    @Binding var group: LinkMention.Group?
    let pick: (LinkMention) -> Void
    @ScaledMetric private var listHeight = 200

    private var shown: [LinkMention] { group.map { kind in (rows ?? []).filter { $0.group == kind } } ?? rows ?? [] }
    private var kinds: [LinkMention.Group] { LinkMention.Group.allCases.filter { kind in (rows ?? []).contains { $0.group == kind } } }

    var body: some View {
        if rows == nil {
            ProgressView().frame(maxWidth: .infinity)
        } else if rows?.isEmpty == true {
            Text("Nothing on your Mac matches.").font(.footnote).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(spacing: 6) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack {
                        chip("All", selected: group == nil) { group = nil }
                        ForEach(kinds, id: \.self) { kind in chip(kind.label, selected: group == kind) { group = kind } }
                    }
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(shown.enumerated()), id: \.offset) { _, row in
                            Button { pick(row) } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(row.title).foregroundStyle(.primary).lineLimit(1)
                                    if !row.detail.isEmpty { Text(row.detail).font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 8)
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            Divider()
                        }
                    }
                }
                .frame(maxHeight: listHeight)
            }
        }
    }

    private func chip(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.subheadline)
            .padding(.horizontal, 12).padding(.vertical, 6)
            .background(selected ? AnyShapeStyle(.tint.opacity(0.2)) : AnyShapeStyle(.quaternary), in: .capsule)
            .buttonStyle(.plain)
    }
}

extension LinkMention.Group {
    var label: String {
        switch self { case .files: "Files"; case .skills: "Skills"; case .attachments: "Attachments"; case .apps: "Apps"; case .people: "People"; case .photos: "Photos"; case .windows: "Windows" }
    }
}
