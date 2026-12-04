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
    let goals: GoalStore
    let memory: MemoryStore
    let lessons: MemoryStore?
    let settings: ConfigFile<RickSettings>
    let usage: TokenLedger
    /// Whether provider keys travel through iCloud Keychain.
    let keysSynced: Bool
    /// The phone's direct link to a Mac; nil with `-RickSync off`, when no CloudKit object may exist.
    let link: LinkClient?
    /// The browser `browse` drives on the phone and the browser sheet shows.
    let browser: PhoneBrowser
    /// Runs once after sync has started, for what must wait for it (the file scan, the notice subscription).
    let afterSyncStart: @Sendable () async -> Void
    /// Drops what the turn runner holds in memory for a chat that is not running a turn. Nil leaves the runner's memory to its own limits.
    var forgetIdle: (@Sendable (String) -> Void)?
}

/// The root of the screens' state: one model per concern, so a streaming token never invalidates the sidebar, the routines or settings.
/// Creating it does no IO. `bootstrap()` builds the services off the main actor, shows the first 60 rows and defers everything else until after the first frame.
@MainActor @Observable
final class AppModel {
    enum Route: Hashable { case settings }
    /// The two panels the page card slides aside to show on a narrow screen.
    enum Side: Hashable { case chats, rick }
    /// The pages Rick's panel pushes inside itself.
    enum PanelPage: Hashable { case routines, goals, goal(String), memory, lessons, settings }
    /// What Memory does the moment it opens, set by a context menu and cleared by the page.
    enum MemoryIntent { case search, add }
    /// Where Settings scrolls to when it opens, set by a context menu and cleared by the page.
    enum SettingsSection: Hashable { case model, appearance, devices }
    enum Sheet: Identifiable, Hashable {
        case yourMac, macWork(TaskID), approval(String), routine(String), firstRun, rickPanel, browser, voice
        var id: String { String(describing: self) }
    }

    /// The routine a `rick://routine/ID` link names. The Routines page scrolls to it, opens it and clears this.
    var routineFocus: String?

    let thread = ThreadModel()
    let work = WorkModel()
    let chats = ChatsModel()
    let routines = RoutinesModel()
    let goals = GoalsModel()
    let memory = MemoryModel()
    let settings = SettingsModel()
    let sync = SyncModel()
    let viewer = ViewerModel()

    var route: [Route] = []
    var sheet: Sheet?
    /// Rick's browser, set once the services are built. `isOpen` drives a "Rick is browsing" chip, and `showBrowser()` opens the watch sheet.
    private(set) var browser: PhoneBrowser?
    /// The sidebar column on a wide screen. A narrow one uses `openSide`.
    var showsSidebar = false
    var openSide: Side?
    var panelPath: [PanelPage] = []
    var memoryIntent: MemoryIntent?
    var settingsSection: SettingsSection?
    /// Counts requests to open the camera, which the composer answers. A counter and not a flag, so a second request while the first is still open is noticed.
    private(set) var cameraRequests = 0
    /// Counts requests to open the photo picker, answered like `cameraRequests`.
    private(set) var photoRequests = 0
    /// Counts requests to put the cursor in the composer, answered like `cameraRequests`.
    private(set) var composerRequests = 0
    /// Counts menu choices, so one selection haptic covers every context menu.
    private(set) var picks = 0
    /// Set by a request to search chats; the chat list takes the focus and clears it.
    var focusesChatSearch = false

    @ObservationIgnored private let makeServices: @Sendable () async throws -> AppServices
    @ObservationIgnored private var services: AppServices?
    @ObservationIgnored private var deferred: Task<Void, Never>?
    @ObservationIgnored private var watchers: [Task<Void, Never>] = []
    @ObservationIgnored private var opening: Task<Void, Never>?
    @ObservationIgnored private var awaiting: NoticeTarget?
    @ObservationIgnored private var pendingView: (target: ViewTarget, task: TaskID?)?
    @ObservationIgnored private var focusesComposerAfterSheet = false
    /// A link that arrived before the services were built waits here for `bootstrap`.
    @ObservationIgnored private var pendingLink: DeepLink?
    @ObservationIgnored private var repliesWatch: DefaultsKeyWatch?
    @ObservationIgnored private var repliesShown = true

    /// How long after the first rows the sync and the other models start. Nothing here runs before the first frame.
    private static let deferral = Duration.seconds(1)
    private static let awaitLimit = Duration.seconds(20)

