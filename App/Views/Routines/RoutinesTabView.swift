import RStore
import SwiftUI

enum RoutinesSection: String, CaseIterable, Identifiable {
    case routines, meetings, memory
    var id: String { rawValue }

    var label: String {
        switch self { case .routines: String(localized: "Routines"); case .meetings: String(localized: "Meetings"); case .memory: String(localized: "Memory") }
    }
}

private struct DueWatch: Equatable { let hidden: Bool; let next: Date? }

/// The Routines tab: build a routine by hand, then see everything Rick does at a set time: what is due, what repeats and what happens once, as a reminder, a task or a follow-up.
/// Meetings holds what Rick recorded, and Memory what Rick remembers.
struct RoutinesTabView: View {
    private static let quietRunRefresh = Duration.seconds(60)
    @Bindable var core: RickCore
    /// Something outside the panel, such as a reminder's notification, asked to see the routines list; this shows it and clears this.
    @Binding var routinesRequested: Bool
    /// Something outside the panel, such as a suggestion, asked to see Memory; this shows it and clears this.
    @Binding var memoryRequested: Bool
    @Environment(\.rickContentHidden) private var hidden
    @State private var report = SettingsReport()
    /// Outlives this view, which a tab swap tears down, so the list last loaded shows at once when Routines comes back.
    let keep: ModelKeep<RoutinesModel>
    @State private var section = RoutinesSection.routines
    @State private var form = RoutineForm()
    @State private var expanded: String?
    @State private var edits: [String: RoutineEdit] = [:]
    @State private var removing: Routine?

    init(core: RickCore, keep: ModelKeep<RoutinesModel> = ModelKeep(), routinesRequested: Binding<Bool> = .constant(false), memoryRequested: Binding<Bool> = .constant(false)) {
        self.core = core
        self.keep = keep
        _routinesRequested = routinesRequested
        _memoryRequested = memoryRequested
    }
    private var model: RoutinesModel {
        keep.model {
            RoutinesModel(store: core.routineStore, delegate: { [weak core] in core?.delegate },
                          release: { [weak core] task in if let core { await core.waitStore.releaseIfIdle(task, tasks: core.taskStore, reason: "The follow-up was removed.") } })
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            RickSegmented(label: "Routines section", options: RoutinesSection.allCases, selection: $section, title: \.label)
            SettingsBanner(report: report)
            switch section {
            case .routines: routines
            case .meetings: MeetingsPane(core: core)
            case .memory:
                SettingsPage {
                    LearnedMemory(core: core)
                    MemorySettingsView(core: core)
                }
            }
        }
        .toggleStyle(RickToggleStyle())
        .environment(\.settingsReport, report)
        .onChange(of: routinesRequested, initial: true) { _, requested in
            guard requested else { return }
            section = .routines
            routinesRequested = false
        }
        .onChange(of: memoryRequested, initial: true) { _, requested in
            guard requested else { return }
            section = .memory
            memoryRequested = false
        }
        .onChange(of: model.error) { if let message = model.error { report.fail(message); model.error = nil } }
        .taskAfterSwap(id: hidden, waits: model.loaded) {
            guard !hidden else { return }
            // A routine's last run changes with its task (announced) and, for a skipped or quiet run that starts no task, with nothing, so a slow read covers those.
            await ChangeFeed.follow([.rickScheduleChanged, .rickRoutinesChanged, .rickTasksChanged], fallback: Self.quietRunRefresh) { await model.load() }
        }
        // The clock moves an item from Upcoming to Due with no event, so one sleep waits for the next due time and re-arms when the lists change.
        .task(id: DueWatch(hidden: hidden, next: model.nextDueAt)) {
            guard !hidden, let next = model.nextDueAt else { return }
            try? await Task.sleep(for: .seconds(max(next.timeIntervalSinceNow, 0)))
            guard !Task.isCancelled else { return }
            await model.load()
        }
        .heldConfirmationDialog("Remove “\(removing?.name ?? "")”?", item: $removing) { routine in
            Button("Remove", role: .destructive) { Task { await model.remove(routine) } }
        } message: { _ in Text("Its run history goes with it.") }
    }

    private var routines: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: RickSpacing.md) {
                RoutineNotices(model: model)
                SettingsDisclosure("Add by hand") {
                    VStack(alignment: .leading, spacing: RickSpacing.sm) {
                        RoutineFormFields(form: $form)
                        HStack {
                            Spacer(minLength: 0)
                            Button("Add") { Task { if await model.add(form.draft()) { form = RoutineForm() } } }.buttonStyle(.rick(.primary)).disabled(form.problem != nil)
                        }
                    }.rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
                }
                Text("Routines run with nobody watching, so anything that needs your approval is blocked. Run one with you here to see what it needs.").settingsFootnote()
                if !model.loaded {
                    ProgressView().controlSize(.small)
                } else if model.showsEmptyState {
                    RickEmptyState(symbol: "clock.arrow.2.circlepath", title: "Nothing scheduled", message: "Type /routine in the composer, or ask Rick, for example “Remind me at 5 to call mom”.")
                        .frame(minHeight: 180)
                }
                // A page of each part is fifty rows, and the next loads as the last one appears. A row being edited keeps its draft in `edits`, so a row that scrolls away and back is unharmed.
                bucketSection(.due, title: "Due")
                bucketSection(.upcoming, title: "Scheduled")
                bucketSection(.finished, title: "Done")
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, RickSpacing.xs)
        }
        .scrollBounceBehavior(.basedOnSize)
        .rickScrollEdges()
    }

    @ViewBuilder private func bucketSection(_ scope: RoutineStore.Scope, title: LocalizedStringKey) -> some View {
        let bucket = model.bucket(scope)
        if !bucket.items.isEmpty {
            LazyVStack(alignment: .leading, spacing: RickSpacing.sm) {
                RickSectionHeader(title: title)
                ForEach(bucket.items) { routine in
                    RoutineRow(routine: routine, model: model, expanded: expanded == routine.id, onToggle: { expanded = expanded == routine.id ? nil : routine.id },
                               onOpenTask: openTask, onOpenChat: { show(.chat($0)) }, onRemove: { removing = routine },
                               edit: Binding(get: { edits[routine.id] }, set: { edits[routine.id] = $0 }))
                        .onAppear { if routine.id == bucket.items.last?.id { model.loadMore(scope) } }
                }
            }
        }
    }

    private func show(_ link: DeepLink) { Task { await link.show() } }

    private func openTask(_ id: String) {
        Task { if let services = try? await RickRuntime.shared.ready() { services.manager.openTask(id) } }
    }
}
