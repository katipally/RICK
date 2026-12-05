import RHome
import SwiftUI

extension EnvironmentValues {
    /// Where saved facts are read and forgotten from. Without it a reply's memory note stays closed.
    @Entry var memoryStore: MemoryStore?
    /// Its `showMemory` brings up the list of everything Rick remembers. A reference, so passing it never invalidates a reply.
    @Entry var historyUI: HistoryUIState?
}

/// Under a reply that drew on memory: says so, and opens to the facts it used, each with Forget.
struct MemoryUsedNote: View {
    let use: MemoryUse
    @Environment(\.memoryStore) private var store
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.xs) {
            Button { expanded.toggle() } label: {
                HStack(spacing: RickSpacing.xs) {
                    Label("Used memory", systemImage: "brain").symbolRenderingMode(.hierarchical)
                    RickChevron(open: expanded)
                }
                .font(.rickFootnote)
                .foregroundStyle(Color.rickTextTertiary)
            }
            .buttonStyle(.rick(.ghost, size: .bare))
            .disabled(store == nil)
            .accessibilityLabel("Used memory")
            .accessibilityValue(expanded ? Text("Expanded") : Text("Collapsed"))
            .accessibilityHint("Shows the memories this reply used")
            if expanded, let store { MemoryUsedList(use: use, store: store) }
        }
        .padding(.top, RickSpacing.hair)
        .rickAnimation(.reveal, value: expanded)
    }
}

private struct MemoryUsedList: View {
    let use: MemoryUse
    let store: MemoryStore
    /// The last forget, so it can be undone here.
    @State private var undoable: (entry: String, text: String)?
    @State private var error: String?
    @State private var live: [String: MemoryFact] = [:]
    @State private var loaded = false
    @Environment(\.historyUI) private var historyUI

    /// Rows past this many are reached in the full list.
    private static let rowLimit = 8

    /// The facts to list, as the reply used them. A fact saved before its text was recorded and gone since has nothing to show.
    private var entries: [(id: String, text: String)] {
        use.ids.compactMap { id in (use.texts[id] ?? live[id]?.text).map { (id, $0) } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.sm) {
            if !loaded {
                ProgressView().controlSize(.small)
            } else if live.isEmpty && undoable == nil {
                Text("These memories have been forgotten.").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary)
            }
            ForEach(entries.prefix(Self.rowLimit), id: \.id) { row($0.id, $0.text) }
            if entries.count > Self.rowLimit {
                Text("\(entries.count - Self.rowLimit) more in Memory.").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary)
            }
            if let undoable {
                HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
                    Text("Forgot “\(undoable.text)”").font(.rickFootnote).foregroundStyle(Color.rickTextSecondary).lineLimit(2)
                    Spacer(minLength: 0)
                    Button("Undo") { Task { await undo(undoable.entry) } }
                }
            }
            if let error { Text(error).font(.rickFootnote).foregroundStyle(Color.rickError) }
            Button("Open Memory") { historyUI?.showMemory() }.accessibilityHint("Shows everything Rick remembers")
        }
        .controlSize(.small)
        .padding(RickSpacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: RickRadius.control, style: .continuous).fill(Color.rickWell))
        .accessibilityElement(children: .contain)
        .task { await reload() }
    }

    private func row(_ id: String, _ text: String) -> some View {
        let forgotten = use.isForgotten(id)
        return HStack(alignment: .firstTextBaseline, spacing: RickSpacing.sm) {
            if forgotten {
                Text("A forgotten memory").font(.rickCaption).foregroundStyle(Color.rickTextTertiary)
            } else {
                VStack(alignment: .leading, spacing: RickSpacing.hair) {
                    Text(text).font(.rickCaption).foregroundStyle(Color.rickTextPrimary).fixedSize(horizontal: false, vertical: true)
                    if use.recalled.contains(id) { Text("Looked up for this reply").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
                    if loaded, live[id] == nil { Text("No longer saved").font(.rickFootnote).foregroundStyle(Color.rickTextTertiary) }
                }
                .accessibilityElement(children: .combine)
            }
            Spacer(minLength: 0)
            if !forgotten, let fact = live[id] {
                Button("Forget") { Task { await forget(fact) } }.accessibilityLabel("Forget \(text)")
            }
        }
    }

    private func forget(_ fact: MemoryFact) async {
        do {
            try await store.forget(id: fact.id, device: "Mac")
            undoable = await store.lastChange(of: fact.id).map { ($0.id, fact.text) }
            error = nil
        } catch { self.error = error.localizedDescription }
        await reload()
    }

    private func undo(_ entry: String) async {
        do { try await store.undo(entry); error = nil } catch { self.error = error.localizedDescription }
        undoable = nil
        await reload()
    }

    private func reload() async {
        var found: [String: MemoryFact] = [:]
        for id in use.ids { found[id] = await store.fact(id: id) }
        live = found
        loaded = true
    }
}
