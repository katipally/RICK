import AppKit
import RChat
import RStore
import SwiftUI

/// What Activity lists: delegated tasks and routines in one pass, each task once. A routine run's task is a task row tagged with its routine,
/// and a follow-up that is already a Waiting task row is not scheduled a second time. O(T + R log R) for T tasks and R routines.
@MainActor
struct ActivityModel {
    enum Entry: Identifiable {
        case task(TaskRecord)
        case routine(Routine)

        var id: String {
            switch self {
            case .task(let task): "task-" + task.id
            case .routine(let routine): Self.routineID(routine.id)
            }
        }

        static func routineID(_ routine: String) -> String { "routine-" + routine }

        fileprivate var date: Date {
            switch self {
            case .task(let task): task.updatedAt
            case .routine(let routine): routine.completedAt ?? routine.createdAt
            }
        }
    }

    private(set) var needsYou: [Entry] = []
    private(set) var inFlight: [Entry] = []
    private(set) var waiting: [Entry] = []
    private(set) var scheduled: [Entry] = []
    /// Newest first, cut to the `doneLimit` the model was made with.
    private(set) var done: [Entry] = []
    private(set) var doneCount = 0
    /// The routine each run's task belongs to.
    private(set) var routineNames: [TaskID: String] = [:]
    /// The tasks that have a row on screen.
    private(set) var shownTasks: Set<TaskID> = []

    var isEmpty: Bool { needsYou.isEmpty && inFlight.isEmpty && waiting.isEmpty && scheduled.isEmpty && doneCount == 0 }

    init(inbox: DelegateInbox, routines model: RoutinesModel, query: String, doneLimit: Int?) {
        var names: [TaskID: String] = [:]
        for routine in model.routines {
            for id in [routine.lastRun?.taskID, routine.taskID] { if let id, names[id] == nil { names[id] = routine.name } }
        }
        let words = query.split(separator: " ")
        func matches(_ fields: [String]) -> Bool { words.allSatisfy { word in fields.contains { $0.localizedCaseInsensitiveContains(word) } } }
        var seen: Set<TaskID> = []
        func tasks(_ section: DelegateInbox.Section) -> [TaskRecord] {
            inbox.rows(section).filter { record in
                matches([record.goal, record.title ?? "", record.doneWhen ?? "", names[record.id] ?? ""]) && seen.insert(record.id).inserted
            }
        }
        let parked = tasks(.waiting)
        let parkedIDs = Set(parked.map(\.id))
        func routineEntries(_ list: [Routine]) -> [Entry] {
            list.filter { !($0.isFollowUp && $0.taskID.map(parkedIDs.contains) == true) && matches([$0.name, $0.prompt]) }.map(Entry.routine)
        }
        let finished = (tasks(.done).map(Entry.task) + routineEntries(model.finished.items)).sorted { $0.date > $1.date }
        needsYou = tasks(.needsYou).map(Entry.task) + routineEntries(model.due.items)
        inFlight = tasks(.running).map(Entry.task)
        waiting = parked.map(Entry.task)
        scheduled = routineEntries(model.upcoming.items.sorted { ($0.nextAt ?? .distantFuture) < ($1.nextAt ?? .distantFuture) })
        doneCount = finished.count
        done = doneLimit.map { Array(finished.prefix($0)) } ?? finished
        routineNames = names
        shownTasks = Set((needsYou + inFlight + waiting + done).compactMap { entry -> TaskID? in
            if case .task(let task) = entry { return task.id }
            return nil
        })
    }
}

/// Holds the Activity model between redraws, so a redraw for a row's own state, a form being typed in or a dialog reuses it.
/// It is built again when the query or the done limit changes, or when anything it read in the inbox or the routines changes.
@MainActor @Observable
final class ActivityKeep {
    /// Bumped when what the kept model read changes. The body reads it, which is what redraws the view after a reuse read nothing else.
    private var generation = 0
    @ObservationIgnored private var kept: (generation: Int, query: String, doneLimit: Int?, model: ActivityModel)?

    func model(inbox: DelegateInbox, routines: RoutinesModel, query: String, doneLimit: Int?) -> ActivityModel {
        if let kept, kept.generation == generation, kept.query == query, kept.doneLimit == doneLimit { return kept.model }
        let model = withObservationTracking { ActivityModel(inbox: inbox, routines: routines, query: query, doneLimit: doneLimit) } onChange: { [weak self] in
            // Inbox and routines change on the main actor; dropping the model at once keeps a body that runs before the bump from reusing it.
            MainActor.assumeIsolated { self?.kept = nil }
            Task { @MainActor in self?.generation += 1 }
        }
        kept = (generation, query, doneLimit, model)
        return model
    }
}

