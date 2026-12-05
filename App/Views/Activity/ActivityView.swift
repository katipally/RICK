import RChat
import RStore
import SwiftUI

/// What Activity lists: delegated tasks and agenda items in one pass, each task once. A follow-up whose task is already a Waiting row is not scheduled a second time.
/// O(T + A log A) for T tasks and A agenda items.
@MainActor
struct ActivityList {
    enum Entry: Identifiable {
        case task(TaskRecord)
        case agenda(AgendaItem)

        var id: String {
            switch self {
            case .task(let task): "task-" + task.id
            case .agenda(let item): "agenda-" + item.id
            }
        }

        fileprivate var date: Date {
            switch self {
            case .task(let task): task.updatedAt
            case .agenda(let item): item.completedAt ?? item.updatedAt
            }
        }
    }

    private(set) var needsYou: [Entry] = []
    private(set) var inFlight: [Entry] = []
    private(set) var watching: [AgendaItem] = []
    private(set) var waiting: [Entry] = []
    private(set) var scheduled: [Entry] = []
    /// Newest first, cut to the `doneLimit` the list was made with.
    private(set) var done: [Entry] = []
    private(set) var doneCount = 0
    /// The watch each run's task belongs to.
    private(set) var watchNames: [TaskID: String] = [:]

    var isEmpty: Bool { needsYou.isEmpty && inFlight.isEmpty && watching.isEmpty && waiting.isEmpty && scheduled.isEmpty && doneCount == 0 }

    init(inbox: DelegateInbox, agenda model: ActivityModel, query: String, doneLimit: Int?) {
        var names: [TaskID: String] = [:]
        for item in model.watching { if let id = item.taskID { names[id] = item.title } }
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
        func items(_ list: [AgendaItem]) -> [AgendaItem] {
            list.filter { !($0.kind == .followUp && $0.taskID.map(parkedIDs.contains) == true) && matches([$0.title, $0.note]) }
        }
        let finished = (tasks(.done).map(Entry.task) + items(model.ended).map(Entry.agenda)).sorted { $0.date > $1.date }
        needsYou = tasks(.needsYou).map(Entry.task) + items(model.due).map(Entry.agenda)
        inFlight = tasks(.running).map(Entry.task)
        watching = model.watching.filter { matches([$0.title, $0.note]) }
        waiting = parked.map(Entry.task)
        scheduled = items(model.scheduled).map(Entry.agenda)
        doneCount = finished.count
        done = doneLimit.map { Array(finished.prefix($0)) } ?? finished
        watchNames = names
    }
}

/// Holds the Activity list between redraws, so a redraw for a row's own state, a form being typed in or a dialog reuses it.
/// It is built again when the query or the done limit changes, or when anything it read in the inbox or the agenda changes.
@MainActor @Observable
final class ActivityKeep {
    /// Bumped when what the kept list read changes. The body reads it, which is what redraws the view after a reuse read nothing else.
    private var generation = 0
    @ObservationIgnored private var kept: (generation: Int, query: String, doneLimit: Int?, list: ActivityList)?

    func list(inbox: DelegateInbox, agenda: ActivityModel, query: String, doneLimit: Int?) -> ActivityList {
        if let kept, kept.generation == generation, kept.query == query, kept.doneLimit == doneLimit { return kept.list }
        let list = withObservationTracking { ActivityList(inbox: inbox, agenda: agenda, query: query, doneLimit: doneLimit) } onChange: { [weak self] in
            // Inbox and agenda change on the main actor; dropping the list at once keeps a body that runs before the bump from reusing it.
            MainActor.assumeIsolated { self?.kept = nil }
            Task { @MainActor in self?.generation += 1 }
        }
        kept = (generation, query, doneLimit, list)
        return list
    }
}

/// Activity > Activity: what needs you, what Rick is doing, what it watches, what waits, what is scheduled and what finished.
/// A task opens in place, and a notification or the task strip lands here with its task open.
struct ActivityView: View {
    private static let doneShown = 8
    let core: RickCore
    let model: ActivityModel
    /// A task something outside the panel asked to see; this opens it and clears this.
    @Binding var focus: String?
    let canResumeTask: Bool
    let onResumeTask: (TaskRecord) -> Void
    @State private var query = ""
    @State private var showAllDone = false
    @State private var expanded: String?
    @State private var edits: [String: ReminderEdit] = [:]
    @State private var removing: AgendaItem?
    @State private var keep = ActivityKeep()

