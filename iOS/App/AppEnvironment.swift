import Foundation
import GRDB
import os
import Security
import RChat
import RCore
import RHome
import RLink
import RBrowser
import RModels
import RPhone
import RStore
import RSync
import RToolsCore
import RTurn
import SwiftUI
import UIKit

/// The object graph, built once off the main actor and shared by the scene and the push delegate, so a push that launches the app in the background gets the same graph the UI would.
actor AppEnvironment {
    static let shared = AppEnvironment()

    /// Everything the scene and the delegate reach after the build.
    struct Graph: Sendable {
        let services: AppServices
        let database: RickDatabase
        let sync: any Syncing
        let attachments: AttachmentStore
        /// Nil with `-RickSync off`, when no CloudKit object may exist.
        let blobs: BlobTransfer?
        let bridges: SyncBridges?
        let presence: PresencePublisher?
        let alerts: NoticeAlertSubscriber?
        /// Keeps system search in step with chats and memories.
        let spotlight: SpotlightSync
        /// Learns from this iPhone's own chats while no Mac does (`learnIfMacIsAway`).
        let learner: MemoryLearner
        let settings: ConfigFile<RickSettings>
        let tasks: TaskStore
    }

    /// How long a Mac may go without catching up on memory before the iPhone learns from its own chats.
    private static let macLearnerGrace: TimeInterval = 86_400

    private var task: Task<Graph, any Error>?
    private var graph: Graph?
    private var deferredStarted = false

    func services() async throws -> AppServices { try await resolve().services }

    func resolve() async throws -> Graph {
        let made = task ?? Task.detached(priority: .userInitiated) { try await Self.build() }
        task = made
        let built: Graph
        do { built = try await made.value } catch {
            // A failed build is not kept, so Retry builds again.
            task = nil
            throw error
        }
        graph = built
        return built
    }

    /// The Keychain outlives the app, so a reinstall keeps the identity its Mac already lists.
    private static func keptDeviceID(in database: RickDatabase) async throws -> String {
        let keychain = Keychain(service: "com.katipally.rick.device"), account = "sync-device"
        let kept: String?
        do { kept = try keychain.read(account) } catch {
            // An unreadable item may still hold the id, so this launch uses the database's and saves nothing; a later launch can adopt the kept one.
            RickLog.error("The kept device id could not be read: \(RickLog.kind(error), privacy: .public)")
            return try await database.syncDeviceID()
        }
        if let kept, UUID(uuidString: kept) != nil { return try await database.adoptSyncDeviceID(kept) }
        let own = try await database.syncDeviceID()
        // This device only, so a backup restored onto another phone does not clone the id.
        try? keychain.save(own, for: account, accessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly)
        return own
    }

    /// Writes this iPhone's presence and sends it now, so a Mac that is looking sees it.
    func republishPresence() async {
        guard let presence = graph?.presence else { return }
        _ = await presence.republish()
    }

    /// Runs once, after sync has started and the first rows are on screen.
    fileprivate func startDeferred() async {
        guard let graph, !deferredStarted else { return }
        deferredStarted = true
        await MainActor.run { graph.presence?.start() }
        await graph.bridges?.start()
        await graph.alerts?.ensure()
        await WorkPruning.run(database: graph.database, sync: graph.sync)
        await graph.blobs?.drain()
        Task(priority: .utility) { await graph.spotlight.start() }
        await learnIfMacIsAway(graph)
        expireStale(graph)
    }

    /// Ends tasks left waiting on an answer for days, as the Mac's upkeep does. Runs at launch and on each return to the foreground, since nothing here repeats on a timer.
    private func expireStale(_ graph: Graph) {
        Task(priority: .utility) {
            do { try await graph.tasks.expireStale() } catch { RickLog.error("Could not expire stuck tasks: \(error.localizedDescription)") }
        }
    }

    /// The Mac learns from every chat, the iPhone's included, once they sync. The iPhone reads its own chats only when no Mac is known or none has caught up for `macLearnerGrace`,
    /// so a phone used away from its Mac still learns, and the two do not read the same messages. One indexed read of the presence rows.
    private func learnIfMacIsAway(_ graph: Graph) async {
        guard await graph.settings.value.learnAutomatically else { return }
        let macs = try? await graph.database.reader.read { db -> (count: Int, learned: Date?)? in
            try Row.fetchOne(db, sql: "SELECT COUNT(*) AS count, MAX(learned_through) AS learned FROM presence WHERE platform = 'mac'").map { ($0["count"], $0["learned"]) }
        }
        let count = macs?.count ?? 0, learned = macs?.learned
        guard count == 0 || learned.map({ Date().timeIntervalSince($0) > Self.macLearnerGrace }) ?? true else { return }
        Task(priority: .utility) { await graph.learner.runIfDue(now: .now) }
    }

    /// `background_model`, or the chat model when it is empty, through the same router a turn uses. Held to the network and the monthly cap; what it costs is spent as background.
    private static func learnerModel(settings: ConfigFile<RickSettings>, spend: SpendLedger, prices: URL) async throws(SideJobRefusal) -> LearnerModel {
        let limits = await settings.value
        let setting = limits.backgroundModel.isEmpty ? limits.model ?? "" : limits.backgroundModel
        guard let selection = SelectedModel(setting: setting) else { throw .noModel }
        let consent = ConsentLedger()
        consent.replace(with: limits.cloudConsent)
        let apple = selection == .apple ? LocalBackend.apple : nil
        let local = DeferredBackend(contextSize: apple?.contextSize ?? 0) { apple ?? LocalBackend.apple }
        guard let backend = await ModelRouter(selection: selection, consent: consent, baseURLs: limits.cloudBaseURLs).sideBackend(local: local) else { throw .noModel }
        guard !backend.metered || ModelRouter.isOnline else { throw .offline }
        guard spend.allows(.background, cap: limits.spendMonthlyCap) else { throw .budgetSpent }
        return .on(backend, priced: setting, ledger: spend, prices: prices)
    }

    /// Everything here pauses on `.background` and resumes on `.active`; nothing repeats on a timer.
    /// `shown` names the attachments on screen, which the cache must not evict when the app goes to the background.
    func scenePhaseChanged(_ phase: ScenePhase, keeping shown: Set<String>) async {
        switch phase {
        case .active:
            BackgroundWork.cancel()
            await TaskActivityCenter.endSuggestions()
        case .background:
            BackgroundWork.schedule()
            await TaskActivityCenter.sceneChanged()
        default: await TaskActivityCenter.sceneChanged()
        }
        guard let graph else { return }
        switch phase {
        case .active:
            guard deferredStarted else { return }
            await MainActor.run { graph.presence?.start(); graph.presence?.changed() }
            await graph.bridges?.activate()
            await graph.alerts?.ensure()
            await learnIfMacIsAway(graph)
            expireStale(graph)
        case .background:
            let assertion = await MainActor.run { UIApplication.shared.beginBackgroundTask(withName: "com.katipally.rick.save") }
            defer { Task { @MainActor in UIApplication.shared.endBackgroundTask(assertion) } }
            await MainActor.run { graph.presence?.stop() }
            await graph.sync.saveState()
            try? await graph.database.writer.writeWithoutTransaction { try $0.execute(sql: "PRAGMA wal_checkpoint(PASSIVE)") }
            await graph.blobs?.evictIfNeeded(keeping: shown)
        default: break
        }
    }

    private static var syncDisabled: Bool {
        !CloudKitEntitlement.isGranted || ProcessInfo.processInfo.environment["RICK_SYNC"] == "off" || UserDefaults.standard.string(forKey: "RickSync") == "off"
    }

    private static func build() async throws -> Graph {
        let home = RickHome.resolved()
        try home.prepare()
        let database = try await RickDatabase.open(directory: home.data)

        let tasks = TaskStore(database: database)
        let audit = AuditStore(database: database)
        let (settings, approvals, approver) = await MainActor.run {
            let settings = ConfigFile(url: home.settings, fallback: RickSettings(), decode: RickSettings.decode, encode: { try $0.encoded() })
            settings.start()
            let approvals = PhoneApprovalQueue()
            return (settings, approvals, Approver(settings: settings, presenter: approvals, audit: audit, tasks: tasks))
        }
        let agenda = AgendaStore(writer: database.writer)
        let memory = MemoryStore(directory: home.memory)
        let lessons = MemoryStore(directory: home.memory.appendingPathComponent(Lessons.folderName, isDirectory: true))
        let usage = TokenLedger(url: home.usage)
        let attachments = AttachmentStore(directory: home.attachments)
        let sessions = SessionManager(database: database, attachments: attachments)

        let deviceID = try await Self.keptDeviceID(in: database)
        let (deviceName, deviceModel) = await MainActor.run { (UIDevice.current.name, UIDevice.current.model) }
        let device = MacDeviceInfo(id: deviceID, name: deviceName, model: deviceModel, appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")

        let base: any Syncing
        let blobs: BlobTransfer?
        let bridges: SyncBridges?
        let alerts: NoticeAlertSubscriber?
        if syncDisabled {
            base = UnavailableSync(reason: .disabled)
            blobs = nil
            bridges = nil
            alerts = nil
        } else {
            let cookieBackup = WebKitOptions.cookieBackup(in: home)
            let codecs = SyncCodecs.all(database: database, home: home, settings: settings, memory: memory, lessons: lessons,
                                        onScheduleChanged: { NotificationCenter.default.announceScheduleChange() },
                                        cookies: CookieHooks(install: { await BrowserDataModel.installCookies($0, backup: cookieBackup) }, remove: { await BrowserDataModel.removeCookies($0, backup: cookieBackup) }))
                + WorkCodecs.all(database: database, device: deviceID, settings: nil)
            let coordinator = SyncCoordinator(database: database, home: home, codecs: codecs, account: LiveSyncAccount())
            for sink in SyncCodecs.sinks(of: codecs) { await coordinator.addSink(sink) }
            await coordinator.addSink(SessionSink(sessions: sessions, database: database))
            let transfer = BlobTransfer(database: database, directory: home.attachments, limit: .phone)
            base = coordinator
            blobs = transfer
            bridges = SyncBridges(database: database, home: home, settings: settings, memory: memory, lessons: lessons)
            alerts = NoticeAlertSubscriber(database: database)
        }

        let work = MacWorkClient(sync: base, database: database, deviceID: deviceID)
        let leases = LeaseService(sync: base, database: database, deviceID: deviceID, deviceName: deviceName)
        let fetcher = PhoneFetcher()
        let browser = await MainActor.run {
            var options = WebKitOptions()
            options.cookieBackup = WebKitOptions.cookieBackup(in: home)
            options.desktopMode = UIDevice.current.userInterfaceIdiom == .pad
            return PhoneBrowser(options: options)
        }
        let tools = PhoneTools.Services(
            memory: memory, chats: sessions, scheduler: PhoneScheduler(agenda: agenda), events: EventKitStore.shared, fetcher: fetcher,
            search: WebSearch(online: { ModelRouter.isOnline }),
            searchPath: { [settings] in
                let model = await settings.value.model.flatMap(SelectedModel.init(setting:))
                return ModelRouter(selection: model, consent: ConsentLedger()).searchPath(key: TavilySearch.stored(fetcher: fetcher))
            },
            undo: UndoJournal(directory: home.undo), work: work, browser: browser, browserData: BrowserDataStore(database: database),
            context: PhoneContext(location: LiveLocationReader(), contacts: LiveContactsReader(), health: LiveHealthReader()))
        let spend = SpendLedger(url: home.spend)
        let kit = PhoneTurnKit(database: database, home: home, settings: settings, tasks: tasks, approver: approver, services: tools, usage: usage, spend: spend)
        let runner = TurnRunner(store: tasks, waits: nil, sessions: sessions, spend: spend, prices: home.prices) { job in try await kit.prepare(job) }
        // Saves on its own and offers nothing: the iPhone has no place for an offer, and the Mac offers what the phone said once the chats sync.
        let learner = MemoryLearner(store: memory, lessons: lessons, messages: { mark in try await database.userMessages(after: mark, limit: MemoryOps.windowMessages, sources: ["phone"]) },
                                    ask: { () async throws(SideJobRefusal) -> LearnerModel in try await Self.learnerModel(settings: settings, spend: spend, prices: home.prices) },
                                    askOnDevice: { LearnerModel.onDevice }, policy: { LearnerPolicy(saves: true, offers: false) }, report: { _ in })
        await sessions.whenRemotelyChanged { segments in segments.forEach(runner.forgetIfIdle) }
        let (turns, presence) = await MainActor.run {
            let presence = blobs == nil ? nil : PresencePublisher(sync: base, database: database, device: device, platform: "ios",
                                                                 power: { PresenceInputs(lowPower: ProcessInfo.processInfo.isLowPowerModeEnabled) })
            return (PhoneTurnService(runner: runner, kit: kit, leases: leases, sessions: sessions), presence)
        }

        let link = await MainActor.run { () -> LinkClient? in syncDisabled ? nil : LinkClient(deviceID: deviceID, deviceName: deviceName, containerID: SyncZone.containerID) }
        let observed: any Syncing = blobs.map { IdleDrainingSync(base: base, blobs: $0) } ?? base
        await MainActor.run { turns.onFinished = { [sessions] segment, result in await ReplyAlerts.finished(segment, result, sessions: sessions) } }
        let services = AppServices(
            sessions: sessions, turns: turns, approvals: approvals, work: work, sync: observed, agenda: agenda, memory: memory, lessons: lessons, learner: learner,
            settings: settings, keysSynced: Keychain.syncsKeys && Keychain.sharedGroup != nil, link: link, browser: browser,
            afterSyncStart: { await AppEnvironment.shared.startDeferred() }, forgetIdle: runner.forgetIfIdle)
        return Graph(services: services, database: database, sync: base, attachments: attachments, blobs: blobs, bridges: bridges, presence: presence, alerts: alerts,
                     spotlight: SpotlightSync(sessions: sessions, memory: memory), learner: learner, settings: settings, tasks: tasks)
    }
}

/// The two iOS-only launch intervals (K1), from the app's first line to the shell appearing and to the first page of rows being published.
@MainActor
enum LaunchSignpost {
    private static let signposter = OSSignposter(subsystem: RickLog.subsystem, category: "perf")
    private static var frame: OSSignpostIntervalState?
    private static var rows: OSSignpostIntervalState?

    static func begin() {
        frame = signposter.beginInterval("ios.firstFrame")
        rows = signposter.beginInterval("ios.firstRows")
    }

    static func endFrame() {
        guard let state = frame else { return }
        signposter.endInterval("ios.firstFrame", state)
        frame = nil
    }

    static func endRows() {
        guard let state = rows else { return }
        signposter.endInterval("ios.firstRows", state)
        rows = nil
    }
}

/// `Syncing.status` has one consumer (`SyncModel`), so the attachment drain rides on it: each idle status starts a drain, which ignores a second call while one runs.
private struct IdleDrainingSync: Syncing {
    let base: any Syncing
    let blobs: BlobTransfer

    var status: AsyncStream<SyncStatus> {
        AsyncStream(bufferingPolicy: .bufferingNewest(1)) { output in
            let pump = Task {
                for await next in base.status {
                    output.yield(next)
                    if case .idle = next { Task(priority: .utility) { await blobs.drain() } }
                }
                output.finish()
            }
            output.onTermination = { _ in pump.cancel() }
        }
    }

    func start() async { await base.start() }
    func stop() async { await base.stop() }
    func fetchNow(_ reason: SyncFetchReason) async { await base.fetchNow(reason) }
    func enqueue(_ keys: [SyncKey]) async { await base.enqueue(keys) }
    func flush(_ keys: [SyncKey]) async -> [SyncKey: SyncSendResult] { await base.flush(keys) }
    func addSink(_ sink: any SyncChangeSink) async { await base.addSink(sink) }
    func eraseRemote() async throws { try await base.eraseRemote() }
    func setLink(send: (@Sendable (Data) async -> Bool)?) async { await base.setLink(send: send) }
    func receiveLinked(_ payload: Data) async { await base.receiveLinked(payload) }
    func saveState() async { await base.saveState() }
}
