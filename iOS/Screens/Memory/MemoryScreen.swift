import RChat
import RDesign
import RHome
import SwiftUI
import UIKit

/// What Rick knows about the person: how learning is going when it needs a hand, About you, what is always in mind, recent changes with Undo, everything else with a filter by kind,
/// and the lessons from past work. Memory is not loaded at launch, so the page reads it when it opens.
struct MemoryScreen: View {
    @Environment(AppModel.self) private var app
    @State private var loaded = false
    @State private var kind: MemoryKind?
    @State private var editingProfile: ProfileLine?
    @State private var editingAboutYou = false
    @State private var query = ""
    @State private var searching = false
    @State private var adding = false
    @State private var problem: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let memory = app.memory
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let matches = { (facts: [MemoryFact]) in words.isEmpty ? facts : facts.filter { $0.text.localizedStandardContains(words) || $0.source.localizedStandardContains(words) } }
        let inMind = Set(memory.mind.facts.map(\.id)), movedOut = Set(memory.mind.movedOut.map(\.id))
        let rest = memory.facts.filter { !inMind.contains($0.id) }
        let kinds = MemoryKind.allCases.filter { present in rest.contains { $0.kind == present } }
        let active = kind.flatMap { kinds.contains($0) ? $0 : nil }
        let shown = matches(active.map { wanted in rest.filter { $0.kind == wanted } } ?? rest)
        let mind = matches(memory.mind.facts)
        List {
            if app.work.mac != nil {
                let look = app.sync.look
                Label(look.tone == .success ? String(localized: "Synced with Mac") : look.title, systemImage: look.symbol)
                    .font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                    .listRowBackground(Color.clear)
            }
            learning(memory.learner)
            Section {
                profile(memory.profile)
                if !memory.mind.howRickWorks.isEmpty {
                    VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                        Text("How Rick should work").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                        Text(verbatim: memory.mind.howRickWorks).font(.rickBody).foregroundStyle(Color.rickTextPrimary).lineLimit(4)
                    }
                    .accessibilityElement(children: .combine)
                }
                Button("Edit about you") { editingAboutYou = true }.frame(minHeight: RickSize.hitTarget)
            } header: {
                let title = RickSectionHeader(title: "About you").textCase(nil)
                let source = Text(MemorySource.you.title).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: RickSpacing.xs) { title; Spacer(minLength: 0); source }
                    VStack(alignment: .leading, spacing: RickSpacing.hair) { title; source }
                }
            }
                .listRowBackground(Color.rickSurface)
            Section {
                gauge(memory.mind)
                if mind.isEmpty {
                    if loaded { RickEmptyState(inline: words.isEmpty ? "Nothing yet. What you tell Rick about yourself, and what you pin, stays in mind here." : "Nothing remembered matches that.") }
                } else {
                    ForEach(mind) { FactRow(fact: $0) }
                }
            } header: { RickSectionHeader(title: "Always in mind").textCase(nil) }
                .listRowBackground(Color.rickSurface)
            if !memory.changes.isEmpty {
                Section {
                    ForEach(memory.changes) { ChangeRow(entry: $0, undoable: memory.undoable.contains($0.id), undone: memory.undone.contains($0.id)) { problem = $0 } }
                } header: { RickSectionHeader(title: "Recent changes").textCase(nil) }
                    .listRowBackground(Color.rickSurface)
            }
            Section {
                if kinds.count > 1 { chips(kinds, active: active).listRowInsets(EdgeInsets()).listRowBackground(Color.clear) }
                if shown.isEmpty {
                    if loaded { RickEmptyState(inline: words.isEmpty ? "Nothing else yet. Rick saves what matters as you chat, and recalls it when a message is about it." : "Nothing remembered matches that.") } else { ProgressView().frame(maxWidth: .infinity) }
                } else {
                    ForEach(shown) { FactRow(fact: $0, movedOut: movedOut.contains($0.id)) }
                }
            } header: { RickSectionHeader(title: "Everything else").textCase(nil) } footer: {
                if memory.facts.count >= MemoryStore.scanLimit { Text("Showing the newest \(MemoryStore.scanLimit.formatted()). Older memories stay in the folder.") }
            }
                .listRowBackground(Color.rickSurface)
            Section {
                NavigationLink(value: AppModel.PanelPage.lessons) {
                    VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                        Text("Lessons").font(.rickRowEmphasis).foregroundStyle(Color.rickTextPrimary)
                        Text("What Rick learned from past work").font(.rickCaption).foregroundStyle(Color.rickTextSecondary)
                    }
                    .frame(minHeight: RickSize.hitTarget)
                }
            }
            .listRowBackground(Color.rickSurface)
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .readableColumn()
        .background(Color.rickSolid)
        .navigationTitle("Memory")
        .navigationBarTitleDisplayMode(.large)
        .searchable(text: $query, isPresented: $searching, prompt: Text("Search memory"))
        .toolbar { ToolbarItem(placement: .primaryAction) { Button("Add a fact", systemImage: "plus") { adding = true } } }
        .task(id: app.memory.revision) {
            await app.memory.refresh()
            loaded = true
        }
        .task { await app.memory.followLearner() }
        .onChange(of: app.memoryIntent, initial: true) { _, intent in
            guard let intent else { return }
            app.memoryIntent = nil
            switch intent {
            case .search: searching = true
            case .add: adding = true
            }
        }
        .sheet(isPresented: $adding) {
            TextEditSheet(title: "Add a fact", label: "What Rick should remember", text: "") { try await app.memory.add($0) }
        }
        .sheet(item: $editingProfile) { line in
            let label = line.label ?? ""
            TextEditSheet(title: "Edit", label: LocalizedStringKey(label), text: line.value) { try await app.memory.updateProfile("\(label): \($0)") }
        }
        .sheet(isPresented: $editingAboutYou) {
            AboutYouSheet(profile: memory.profile.joined(separator: "\n"), instructions: memory.mind.howRickWorks) { try await app.memory.saveAboutYou(profile: $0, instructions: $1) }
        }
        .alert("Rick could not undo that", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: problem ?? "")
        }
    }

    /// Shown only when learning needs the person or is reading now; the phone learns on its own only while no Mac has for a day.
    @ViewBuilder
    private func learning(_ state: LearnerState?) -> some View {
        switch state {
        case .paused(let reason):
            Section {
                accessoryLayout(stacked: typeSize.isAccessibilitySize, alignment: .firstTextBaseline) {
                    Label { Text("Learning paused: \(reason)") } icon: { Image(systemName: RickTone.warning.symbol) }
                        .font(.rickCaption).foregroundStyle(Color.rickWarning).frame(maxWidth: .infinity, alignment: .leading)
                    Button("Retry") { Task { await app.memory.retryLearning() } }.frame(minHeight: RickSize.hitTarget)
                }
            }
            .listRowBackground(Color.rickSurface)
        case .running:
            Section {
                Label("Learning from your recent chats", systemImage: "ellipsis.circle").font(.rickCaption).foregroundStyle(Color.rickTextSecondary)
            }
            .listRowBackground(Color.rickSurface)
        case .idle, nil:
            EmptyView()
        }
    }

    /// Characters always in mind out of the limit, amber from 80%.
    private func gauge(_ mind: MemoryCore) -> some View {
        let fraction = Double(mind.used) / Double(max(mind.limit, 1))
        return VStack(alignment: .leading, spacing: RickSpacing.xs) {
            Text("\(mind.used.formatted()) of \(mind.limit.formatted()) characters").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).monospacedDigit()
            ProgressView(value: min(fraction, 1)).tint(fraction >= 0.8 ? Color.rickWarning : Color.rickAccent)
        }
        .padding(.vertical, RickSpacing.xxs)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Always in mind"))
        .accessibilityValue(Text("\(mind.used.formatted()) of \(mind.limit.formatted()) characters"))
    }

    @ViewBuilder
    private func profile(_ lines: [String]) -> some View {
        if lines.isEmpty {
            if loaded { RickEmptyState(inline: "Rick has not learned about you yet.") }
        } else {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, text in
                let line = ProfileLine(text)
                let content = VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                    if let label = line.label { Text(verbatim: label).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
                    Text(verbatim: line.value).font(.rickBody).foregroundStyle(Color.rickTextPrimary).multilineTextAlignment(.leading)
                }
                .frame(maxWidth: .infinity, minHeight: RickSize.hitTarget, alignment: .leading)
                if line.label == nil {
                    content.accessibilityElement(children: .combine)
                } else {
                    Button { editingProfile = line } label: { content.contentShape(Rectangle()) }
                        .buttonStyle(.plain)
                        .accessibilityHint(Text("Edit this line"))
                }
            }
        }
    }

    private func chips(_ kinds: [MemoryKind], active: MemoryKind?) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: RickSpacing.sm) {
                chip(Text("All"), selected: active == nil) { kind = nil }
                ForEach(kinds, id: \.self) { value in chip(value.title, selected: active == value) { kind = value } }
            }
            .padding(.horizontal, RickSpacing.lg)
            .padding(.vertical, RickSpacing.xs)
        }
    }

    private func chip(_ title: Text, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: RickSpacing.xxs) {
                if selected { Image(systemName: "checkmark").font(.rickGlyph) }
                title.font(.rickCaptionMedium)
            }
            .foregroundStyle(selected ? Color.rickAccent : Color.rickTextSecondary)
            .padding(.horizontal, RickSpacing.md)
            .frame(minHeight: RickSize.hitTarget)
            .background(selected ? Color.rickAccent.opacity(RickOpacity.tint) : Color.rickSurface, in: RoundedRectangle(cornerRadius: RickRadius.pill, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

/// A text block with an accessory beside it, or under it at accessibility sizes where the accessory would leave the text a sliver.
private func accessoryLayout<Content: View>(stacked: Bool, alignment: VerticalAlignment, @ViewBuilder content: () -> Content) -> some View {
    let layout = stacked ? AnyLayout(VStackLayout(alignment: .leading, spacing: RickSpacing.xs)) : AnyLayout(HStackLayout(alignment: alignment, spacing: RickSpacing.sm))
    return layout(content)
}

/// One journal entry: what changed, when, and Undo while it is its fact's newest change, or Undone once an undo took it back.
private struct ChangeRow: View {
    let entry: MemoryJournalEntry
    let undoable: Bool
    let undone: Bool
    let failed: (String) -> Void
    @Environment(AppModel.self) private var app
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        accessoryLayout(stacked: typeSize.isAccessibilitySize, alignment: .center) {
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                Text(verbatim: title).font(.rickBody).foregroundStyle(Color.rickTextPrimary).lineLimit(3)
                RelativeTimeText(date: entry.date).font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)
            if undoable {
                Button("Undo") { Task { do { try await app.memory.undo(entry) } catch { failed(error.localizedDescription) } } }
                    .frame(minHeight: RickSize.hitTarget)
                    .accessibilityLabel(Text("Undo: \(title)"))
            } else if undone {
                Label("Undone", systemImage: "arrow.uturn.backward").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
            }
        }
    }

    private var title: String {
        let text = entry.factID == MemoryStore.profileID ? String(localized: "About you") : Self.body(entry.after).isEmpty ? Self.body(entry.before) : Self.body(entry.after)
        return switch entry.operation {
        case "remember": String(localized: "Saved: \(text)")
        case "pin": (entry.after ?? "").contains("\npinned: true\n") ? String(localized: "Pinned: \(text)") : String(localized: "Unpinned: \(text)")
        case "forget": String(localized: "Forgot: \(text)")
        case "archive": String(localized: "Let go: \(text)")
        case "restore": String(localized: "Brought back: \(text)")
        case "move_out": String(localized: "Moved out of mind: \(text)")
        default: String(localized: "Changed: \(text)")
        }
    }

    /// A fact file's text without its front matter; empty for a tombstone or no file.
    private static func body(_ file: String?) -> String {
        guard let file else { return "" }
        let text = file.hasPrefix("---\n") ? file.range(of: "\n---\n").map { String(file[$0.upperBound...]) } ?? "" : file
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// A profile line is `Label: value`. One without a label can be read and not edited.
private struct ProfileLine: Identifiable {
    let label: String?
    let value: String
    var id: String { (label ?? "") + value }

    init(_ text: String) {
        if let colon = text.firstIndex(of: ":"), colon != text.startIndex {
            label = String(text[..<colon])
            value = text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        } else {
            label = nil
            value = text
        }
    }
}

struct LessonsScreen: View {
    @Environment(AppModel.self) private var app
    @State private var loaded = false

    var body: some View {
        let lessons = app.memory.lessons
        List {
            Section {
                if lessons.isEmpty {
                    if loaded { RickEmptyState(inline: "No lessons yet. Rick writes one when you correct it.") } else { ProgressView().frame(maxWidth: .infinity) }
                } else {
                    ForEach(lessons) { FactRow(fact: $0, isLesson: true) }
                }
            }
            .listRowBackground(Color.rickSurface)
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .readableColumn()
        .background(Color.rickSolid)
        .navigationTitle("Lessons")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: app.memory.revision) {
            await app.memory.refresh()
            loaded = true
        }
    }
}

/// One remembered fact: its words, the quote it rests on, its status and where it came from, and the actions to edit, pin or forget it.
/// Forgetting asks first, with an optional reason, because it reaches every device.
private struct FactRow: View {
    let fact: MemoryFact
    var isLesson = false
    var movedOut = false
    @Environment(AppModel.self) private var app
    @State private var editing = false
    @State private var confirmingForget = false
    @State private var reason = ""
    @State private var problem: String?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        accessoryLayout(stacked: typeSize.isAccessibilitySize, alignment: .top) {
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                Text(verbatim: fact.text).font(.rickBody).foregroundStyle(Color.rickTextPrimary).multilineTextAlignment(.leading)
                if let did = fact.did, !did.isEmpty { Text("After Rick: \(did)").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).lineLimit(3) }
                if !isLesson, !fact.source.isEmpty, fact.source != fact.text {
                    Text(verbatim: "\u{201C}\(fact.source)\u{201D}").font(.rickFootnote).italic().foregroundStyle(Color.rickTextSecondary).lineLimit(3)
                }
                if isLesson {
                    Text(verbatim: provenance).font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                } else {
                    Text("\(Text(fact.status.title).foregroundStyle(statusColor).fontWeight(.medium)) · \(details)").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            Menu {
                Button { editing = true } label: { Label("Edit", systemImage: "pencil") }
                if !isLesson {
                    Button { pin() } label: { fact.pinned ? Label("Unpin", systemImage: "pin.slash") : Label("Pin", systemImage: "pin") }
                }
                Button(role: .destructive) { confirmingForget = true } label: { Label("Forget", systemImage: "trash") }
            } label: {
                Image(systemName: "ellipsis.circle").font(.rickIcon).foregroundStyle(Color.rickTextSecondary).frame(minWidth: RickSize.hitTarget, minHeight: RickSize.hitTarget)
            }
            .accessibilityLabel(Text("Actions for this memory"))
        }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: Text("Edit")) { editing = true }
        .accessibilityActions { if !isLesson { Button(fact.pinned ? LocalizedStringKey("Unpin") : LocalizedStringKey("Pin")) { pin() } } }
        .accessibilityAction(named: Text("Forget")) { confirmingForget = true }
        .sheet(isPresented: $editing) {
            TextEditSheet(title: "Edit", label: "What Rick remembers", text: fact.text) { try await app.memory.edit(fact.id, text: $0) }
        }
        .alert("Forget this?", isPresented: $confirmingForget) {
            TextField("Why, if you like", text: $reason)
            Button("Forget", role: .destructive) {
                let why = reason.trimmingCharacters(in: .whitespacesAndNewlines)
                reason = ""
                Task { do { try await app.memory.forget(fact.id, reason: why) } catch { problem = error.localizedDescription } }
            }
            Button("Keep it", role: .cancel) { reason = "" }
        } message: {
            isLesson ? Text("It is removed on every device.") : Text("It is removed on every device. You can undo it under Recent changes.")
        }
        .alert("Rick could not change that", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: problem ?? "")
        }
    }

    private func pin() {
        Task { do { try await app.memory.pin(fact.id, !fact.pinned) } catch { problem = error.localizedDescription } }
    }

    private var statusColor: Color {
        switch fact.status {
        case .confirmed: .rickSuccess
        case .tentative: .rickWarning
        case .learned: .rickAccent
        }
    }

    /// Where it came from and when, such as "Learned from chat · Pinned · Dec 2, 2026".
    private var details: String {
        [fact.provenance == .outside ? MemorySource.outside.title : provenance, fact.pinned ? String(localized: "Pinned") : nil,
         movedOut ? String(localized: "Moved out of mind") : nil, fact.created.formatted(date: .abbreviated, time: .omitted)].compactMap { $0 }.joined(separator: " · ")
    }

    private var provenance: String {
        let phone = fact.writer?.surface == "phone"
        let how: String = if fact.handEdited || fact.writer?.path == .settings { String(localized: "Edited by you") }
        else if let writer = fact.writer {
            switch writer.path {
            case .tool: phone ? String(localized: "You asked on this \(UIDevice.current.localizedModel)") : String(localized: "You asked in chat")
            case .reflect: String(localized: "Learned from chat")
            case .retrospective: String(localized: "Learned after a task")
            case .style: String(localized: "Learned from how you write")
            case .settings: String(localized: "Edited by you")
            }
        } else if fact.origin.isEmpty { String(localized: "Written by hand") } else { String(localized: "Saved from chat") }
        return fact.confirmations > 1 ? how + ", " + String(localized: "said \(fact.confirmations) times") : how
    }
}

