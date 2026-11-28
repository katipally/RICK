import RDesign
import SwiftUI

/// All of Rick's work on one page, grouped as the Mac groups it: what needs the person, what runs, what waits, what is scheduled and what just finished.
/// Each group hides when empty. There is no way to make a routine here, because the routines model has no create.
struct RoutinesScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @State private var loaded = false
    @State private var interestOwner = UUID()

    var body: some View {
        let groups = app.routines.groups
        let failure = app.routines.failure ?? app.work.failure
        ZStack {
            Color.rickSolid.ignoresSafeArea()
            if groups.isEmpty {
                if loaded { RickEmptyState(symbol: "checklist", title: "Nothing here yet", message: "Work you hand to Rick and the routines you set show up here.") }
            } else {
                list(groups, failure: failure)
            }
        }
        .navigationTitle("Routines")
        .navigationBarTitleDisplayMode(.large)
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

    private func header(_ title: LocalizedStringKey) -> some View { RickSectionHeader(title: title).textCase(nil).dynamicTypeSize(...DynamicTypeSize.xxxLarge) }
}

private extension RoutinesModel.Groups {
    var isEmpty: Bool { needsYou.isEmpty && inFlight.isEmpty && waiting.isEmpty && scheduled.isEmpty && recentlyDone.isEmpty }
}
