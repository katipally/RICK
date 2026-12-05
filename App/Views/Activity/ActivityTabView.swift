import RChat
import RStore
import SwiftUI

enum ActivitySection: String, CaseIterable, Identifiable {
    case activity, memory
    var id: String { rawValue }

    var label: String {
        switch self { case .activity: String(localized: "Activity"); case .memory: String(localized: "Memory") }
    }
}

private struct DueWatch: Equatable { let hidden: Bool; let next: Date? }

/// The Activity tab: Activity shows everything Rick does or will do, delegated tasks, what it watches and what happens at a set time.
/// Memory holds what Rick remembers.
struct ActivityTabView: View {
    private static let quietRunRefresh = Duration.seconds(60)
    @Bindable var core: RickCore
    /// Something outside the panel, such as a reminder's notification, asked to see Activity; this shows it and clears this.
    @Binding var activityRequested: Bool
    /// Something outside the panel, such as a suggestion, asked to see Memory; this shows it and clears this.
    @Binding var memoryRequested: Bool
    /// A task something outside the panel, such as a notification, asked to see; Activity opens it and clears this.
    @Binding var taskFocus: String?
    let canResumeTask: Bool
    let onResumeTask: (TaskRecord) -> Void
    @Environment(\.rickContentHidden) private var hidden
    @State private var report = SettingsReport()
    /// Outlives this view, which a tab swap tears down, so the list last loaded shows at once when Activity comes back.
    let keep: ModelKeep<ActivityModel>
    @State private var section = ActivitySection.activity
    /// Builds the unfiltered Needs you list for the badge, so the count is the section's own.
    @State private var badgeKeep = ActivityKeep()

    init(core: RickCore, keep: ModelKeep<ActivityModel> = ModelKeep(), activityRequested: Binding<Bool> = .constant(false), memoryRequested: Binding<Bool> = .constant(false),
         taskFocus: Binding<String?> = .constant(nil), canResumeTask: Bool = false, onResumeTask: @escaping (TaskRecord) -> Void = { _ in }) {
        self.core = core
        self.keep = keep
        _activityRequested = activityRequested
        _memoryRequested = memoryRequested
        _taskFocus = taskFocus
        self.canResumeTask = canResumeTask
        self.onResumeTask = onResumeTask
    }
    private var model: ActivityModel {
        keep.model {
            ActivityModel(store: core.agendaStore,
                          release: { [weak core] task in if let core { await core.waitStore.releaseIfIdle(task, tasks: core.taskStore, reason: "The follow-up was removed.") } })
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            RickSegmented(label: "Activity section", options: ActivitySection.allCases, selection: $section, title: \.label, badge: { $0 == .activity ? badgeKeep.list(inbox: core.inbox, agenda: model, query: "", doneLimit: 0).needsYou.count : 0 })
            SettingsBanner(report: report)
            switch section {
            case .activity: ActivityView(core: core, model: model, focus: $taskFocus, canResumeTask: canResumeTask, onResumeTask: onResumeTask)
            case .memory: MemoryPane(core: core)
            }
        }
        .toggleStyle(RickToggleStyle())
        .environment(\.settingsReport, report)
        .onChange(of: activityRequested, initial: true) { _, requested in
            guard requested else { return }
            section = .activity
            activityRequested = false
        }
        .onChange(of: taskFocus, initial: true) { _, id in
            if id != nil { section = .activity }
        }
        .onChange(of: memoryRequested, initial: true) { _, requested in
            guard requested else { return }
            section = .memory
            memoryRequested = false
        }
        .onChange(of: model.error) { if let message = model.error { report.fail(message); model.error = nil } }
        .taskAfterSwap(id: hidden, waits: model.loaded) {
            guard !hidden else { return }
            // A watch's quiet check may announce nothing, and "checked N ago" ages with the clock, so a slow read covers those.
            await ChangeFeed.follow([.rickScheduleChanged, .rickAgendaChanged, .rickTasksChanged], fallback: Self.quietRunRefresh) {
                await model.load()
                await core.inbox.refresh()
            }
        }
        // The clock moves an item from Scheduled to Needs you with no event, so one sleep waits for the next due time and re-arms when the lists change.
        .task(id: DueWatch(hidden: hidden, next: model.nextDueAt)) {
            guard !hidden, let next = model.nextDueAt else { return }
            try? await Task.sleep(for: .seconds(max(next.timeIntervalSinceNow, 0)))
            guard !Task.isCancelled else { return }
            await model.load()
        }
    }
}