private extension MemoryStatus {
    var title: String {
        switch self {
        case .tentative: String(localized: "Tentative")
        case .learned: String(localized: "Learned")
        case .confirmed: String(localized: "Confirmed")
        }
    }
}

private extension MemorySource {
    var title: String {
        switch self {
        case .you: String(localized: "You wrote")
        case .learned: String(localized: "Learned")
        case .outside: String(localized: "Outside content")
        }
    }
}

private extension MemoryKind {
    var title: Text { Text(verbatim: name) }

    var name: String {
        switch self {
        case .fact: String(localized: "Facts")
        case .preference: String(localized: "Preferences")
        case .plan: String(localized: "Plans")
        case .event: String(localized: "Events")
        case .possession: String(localized: "Belongings")
        }
    }
}

/// A sheet to change one piece of text. It saves through `save`, shows why when that throws, and closes when it works.
private struct TextEditSheet: View {
    let title: LocalizedStringKey
    let label: LocalizedStringKey
    let save: (String) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var problem: String?
    @State private var saving = false
    @FocusState private var focused: Bool
    private let original: String

    init(title: LocalizedStringKey, label: LocalizedStringKey, text: String, save: @escaping (String) async throws -> Void) {
        self.title = title
        self.label = label
        self.save = save
        original = text
        _text = State(initialValue: text)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField(label, text: $text, axis: .vertical).lineLimit(1...12).focused($focused).submitLabel(.done)
                } footer: {
                    if let problem { Label { Text(verbatim: problem) } icon: { Image(systemName: RickTone.error.symbol) }.foregroundStyle(Color.rickError) }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { focused = true }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        saving = true
                        Task {
                            do { try await save(text.trimmingCharacters(in: .whitespacesAndNewlines)); dismiss() } catch { problem = error.localizedDescription }
                            saving = false
                        }
                    }
                    .disabled(saving || text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || text == original)
                }
            }
        }
    }
}