    @ObservationIgnored private var booting: Task<Void, Never>?

    init(services: @escaping @Sendable () async throws -> AppServices) { makeServices = services }

    /// Builds the services once, however many callers ask while it runs.
    func bootstrap() async {
        let run = booting ?? Task { await build() }
        booting = run
        await run.value
        if services == nil { booting = nil }
    }

    private func build() async {
        guard services == nil else { return }
        let built: AppServices
        do {
            let make = makeServices
            built = try await Task.detached(priority: .userInitiated) { try await make() }.value
        } catch {
            thread.fail(error.localizedDescription)
            return
        }
        services = built
        thread.attach(sessions: built.sessions, turns: built.turns)
        work.attach(client: built.work, queue: built.approvals)
        chats.attach(built.sessions)
        routines.attach(built.routines)
        goals.attach(built.goals)
        memory.attach(memory: built.memory, lessons: built.lessons)
        settings.attach(settings: built.settings, usage: built.usage, keysSynced: built.keysSynced)
        sync.attach(built.sync, link: built.link)
        viewer.attach(link: built.link)
        Task { [self] in
            for await (watching, busy) in Observations({ (self.viewer.isOpen, self.work.hasLiveMacWork) }) { sync.directLink(watching: watching, busy: busy) }
        }
        browser = built.browser
        built.browser.onNeedsYou { [weak self] in self?.showBrowser() }
        work.onChange = { [routines, thread, weak self] snapshot in
            routines.apply(snapshot)
            self?.sync.preferMac(from: snapshot.macs)
            thread.applyWork(snapshot)
            self?.openAwaitedApproval(in: snapshot)
        }
        await thread.showMain()
        startDeferred(built)
        if let link = pendingLink {
            pendingLink = nil
            open(link)
        }
    }

    /// What a context menu's action runs through, so its choice is felt.
    func choose(_ action: () -> Void) {
        picks += 1
        action()
    }

    /// The chat list: a narrow screen slides the card aside, a wide one shows the column.
    func showChats(compact: Bool) {
        if compact { openSide = .chats } else { showsSidebar = true }
    }

    /// Rick's panel: a narrow screen slides the card aside, a wide one raises a sheet. A page opens at once when one is named.
    func showPanel(compact: Bool, page: PanelPage? = nil) {
        panelPath = page.map { [$0] } ?? []
        if compact { openSide = .rick } else { sheet = .rickPanel }
    }

    /// Raises the sheet that shows the page Rick is browsing, where the person can take over.
    func showBrowser() { present(.browser) }

    func searchChats(compact: Bool) {
        focusesChatSearch = true
        showChats(compact: compact)
    }

    /// Raises a sheet over whatever side is open, closing the side as it comes.
    func present(_ next: Sheet) {
        openSide = nil
        sheet = next
    }

    /// Deletes a chat for good, then shows the main chat if it was the open one.
    func deleteChat(_ id: String) async {
        guard let sessions = services?.sessions else { return }
        do { try await sessions.deleteSegment(id) } catch { RickLog.error("Could not delete a chat: \(error.localizedDescription)") }
        if thread.segmentID == id { await thread.showMain() }
        await chats.refresh()
    }

    /// Closes the open sheet and puts the cursor in the composer once the sheet is gone, since a field under a sheet cannot take the keyboard.
    func closeSheetToType() {
        focusesComposerAfterSheet = true
        sheet = nil
    }

    /// Opens the viewer. A side in the way closes first, and so does a sheet, and the viewer opens once the sheet is gone, since a screen cannot cover one that is still leaving.
    func watch(_ target: ViewTarget, task: TaskID? = nil) {
        openSide = nil
        guard sheet != nil else { return viewer.open(target, task: task) }
        pendingView = (target, task)
        sheet = nil
    }

    func sheetDismissed() {
        if focusesComposerAfterSheet {
            focusesComposerAfterSheet = false
            composerRequests += 1
        }
        guard let pending = pendingView else { return }
        pendingView = nil
        viewer.open(pending.target, task: pending.task)
    }

    /// Whether the open thread already shows what an alert is about, so a banner would repeat it.
    var showsThread: Bool { route.isEmpty && sheet == nil && openSide == nil }

