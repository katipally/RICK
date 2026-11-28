import Foundation
import RChat
import RCore
import RHome
import RLink
import RPhone
import RStore
import RSync
import SwiftUI
import UIKit

/// Everything the models read, built once off the main actor by the app's wiring.
struct AppServices: Sendable {
    let sessions: SessionManager
    let turns: PhoneTurnService
    let approvals: PhoneApprovalQueue
    let work: any MacWorking
    let sync: any Syncing
    let routines: RoutineStore
    let memory: MemoryStore
    let lessons: MemoryStore?
    let settings: ConfigFile<RickSettings>
    let usage: TokenLedger
    /// Whether provider keys travel through iCloud Keychain.
    let keysSynced: Bool
    /// The phone's direct link to a Mac; nil with `-RickSync off`, when no CloudKit object may exist.
    let link: LinkClient?
    /// Runs once after sync has started, for what must wait for it (the file scan, the notice subscription).
    let afterSyncStart: @Sendable () async -> Void
}

/// The root of the screens' state: one model per concern, so a streaming token never invalidates the sidebar, the routines or settings.
/// Creating it does no IO. `bootstrap()` builds the services off the main actor, shows the first 60 rows and defers everything else until after the first frame.
@MainActor @Observable
final class AppModel {
    enum Route: Hashable { case routines, memory, settings }
    enum Sheet: Identifiable, Hashable {
        case yourMac, macWork(TaskID), approval(String), routine(String), firstRun
        var id: String { String(describing: self) }
    }

    let thread = ThreadModel()
    let work = WorkModel()
    let chats = ChatsModel()
    let routines = RoutinesModel()
    let memory = MemoryModel()
    let settings = SettingsModel()
    let sync = SyncModel()
    let viewer = ViewerModel()

    var route: [Route] = []
    var sheet: Sheet?
    var showsSidebar = false
    /// Why Rick could not open its data, in words the person can read. Nil once it opened.
    private(set) var launchError: String?

    @ObservationIgnored private let makeServices: @Sendable () async throws -> AppServices
    @ObservationIgnored private var services: AppServices?
    @ObservationIgnored private var deferred: Task<Void, Never>?
    @ObservationIgnored private var watchers: [Task<Void, Never>] = []
    @ObservationIgnored private var opening: Task<Void, Never>?
    @ObservationIgnored private var awaiting: NoticeTarget?
    @ObservationIgnored private var pendingView: (target: ViewTarget, task: TaskID?)?

    /// How long after the first rows the sync and the other models start. Nothing here runs before the first frame.
    private static let deferral = Duration.seconds(1)
    private static let awaitLimit = Duration.seconds(20)

    init(services: @escaping @Sendable () async throws -> AppServices) { makeServices = services }

    func bootstrap() async {
        guard services == nil else { return }
        let built: AppServices
        do {
            let make = makeServices
            built = try await Task.detached(priority: .userInitiated) { try await make() }.value
        } catch {
            launchError = error.localizedDescription
            thread.fail(error.localizedDescription)
            return
        }
        services = built
        thread.attach(sessions: built.sessions, turns: built.turns)
        work.attach(client: built.work, queue: built.approvals)
        chats.attach(built.sessions)
        routines.attach(built.routines)
        memory.attach(memory: built.memory, lessons: built.lessons)
        settings.attach(settings: built.settings, usage: built.usage, keysSynced: built.keysSynced)
        sync.attach(built.sync, link: built.link)
        viewer.attach(link: built.link)
        work.onChange = { [routines, thread, weak self] snapshot in
            routines.apply(snapshot)
            self?.sync.preferMac(from: snapshot.macs)
            thread.applyWork(snapshot)
            self?.openAwaitedApproval(in: snapshot)
        }
        await thread.showMain()
        startDeferred(built)
    }

    /// Opens the viewer. A sheet in the way closes first, and the viewer opens once it is gone, since a screen cannot cover one that is still leaving.
    func watch(_ target: ViewTarget, task: TaskID? = nil) {
        guard sheet != nil else { return viewer.open(target, task: task) }
        pendingView = (target, task)
        sheet = nil
    }

    func sheetDismissed() {
        guard let pending = pendingView else { return }
        pendingView = nil
        viewer.open(pending.target, task: pending.task)
    }

    /// Whether the open thread already shows what an alert is about, so a banner would repeat it.
    var showsThread: Bool { route.isEmpty && sheet == nil }

    /// A tapped alert. A task opens at once (its sheet fills in as the task syncs). The request may not have arrived yet on a cold launch, so it waits for the snapshot that holds it and gives up after `awaitLimit`.
    func open(_ target: NoticeTarget) {
        switch target {
        case .task(let id): sheet = .macWork(id)
        case .approval, .newestApproval:
            awaiting = target
            openAwaitedApproval(in: work.snapshot)
            guard awaiting != nil else { return }
            opening?.cancel()
            opening = Task { [weak self] in
                try? await Task.sleep(for: Self.awaitLimit)
                guard !Task.isCancelled else { return }
                self?.awaiting = nil
            }
        }
    }

    private func openAwaitedApproval(in snapshot: MacWorkSnapshot) {
        let found: ApprovalView?
        switch awaiting {
        case .approval(let id)?:
            found = snapshot.approvals.first { $0.id == id }
        case .newestApproval(let task)?:
            let pending = snapshot.approvals.filter { $0.state == .pending }
            found = pending.first(where: { task != nil && $0.taskID == task }) ?? pending.max(by: { $0.createdAt < $1.createdAt })
        default: return
        }
        guard let found else { return }
        awaiting = nil
        opening?.cancel()
        sheet = .approval(found.id)
    }

    /// In this order, one second after the first rows: the local models, then sync, then the fetch.
    private func startDeferred(_ built: AppServices) {
        deferred = Task(priority: .utility) { [self] in
            guard (try? await Task.sleep(for: Self.deferral)) != nil else { return }
            watch()
            work.start()
            settings.start()
            sync.start()
            await routines.refresh()
            await settings.refresh()
            await built.sync.start()
            sync.startLink()
            await sync.fetch(.launch)
            await built.afterSyncStart()
        }
    }

    /// Event streams that sleep until something happens: a message changed, a routine changed, the system is short of memory.
    private func watch() {
        guard let sessions = services?.sessions else { return }
        Task { [weak self] in await sessions.whenChanged { id in Task { @MainActor in self?.sessionChanged(id) } } }
        watchers = [
            Task { [self] in for await _ in NotificationCenter.default.notifications(named: .rickScheduleChanged) { routines.scheduleChanged() } },
            Task { [self] in
                for await _ in NotificationCenter.default.notifications(named: UIApplication.didReceiveMemoryWarningNotification) {
                    thread.trimForMemory()
                    memory.trim()
                }
            },
        ]
    }

    private func sessionChanged(_ id: String) {
        thread.changed(segment: id)
        chats.changed()
    }

    /// Foreground resumes the thread and the Mac observation and fetches (at most every 15 s). Background stops the Mac observation and its polling, gives a running turn the system's grace and saves the draft.
    func scenePhaseChanged(_ phase: ScenePhase) {
        guard let turns = services?.turns else { return }
        switch phase {
        case .active:
            turns.sceneDidForeground()
            thread.resume()
            work.resume()
            viewer.resume()
            sync.foregrounded(true)
            Task { [sync] in await sync.fetch(.activate) }
        case .background:
            turns.sceneDidBackground()
            thread.pause()
            work.suspend()
            viewer.suspend()
            sync.foregrounded(false)
        default: break
        }
    }
}
