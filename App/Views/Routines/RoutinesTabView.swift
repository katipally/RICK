import RChat
import RStore
import SwiftUI

enum RoutinesSection: String, CaseIterable, Identifiable {
    case activity, meetings, memory, goals
    var id: String { rawValue }

    var label: String {
        switch self { case .activity: String(localized: "Activity"); case .meetings: String(localized: "Meetings"); case .memory: String(localized: "Memory"); case .goals: String(localized: "Goals") }
    }
}

private struct DueWatch: Equatable { let hidden: Bool; let next: Date? }

/// The Routines tab: Activity shows everything Rick does or will do, delegated tasks and what happens at a set time, as a reminder, a routine file or a follow-up, and adds a reminder or a routine file by hand.
/// Meetings holds what Rick recorded, Memory what Rick remembers, and Goals what the person is working toward.
struct RoutinesTabView: View {
    private static let quietRunRefresh = Duration.seconds(60)
    @Bindable var core: RickCore
    /// Something outside the panel, such as a reminder's notification, asked to see the routines list; this shows it and clears this.
    @Binding var routinesRequested: Bool
    /// Something outside the panel, such as a suggestion, asked to see Memory; this shows it and clears this.
    @Binding var memoryRequested: Bool
    /// A task something outside the panel, such as a notification, asked to see; Activity opens it and clears this.
    @Binding var taskFocus: String?
    let canResumeTask: Bool
    let onResumeTask: (TaskRecord) -> Void
    @Environment(\.rickContentHidden) private var hidden
    @State private var report = SettingsReport()
    /// Outlives this view, which a tab swap tears down, so the list last loaded shows at once when Routines comes back.
    let keep: ModelKeep<RoutinesModel>
    @State private var section = RoutinesSection.activity

    init(core: RickCore, keep: ModelKeep<RoutinesModel> = ModelKeep(), routinesRequested: Binding<Bool> = .constant(false), memoryRequested: Binding<Bool> = .constant(false),
         taskFocus: Binding<String?> = .constant(nil), canResumeTask: Bool = false, onResumeTask: @escaping (TaskRecord) -> Void = { _ in }) {
        self.core = core
        self.keep = keep
        _routinesRequested = routinesRequested
        _memoryRequested = memoryRequested
        _taskFocus = taskFocus
        self.canResumeTask = canResumeTask
        self.onResumeTask = onResumeTask
    }
    private var model: RoutinesModel {
        keep.model {
            RoutinesModel(store: core.routineStore, delegate: { [weak core] in core?.delegate },
                          release: { [weak core] task in if let core { await core.waitStore.releaseIfIdle(task, tasks: core.taskStore, reason: "The follow-up was removed.") } },
                          approveFile: { [weak core] id in try await core?.approveRoutineFile(id) })
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: RickSpacing.md) {
            RickSegmented(label: "Routines section", options: RoutinesSection.allCases, selection: $section, title: \.label, badge: { $0 == .activity ? model.unread : 0 })
            SettingsBanner(report: report)
            switch section {
            case .activity: ActivityView(core: core, model: model, focus: $taskFocus, canResumeTask: canResumeTask, onResumeTask: onResumeTask)
            case .meetings: MeetingsPane(core: core)
            case .goals: GoalsPane(core: core)
            case .memory:
                SettingsPage {
                    SettingsSection("Learning") {
                        SettingsToggle("Suggest things to remember",
                                       footnote: "After a reply, Rick may offer to remember a lasting fact you stated about yourself, such as a pet's name. It reads only your own typed or spoken words and Rick's reply before them, never a page, mail, file or tool result, using the model you selected, which may be a cloud model. With Learn automatically off, nothing is saved until you say Yes.",
                                       isOn: Binding(get: { core.memorySuggestions }, set: { value in report.attempt { try core.setMemorySuggestions(value) } }))
                        SettingsToggle("Learn automatically",
                                       footnote: "Rick saves everyday facts you state about yourself without asking, and with a model selected, keeps rules from your corrections as hints, not orders. Health, money, legal, home location and other people's private details still ask first. Anything you wrote or edited yourself is never changed without asking. See and undo it all below.",
                                       isOn: Binding(get: { core.learnAutomatically }, set: { value in report.attempt { try core.setLearnAutomatically(value) } }))
                    }
                    LearnedMemory(core: core)
                    MemorySettingsView(core: core)
                }
            }
        }
        .toggleStyle(RickToggleStyle())
        .environment(\.settingsReport, report)
        .onChange(of: routinesRequested, initial: true) { _, requested in
            guard requested else { return }
            section = .activity
            routinesRequested = false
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
    }
}
