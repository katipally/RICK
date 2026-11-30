import RDesign
import RHome
import SwiftUI
import UIKit

/// What Rick knows about the person: the profile, every remembered fact with a filter by kind, and what Rick learned from past work.
/// Memory is not loaded at launch, so the page reads it when it opens.
struct MemoryScreen: View {
    @Environment(AppModel.self) private var app
    @State private var loaded = false
    @State private var kind: MemoryKind?
    @State private var editingProfile: ProfileLine?
    @State private var query = ""
    @State private var searching = false
    @State private var adding = false

    var body: some View {
        let memory = app.memory
        let kinds = MemoryKind.allCases.filter { present in memory.facts.contains { $0.kind == present } }
        let active = kind.flatMap { kinds.contains($0) ? $0 : nil }
        let words = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let byKind = active.map { wanted in memory.facts.filter { $0.kind == wanted } } ?? memory.facts
        let shown = words.isEmpty ? byKind : byKind.filter { $0.text.localizedStandardContains(words) }
        List {
            Section { profile(memory.profile) } header: { RickSectionHeader(title: "About you").textCase(nil) }
                .listRowBackground(Color.rickSurface)
            Section {
                if kinds.count > 1 { chips(kinds, active: active).listRowInsets(EdgeInsets()).listRowBackground(Color.clear) }
                if shown.isEmpty {
                    if loaded { RickEmptyState(inline: words.isEmpty ? "Nothing remembered yet. Rick saves what matters as you chat." : "Nothing remembered matches that.") } else { ProgressView().frame(maxWidth: .infinity) }
                } else {
                    ForEach(shown) { FactRow(fact: $0) }
                }
            } header: { RickSectionHeader(title: "Remembered").textCase(nil) } footer: {
                CapNote(shown: memory.facts.count, total: memory.factsTotal)
            }
                .listRowBackground(Color.rickSurface)
            Section {
                NavigationLink { LessonsScreen() } label: {
                    VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                        Text("Lessons").font(.rickRowEmphasis).foregroundStyle(Color.rickTextPrimary)
                        Text("What Rick learned from past work").font(.rickCaption).foregroundStyle(Color.rickTextSecondary)
                    }
                    .frame(minHeight: RickSize.hitTarget)
                }
            }
            .listRowBackground(Color.rickSurface)
            Section { SyncFooter() }.listRowBackground(Color.clear)
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .readableColumn()
        .background(Color.rickSolid)
        .navigationTitle("Memory")
        .navigationBarTitleDisplayMode(.large)
        .searchable(text: $query, isPresented: $searching, prompt: Text("Search memory"))
        .toolbar { ToolbarItem(placement: .primaryAction) { Button("Add a fact", systemImage: "plus") { adding = true } } }
        .task {
            await app.memory.refresh()
            loaded = true
        }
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
                    ForEach(lessons) { FactRow(fact: $0, showsKind: false) }
                }
            } footer: {
                CapNote(shown: lessons.count, total: app.memory.lessonsTotal)
            }
            .listRowBackground(Color.rickSurface)
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .readableColumn()
        .background(Color.rickSolid)
        .navigationTitle("Lessons")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await app.memory.refresh()
            loaded = true
        }
    }
}

/// Says so when a list holds only the newest of what the store keeps, since nothing else shows the rest exists.
private struct CapNote: View {
    let shown: Int
    let total: Int

    var body: some View {
        if total > shown { Text("Showing the newest \(shown) of \(total)") }
    }
}

/// One remembered fact: its words, where it came from, and the actions to edit or forget it. Forgetting asks first, because it reaches every device.
private struct FactRow: View {
    let fact: MemoryFact
    var showsKind = true
    @Environment(AppModel.self) private var app
    @State private var editing = false
    @State private var confirmingForget = false
    @State private var problem: String?

    var body: some View {
        HStack(alignment: .top, spacing: RickSpacing.sm) {
            VStack(alignment: .leading, spacing: RickSpacing.xxs) {
                Text(verbatim: fact.text).font(.rickBody).foregroundStyle(Color.rickTextPrimary).multilineTextAlignment(.leading)
                if let did = fact.did, !did.isEmpty { Text("After Rick: \(did)").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).lineLimit(3) }
                Text(verbatim: showsKind ? "\(fact.kind.name) · \(provenance)" : provenance)
                    .font(.rickFootnote)
                    .foregroundStyle(Color.rickTextTertiary)
            }
            Spacer(minLength: RickSpacing.sm)
            Menu {
                Button { editing = true } label: { Label("Edit", systemImage: "pencil") }
                Button(role: .destructive) { confirmingForget = true } label: { Label("Forget", systemImage: "trash") }
            } label: {
                Image(systemName: "ellipsis.circle").font(.rickIcon).foregroundStyle(Color.rickTextSecondary).frame(minWidth: RickSize.hitTarget, minHeight: RickSize.hitTarget)
            }
            .accessibilityLabel(Text("Actions for this memory"))
        }
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: Text("Edit")) { editing = true }
        .accessibilityAction(named: Text("Forget")) { confirmingForget = true }
        .sheet(isPresented: $editing) {
            TextEditSheet(title: "Edit", label: "What Rick remembers", text: fact.text) { try await app.memory.edit(fact.id, text: $0) }
        }
        .confirmationDialog("Forget this?", isPresented: $confirmingForget, titleVisibility: .visible) {
            Button("Forget", role: .destructive) {
                Task { do { try await app.memory.forget(fact.id) } catch { problem = error.localizedDescription } }
            }
            Button("Keep it", role: .cancel) {}
        } message: {
            Text("It is removed on every device and cannot be undone.")
        }
        .alert("Rick could not forget that", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(verbatim: problem ?? "")
        }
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

/// How the last sync went and when, in one line under a page whose data syncs.
private struct SyncFooter: View {
    @Environment(AppModel.self) private var app

    var body: some View {
        let look = app.sync.look
        ViewThatFits(in: .horizontal) {
            HStack(spacing: RickSpacing.xs) { status(look); updated }
            VStack(alignment: .leading, spacing: RickSpacing.xxs) { status(look); updated }
        }
        .font(.rickFootnote)
        .foregroundStyle(Color.rickTextTertiary)
        .accessibilityElement(children: .combine)
    }

    private func status(_ look: StateLook) -> some View {
        Label(look.title, systemImage: look.symbol)
    }

    @ViewBuilder
    private var updated: some View {
        if let date = app.sync.lastSynced { HStack(spacing: RickSpacing.xxs) { Text("Updated"); RelativeTimeText(date: date) } }
    }
}