    private var inbox: DelegateInbox { core.inbox }

    var body: some View {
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
        .onChange(of: focus, initial: true) { _, id in
            guard let id else { return }
            inbox.opened = id
            focus = nil
        }
        .heldConfirmationDialog("Remove “\(removing?.title ?? "")”?", item: $removing) { item in
            Button("Remove", role: .destructive) { Task { await model.remove(item) } }
        } message: { item in item.kind == .watch ? Text("Rick stops watching it. Its run history goes with it.") : Text("It will not come up again.") }
    }

    @ViewBuilder private var content: some View {
        let activity = keep.list(inbox: inbox, agenda: model, query: query, doneLimit: showAllDone ? nil : Self.doneShown)
        ListSearchField(title: "Filter", prompt: "Filter tasks, watches and reminders", text: $query)
        if !model.loaded {
            RickLoading(slow: String(localized: "Your tasks and reminders are taking a while to load.")) { Task { await model.load() } }
        } else if activity.isEmpty {
            if query.isEmpty {
                RickEmptyState(symbol: "clock.arrow.2.circlepath", title: "Nothing going on", message: "Ask Rick to start a task and carry on, or to tell you when a page changes. Remind me at 5 to call mom works too.")
                    .frame(minHeight: RickSize.emptyPane)
            } else {
                RickEmptyState(symbol: "magnifyingglass", title: "No matches")
            }
        }
        section("Needs you", activity.needsYou, activity)
        section("In flight", activity.inFlight, activity)
        if !activity.watching.isEmpty {
            LazyVStack(alignment: .leading, spacing: RickSpacing.sm) {
                RickSectionHeader(title: "Watching (\(activity.watching.count))")
                ForEach(activity.watching) { item in WatchRow(item: item, model: model, onOpenChat: openChat, onRemove: { removing = item }) }
                Text("Made by asking in chat, for example “tell me when this desk goes on sale”.").settingsFootnote()
            }
        }
        section("Waiting", activity.waiting, activity)
        section("Scheduled", activity.scheduled, activity)
        section("Recently done", activity.done, activity)
        if activity.doneCount > Self.doneShown {
            Button(showAllDone ? "Show fewer" : "Show \(activity.doneCount - Self.doneShown) more") { showAllDone.toggle() }
                .buttonStyle(.rick(.ghost, size: .compact))
        }
        Button("Add a reminder", systemImage: "bell.badge", action: addReminder).buttonStyle(.rick(.secondary, size: .compact))
        Text("Watches run while you are away, so they only read and draft, and anything that needs your approval is declined.").settingsFootnote()
    }

    /// A reminder is made by asking, so this opens the chat with the start of the request in the composer.
    private func addReminder() {
        Task {
            guard let services = try? await RickRuntime.shared.ready() else { return }
            services.manager.openChat()
            services.chat.startConversation(asking: String(localized: "Remind me ", comment: "The start of a request put in the composer by Add a reminder; the person finishes it"))
        }
    }

    /// A row being edited keeps its draft in `edits`, so a row that scrolls out of the lazy list and back is unharmed.
    @ViewBuilder private func section(_ title: LocalizedStringKey, _ entries: [ActivityList.Entry], _ activity: ActivityList) -> some View {
        if !entries.isEmpty {
            LazyVStack(alignment: .leading, spacing: RickSpacing.sm) {
                RickSectionHeader(title: title)
                ForEach(entries) { entry in row(entry, activity) }
            }
        }
    }

    @ViewBuilder private func row(_ entry: ActivityList.Entry, _ activity: ActivityList) -> some View {
        switch entry {
        case .task(let record):
            InboxRow(inbox: inbox, record: record, canResumeInChat: canResumeTask, onResumeInChat: onResumeTask, watchName: activity.watchNames[record.id], onOpenChat: openChat)
        case .agenda(let item):
            ScheduledRow(item: item, model: model, expanded: expanded == item.id, onToggle: { expanded = expanded == item.id ? nil : item.id },
                         onOpenTask: { inbox.opened = $0 }, onOpenChat: openChat, onRemove: { removing = item },
                         edit: Binding(get: { edits[item.id] }, set: { edits[item.id] = $0 }))
        }
    }

    private func openChat(_ id: String) { Task { await DeepLink.chat(id).show() } }
}
