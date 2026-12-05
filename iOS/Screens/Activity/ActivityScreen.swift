import RDesign
import RStore
import SwiftUI
import UIKit

/// All of Rick's work on one page, grouped as the Mac groups it: what needs the person (approvals included), what runs, what Rick watches, what waits, what is scheduled and what just finished.
/// Each group hides when empty. The plus button starts a reminder in the composer; a watch is made by asking Rick in chat.
struct ActivityScreen: View {
    @Environment(AppModel.self) private var app
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var loaded = false
    @State private var interestOwner = UUID()

    var body: some View {
        let groups = app.activity.groups
        let failure = app.activity.failure ?? app.work.failure
        ZStack {
            Color.rickSolid.ignoresSafeArea()
            if groups.isEmpty {
                if loaded {
                    empty
                } else {
                    ProgressView()
                }
            } else {
                list(groups, failure: failure)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if groups.isEmpty, let failure { errorLabel(failure).padding(RickSpacing.md).frame(maxWidth: .infinity, alignment: .leading).background(Color.rickError.opacity(RickOpacity.wash)) }
        }
        .navigationTitle("Activity")
        .navigationBarTitleDisplayMode(.large)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("New reminder", systemImage: "plus") { app.startTyping(String(localized: "Remind me ", comment: "Starts a message to Rick asking for a reminder; the person finishes it")) }
            }
        }
        .task {
            await app.activity.refresh()
            loaded = true
        }
        .task(id: app.activity.nextDueAt) {
            guard let next = app.activity.nextDueAt else { return }
            try? await Task.sleep(for: .seconds(max(next.timeIntervalSinceNow, 0)))
            guard !Task.isCancelled else { return }
            await app.activity.refresh()
        }
        .onChange(of: !groups.inFlight.isEmpty && scenePhase == .active, initial: true) { _, on in app.work.setLiveInterest(on, owner: interestOwner) }
        .onDisappear { app.work.setLiveInterest(false, owner: interestOwner) }
    }

    /// Centered on the whole screen; at accessibility sizes it sits below the large title and scrolls when it still does not fit.
    private var empty: some View {
        let state = RickEmptyState(symbol: "checklist", title: "Nothing here yet", message: "Work you hand to Rick, what you ask him to watch and your reminders show up here.").padding(.horizontal, RickSpacing.lg)
        return ViewThatFits(in: .vertical) {
            state
            ScrollView { state }
        }
        .ignoresSafeArea(edges: typeSize.isAccessibilitySize ? [] : .top)
    }

    private func list(_ groups: ActivityModel.Groups, failure: String?) -> some View {
        List {
            if let failure { errorLabel(failure).listRowBackground(Color.rickError.opacity(RickOpacity.wash)) }
            work("Needs you", groups.needsYou)
            work("In flight", groups.inFlight)
            agenda("Watching", groups.watching, footer: nil)
            work("Waiting", groups.waiting)
            agenda("Scheduled", groups.scheduled, footer: "Reminders go off on this \(UIDevice.current.localizedModel), even when the Mac is off.")
            work("Recently done", groups.recentlyDone)
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .readableColumn()
    }

    private func errorLabel(_ failure: String) -> some View {
        Label { Text(verbatim: failure) } icon: { Image(systemName: RickTone.error.symbol) }
            .font(.rickCaption)
            .foregroundStyle(Color.rickError)
    }

    @ViewBuilder
    private func work(_ title: LocalizedStringKey, _ items: [ActivityModel.Item]) -> some View {
        if !items.isEmpty {
            Section { ForEach(items) { WorkRow(item: $0) } } header: { header(title) }.listRowBackground(Color.rickSurface)
        }
    }

    @ViewBuilder
    private func agenda(_ title: LocalizedStringKey, _ items: [AgendaItem], footer: LocalizedStringKey?) -> some View {
        if !items.isEmpty {
            Section {
                ForEach(items) { AgendaRow(item: $0) }
            } header: {
                header(title)
            } footer: {
                if let footer { Text(footer) }
            }
            .listRowBackground(Color.rickSurface)
        }
    }

    private func header(_ title: LocalizedStringKey) -> some View { RickSectionHeader(title: title).textCase(nil) }
}

private extension ActivityModel.Groups {
    var isEmpty: Bool { needsYou.isEmpty && inFlight.isEmpty && watching.isEmpty && waiting.isEmpty && scheduled.isEmpty && recentlyDone.isEmpty }
}