/// Routines > Activity: what needs you, what Rick is doing, what waits, what is scheduled and what finished, for delegated tasks and routines alike.
/// A task opens in place, and a notification or the task strip lands here with its task open.
struct ActivityView: View {
    private static let doneShown = 8
    /// What a focus request starts with when it names a routine and not a task.
    static let routineFocus = "routine:"
    let core: RickCore
    let model: RoutinesModel
    /// A task something outside the panel asked to see; this opens it and clears this.
    @Binding var focus: String?
    let canResumeTask: Bool
    let onResumeTask: (TaskRecord) -> Void
    @State private var query = ""
    @State private var showAllDone = false
    @State private var form = ReminderForm()
    @State private var expanded: String?
    @State private var edits: [String: RoutineEdit] = [:]
    @State private var removing: Routine?
    @State private var keep = ActivityKeep()
    /// The row id a focus request asked to see, until the list has scrolled to it.
    @State private var scrollTarget: String?
    @Environment(\.rickContentHidden) private var hidden
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct ScrollRequest: Equatable { let target: String?; let loaded: Bool; let open: String? }

    private var inbox: DelegateInbox { core.inbox }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: RickSpacing.md) {
                    if let id = inbox.opened {
                        TaskDetailView(inbox: inbox, id: id, canResumeInChat: canResumeTask, onResumeInChat: onResumeTask)
                    } else {
                        content
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, RickSpacing.xs)
            }
            .scrollBounceBehavior(.basedOnSize)
            .rickScrollEdges()
            .task(id: ScrollRequest(target: scrollTarget, loaded: model.loaded, open: inbox.opened)) {
                guard let target = scrollTarget, model.loaded, inbox.opened == nil else { return }
                // The row's own expansion and the tab swap that brought this view in settle first, so the row is where it will stay.
                try? await Task.sleep(for: RickMotion.swapSettle(reduceMotion: reduceMotion))
                guard !Task.isCancelled else { return }
                withAnimation(RickMotion.animation(.snap, reduceMotion: reduceMotion)) { proxy.scrollTo(target, anchor: .top) }
                scrollTarget = nil
            }
        }
        .onChange(of: focus, initial: true) { _, id in
            guard let id else { return }
            if id.hasPrefix(Self.routineFocus) {
                let routine = String(id.dropFirst(Self.routineFocus.count))
                inbox.opened = nil
                query = ""
                if let found = model.routines.first(where: { $0.id == routine }), !found.isLive { showAllDone = true }
                expanded = routine
                scrollTarget = ActivityModel.Entry.routineID(routine)
            } else {
                inbox.opened = id
            }
            focus = nil
        }
        .onChange(of: inbox.opened, initial: true) { _, id in
            if let id { Task { await model.markRead(task: id) } }
        }
        .task(id: hidden) {
            guard !hidden else { return }
            await ChangeFeed.follow([.rickTasksChanged]) { await inbox.refresh() }
        }
        .heldConfirmationDialog("Remove “\(removing?.name ?? "")”?", item: $removing) { routine in
            Button("Remove", role: .destructive) { Task { await model.remove(routine) } }
        } message: { routine in routine.file == nil ? Text("Its run history goes with it.") : Text("Its run history goes with it. The file moves to the .trash folder next to it.") }
    }

    @ViewBuilder private var content: some View {
        let activity = keep.model(inbox: inbox, routines: model, query: query, doneLimit: showAllDone ? nil : Self.doneShown)
        ListSearchField(title: "Filter", prompt: "Filter tasks and routines", text: $query)
        RoutineNotices(model: model)
        if !model.loaded {
            RickLoading(slow: String(localized: "Your tasks and routines are taking a while to load.")) { Task { await model.load() } }
        } else if activity.isEmpty {
            if query.isEmpty {
                RickEmptyState(symbol: "clock.arrow.2.circlepath", title: "Nothing going on", message: "Ask Rick to start a task and carry on, or type /routine in the composer. Remind me at 5 to call mom works too.")
                    .frame(minHeight: RickSize.emptyPane)
            } else {
                RickEmptyState(symbol: "magnifyingglass", title: "No matches")
            }
        }
        section("Needs you", activity.needsYou, activity)
        section("In flight", activity.inFlight, activity)
        section("Waiting", activity.waiting, activity)
        section("Scheduled", activity.scheduled, activity, loadMore: .upcoming)
        section("Recently done", activity.done, activity, loadMore: showAllDone ? .finished : nil)
        if activity.doneCount > Self.doneShown {
            Button(showAllDone ? "Show fewer" : "Show \(activity.doneCount - Self.doneShown) more") { showAllDone.toggle() }
                .buttonStyle(.rick(.ghost, size: .compact))
        }
        ViewThatFits(in: .horizontal) {
            HStack(spacing: RickSpacing.sm) { fileButtons }
            VStack(alignment: .leading, spacing: RickSpacing.sm) { fileButtons }
        }
        SettingsDisclosure("Add a reminder") {
            VStack(alignment: .leading, spacing: RickSpacing.sm) {
                ReminderFormFields(form: $form)
                HStack {
                    Spacer(minLength: 0)
                    Button("Add") { Task { if await model.add(form.draft()) { form = ReminderForm() } } }.buttonStyle(.rick(.primary)).disabled(!form.canSave)
                }
            }.rickCard(padding: RickSpacing.sm, radius: RickRadius.inset)
        }
        Text("A routine is a file in ~/.rick/routines. Edit it in any editor, or ask Rick to change it. A file you add yourself stays off until you switch it on.").settingsFootnote()
        Text("Routines run with nobody watching, so anything that needs your approval waits for your answer on this Mac or your iPhone, and is skipped if none comes.").settingsFootnote()
    }

    @ViewBuilder private var fileButtons: some View {
        Button("New routine file", systemImage: "doc.badge.plus", action: newRoutineFile).buttonStyle(.rick(.secondary, size: .compact))
        Button("Open routines folder", systemImage: "folder", action: openRoutinesFolder).buttonStyle(.rick(.ghost, size: .compact))
    }

    /// Writes a starter file, which starts switched off, then opens its row and shows it in Finder.
    private func newRoutineFile() {
        Task {
            do {
                let files = core.routineFiles
                let plan = try await files.plan(RoutineFile.starter(name: String(localized: "New routine", comment: "The name of a routine file made from the New routine file button")).render(), replacing: nil)
                let made = try await files.write(plan, recordingApproval: false)
                await model.setEnabled(id: made.id, false)
                expanded = made.id
                scrollTarget = ActivityModel.Entry.routineID(made.id)
                if let url = await files.url(of: made.id) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            } catch let failure as RoutineFileFailure { model.error = failure.message } catch { model.error = error.localizedDescription }
        }
    }

    private func openRoutinesFolder() {
        let folder = core.home.routines
        NSWorkspace.shared.open(FileManager.default.fileExists(atPath: folder.path) ? folder : core.home.root)
    }

    /// A page of each part of the routines is fifty rows, and the next loads as the last one appears. A row being edited keeps its draft in `edits`, so a row that scrolls away and back is unharmed.
    @ViewBuilder private func section(_ title: LocalizedStringKey, _ entries: [ActivityModel.Entry], _ activity: ActivityModel, loadMore scope: RoutineStore.Scope? = nil) -> some View {
        if !entries.isEmpty {
            LazyVStack(alignment: .leading, spacing: RickSpacing.sm) {
                RickSectionHeader(title: title)
                ForEach(entries) { entry in
                    row(entry, activity)
                        .onAppear { if let scope, entry.id == entries.last?.id { model.loadMore(scope) } }
                }
            }
        }
    }

    @ViewBuilder private func row(_ entry: ActivityModel.Entry, _ activity: ActivityModel) -> some View {
        switch entry {
        case .task(let record):
            InboxRow(inbox: inbox, record: record, canResumeInChat: canResumeTask, onResumeInChat: onResumeTask, routineName: activity.routineNames[record.id], onOpenChat: openChat)
        case .routine(let routine):
            RoutineRow(routine: routine, model: model, expanded: expanded == routine.id, onToggle: { expanded = expanded == routine.id ? nil : routine.id },
                       onOpenTask: { inbox.opened = $0 }, onOpenChat: openChat, onRemove: { removing = routine }, home: core.home,
                       showsLastRun: !(routine.lastRun?.taskID.map(activity.shownTasks.contains) ?? false), offline: core.modelOffline,
                       edit: Binding(get: { edits[routine.id] }, set: { edits[routine.id] = $0 }))
        }
    }

    private func openChat(_ id: String) { Task { await DeepLink.chat(id).show() } }
}
