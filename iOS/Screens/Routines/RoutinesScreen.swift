import RDesign
import SwiftUI

/// All of Rick's work on one page, grouped as the Mac groups it: what needs the person, what runs, what waits, what is scheduled and what just finished.
/// Each group hides when empty. The plus button adds a reminder or asks Rick for a routine, which is a file on the Mac; a routine is changed by asking Rick from its sheet.
struct RoutinesScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @State private var loaded = false
    @State private var interestOwner = UUID()
    @State private var adding = false

    var body: some View {
        let groups = app.routines.groups
        let failure = app.routines.failure ?? app.work.failure
        ScrollViewReader { proxy in
            ZStack {
                Color.rickSolid.ignoresSafeArea()
                if groups.isEmpty {
                    if loaded {
                        RickEmptyState(symbol: "checklist", title: "Nothing here yet", message: "Work you hand to Rick and the routines you set show up here.").ignoresSafeArea(edges: .top)
                    } else {
                        ProgressView()
                    }
                } else {
                    list(groups, failure: failure)
                }
            }
            .onChange(of: loaded ? app.routineFocus : nil, initial: true) { _, id in
                guard let id else { return }
                app.routineFocus = nil
                withAnimation { proxy.scrollTo(id, anchor: .top) }
                app.sheet = .routine(id)
            }
        }
        .navigationTitle("Routines")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu("New", systemImage: "plus") {
                    Button("New reminder", systemImage: "bell") { adding = true }
                    Button("Ask Rick for a routine", systemImage: "sparkles") { app.startChat(asking: RoutineAsk.make) }
                }
            }
        }
        .sheet(isPresented: $adding) { ReminderEditor().presentationBackground(Color.rickSolid) }
        .task {
            await app.routines.refresh()
            loaded = true
        }
        .onChange(of: !groups.inFlight.isEmpty && scenePhase == .active, initial: true) { _, on in app.work.setLiveInterest(on, owner: interestOwner) }
        .onDisappear { app.work.setLiveInterest(false, owner: interestOwner) }
    }

    private func list(_ groups: RoutinesModel.Groups, failure: String?) -> some View {
        List {
            if let failure {
                Label { Text(verbatim: failure) } icon: { Image(systemName: RickTone.error.symbol) }
                    .font(.rickCaption)
                    .foregroundStyle(Color.rickError)
                    .listRowBackground(Color.rickError.opacity(RickOpacity.wash))
            }
            work("Needs you", groups.needsYou)
            work("In flight", groups.inFlight)
            work("Waiting", groups.waiting)
            if !groups.scheduled.isEmpty {
                Section { ForEach(groups.scheduled) { RoutineRow(routine: $0) } } header: { header("Scheduled") }.listRowBackground(Color.rickSurface)
            }
            work("Recently done", groups.recentlyDone)
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .readableColumn()
    }

    @ViewBuilder
    private func work(_ title: LocalizedStringKey, _ items: [RoutinesModel.Item]) -> some View {
        if !items.isEmpty {
            Section { ForEach(items) { WorkRow(item: $0) } } header: { header(title) }.listRowBackground(Color.rickSurface)
        }
    }

    private func header(_ title: LocalizedStringKey) -> some View { RickSectionHeader(title: title).textCase(nil) }
}

private extension RoutinesModel.Groups {
    var isEmpty: Bool { needsYou.isEmpty && inFlight.isEmpty && waiting.isEmpty && scheduled.isEmpty && recentlyDone.isEmpty }
}