/// About you as a whole: one `Label: value` line each, and how Rick should work. Saves through `save`, shows why when that throws, and closes when it works.
private struct AboutYouSheet: View {
    let save: (String, String) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var profile: String
    @State private var instructions: String
    @State private var problem: String?
    @State private var saving = false
    private let original: (String, String)

    init(profile: String, instructions: String, save: @escaping (String, String) async throws -> Void) {
        self.save = save
        original = (profile, instructions)
        _profile = State(initialValue: profile)
        _instructions = State(initialValue: instructions)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name: Sam", text: $profile, axis: .vertical).lineLimit(2...12)
                } header: { Text("About you, one “Label: value” line each") }
                Section {
                    TextField("Keep replies short", text: $instructions, axis: .vertical).lineLimit(2...12)
                } header: { Text("How Rick should work") } footer: {
                    if let problem { Label { Text(verbatim: problem) } icon: { Image(systemName: RickTone.error.symbol) }.foregroundStyle(Color.rickError) }
                }
            }
            .navigationTitle("About you")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        saving = true
                        Task {
                            do { try await save(profile, instructions.trimmingCharacters(in: .whitespacesAndNewlines)); dismiss() } catch { problem = error.localizedDescription }
                            saving = false
                        }
                    }
                    .disabled(saving || (profile, instructions) == original)
                }
            }
        }
    }
}