    /// A `rick://` link, a Home Screen quick action or a tapped search result. A link only shows something; one that names nothing Rick knows leaves the home screen as it is.
    func open(_ link: DeepLink) {
        guard services != nil else { pendingLink = link; return }
        openSide = nil
        switch link {
        case .open: sheet = nil; panelPath = []
        case .newChat:
            sheet = nil
            Task {
                guard let id = await chats.newSideChat() else { return }
                await thread.show(segment: id)
                composerRequests += 1
            }
        case .voice: present(.voice)
        case .camera:
            sheet = nil
            cameraRequests += 1
        case .photos:
            sheet = nil
            photoRequests += 1
        case .chat(let id):
            sheet = nil
            Task { [self] in
                if await services?.sessions.segment(id) != nil { await thread.show(segment: id) } else { await thread.showMain() }
            }
        case .task(let id): open(NoticeTarget.task(id))
        case .approval(let task): open(NoticeTarget.newestApproval(task: task))
        case .memory: showPanel(compact: false, page: .memory)
        case .routines:
            routineFocus = nil
            showPanel(compact: false, page: .routines)
        case .routine(let id):
            routineFocus = id
            showPanel(compact: false, page: .routines)
        case .goals: showPanel(compact: false, page: .goals)
        case .settings(let section):
            settingsSection = switch section {
            case .model?: .model
            case .appearance?: .appearance
            case .devices?: .devices
            case nil: nil
            }
            showPanel(compact: false, page: .settings)
        }
    }

    /// A tapped alert. A task opens at once (its sheet fills in as the task syncs). The request may not have arrived yet on a cold launch, so it waits for the snapshot that holds it and gives up after `awaitLimit`.
    func open(_ target: NoticeTarget) {
        switch target {
        case .task(let id): sheet = .macWork(id)
        case .thread(let id): open(DeepLink.chat(id))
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
        Task { [weak self] in await sessions.whenRemotelyChanged { _ in Task { @MainActor in await self?.thread.followNewestMain() } } }
        repliesShown = NoticeAlerts.repliesOn
        repliesWatch = DefaultsKeyWatch(key: NoticeAlerts.repliesKey) { [weak self] in
            guard let self, NoticeAlerts.repliesOn != repliesShown else { return }
            repliesShown = NoticeAlerts.repliesOn
            Task { if let graph = try? await AppEnvironment.shared.resolve() { await graph.alerts?.ensure() } }
        }
        watchers = [
            Task { [self] in for await _ in NotificationCenter.default.notifications(named: .rickScheduleChanged) { routines.scheduleChanged() } },
            Task { [self] in await goals.follow() },
            Task { [self] in
                for await _ in NotificationCenter.default.notifications(named: UIApplication.didReceiveMemoryWarningNotification) {
                    thread.trimForMemory()
                    memory.trim()
                    if let forget = services?.forgetIdle {
                        for chat in [chats.main].compactMap({ $0 }) + chats.pinned + chats.sideChats + chats.archived where chat.id != thread.segmentID { forget(chat.id) }
                    }
                }
            },
        ]
    }

    private func sessionChanged(_ id: String) {
        thread.changed(segment: id)
        chats.changed()
    }

    /// Foreground resumes the thread and the Mac observation and fetches (at most every 3 s). Background stops the Mac observation and its polling, gives a running turn the system's grace and saves the draft.
    func scenePhaseChanged(_ phase: ScenePhase) {
        browser?.appIsActive(phase != .background)
        guard let turns = services?.turns else { return }
        switch phase {
        case .active:
            turns.sceneDidForeground()
            thread.resume()
            work.resume()
            viewer.resume()
            sync.foregrounded(true)
            Task { [sync] in await sync.fetch(.activate) }
            Task { [settings] in await settings.refresh() }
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

extension AppModel {
    /// The one model, which the scene shows and an intent the system starts without a scene uses.
    static let shared = made()

    private static func made() -> AppModel { AppModel { try await AppEnvironment.shared.services() } }
}

/// Calls `changed` on the main actor when one defaults key is written, by key-value observing that key: the rest of the app's defaults writes (drafts, counters) wake nothing.
private final class DefaultsKeyWatch: NSObject {
    private let key: String
    private let changed: @MainActor () -> Void

    init(key: String, changed: @escaping @MainActor () -> Void) {
        self.key = key
        self.changed = changed
        super.init()
        UserDefaults.standard.addObserver(self, forKeyPath: key, options: [], context: nil)
    }

    deinit { UserDefaults.standard.removeObserver(self, forKeyPath: key) }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        let changed = changed
        Task { @MainActor in changed() }
    }
}
