import AppKit
import GRDB
import Observation
import os
import RBrowser
import RChat
import RCore
import REngine
import RHome
import RLink
import RMCP
import RModels
import RPhone
import RStore
import RSync
import ServiceManagement

/// Counts the batches sync applied, so the safety poll can tell when polling finds nothing.
private final class ChangeCount: SyncChangeSink {
    private let count = OSAllocatedUnfairLock(initialState: 0)
    var value: Int { count.withLock { $0 } }
    func synced(_ keys: Set<SyncKey>) async { count.withLock { $0 += 1 } }
}

/// Notes when an iPhone asked this Mac for something through iCloud: a task, an approval, a Mac setting or a Connections toggle.
private final class PhoneAsked: SyncChangeSink {
    private static let types: Set<SyncType> = [.macTask, .approvalDecision, .macPreference, .connectionsRequest]
    private let seen: @MainActor @Sendable () -> Void
    init(_ seen: @escaping @MainActor @Sendable () -> Void) { self.seen = seen }
    func synced(_ keys: Set<SyncKey>) async { if keys.contains(where: { Self.types.contains($0.type) }) { await seen() } }
}

/// This Mac, usable from the iPhone. It owns everything the link needs (iCloud sync, the work relay, approvals, presence, notices, thread leases) and builds all of it only while `phoneEnabled` is on.
/// Away detection, quiet hours and Focus are not repeated here: `away` comes from `AwayMonitor`, and the caller of `nudge` has already passed the quiet-hours and Focus checks.
@MainActor @Observable
final class PhoneService: SettingsApplying, PhoneTaskLookup {
    struct Phone: Identifiable, Sendable { let id: String, name: String, seen: Date }

    private struct Running {
        let sync: SyncCoordinator
        let bridges: SyncBridges
        let relay: MacWorkRelay
        let approvals: PhoneApprovals
        let publisher: PresencePublisher
        let connections: ConnectionsPublisher
        let notices: NoticeWriter
        let leases: LeaseService
        let blobs: BlobTransfer
        let link: LinkHost
        let viewer: PhoneViewer
        let control: PhoneControl
        let triggers: [(center: NotificationCenter, token: any NSObjectProtocol)]
        let status: Task<Void, Never>
        let safetyFetch: Task<Void, Never>
    }

    /// How iCloud sync stands, or nil while the iPhone link is off.
    private(set) var link: SyncStatus?
    private var syncUnavailable: Bool { if case .unavailable? = link { true } else { false } }

    /// An iPhone holds control of this Mac, for the pill.
    private(set) var driving = false

    /// An iPhone is on the direct link now, and when one last asked this Mac for something. Each keeps the Mac awake under Stay reachable.
    private(set) var phoneLinked = false
    private(set) var phoneSeen: Date?

    @ObservationIgnored private let core: RickCore
    @ObservationIgnored private let chat: ChatStore
    @ObservationIgnored let hub: KeeperHub
    @ObservationIgnored private let away: @MainActor () -> Bool
    @ObservationIgnored private var running: Running?
    @ObservationIgnored private var watching: Task<Void, Never>?
    @ObservationIgnored private var transition: Task<Void, Never>?
    @ObservationIgnored private var tracking = false
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var draining: Task<Void, Never>?
    /// macOS handed this app a push token. Until it has, iCloud cannot tell this Mac about changes, so it reads on a short timer instead.
    @ObservationIgnored private var pushConfirmed = false
    /// Seconds between safety polls while push is unconfirmed, by how many polls in a row found nothing new; any change received starts it over.
    private static let pollBackoff: [TimeInterval] = [20, 60, 120, 300]

    /// What macOS last said about the push token. It can answer at launch, before this service exists to hear it, so `bringUp` reads it.
    private static var pushResult: Bool?

    init(core: RickCore, chat: ChatStore, hub: KeeperHub, away: @escaping @MainActor () -> Bool) {
        self.core = core; self.chat = chat; self.hub = hub; self.away = away
        TaskControl.shared.observe { [weak self] in Task { @MainActor in self?.running?.control.refresh() } }
        chat.onReplySettled = { [weak self] thread, message, text, replies in self?.replied(in: thread, message: message, text: text, replies: replies) }
    }

    // MARK: lifecycle

    /// Watches the settings, and brings the link up when `phoneEnabled` is on. Call it after the engine is up, since the relay needs it to run tasks. Does nothing while the setting is off.
    func start() {
        guard watching == nil else { return }
        watching = Task { [weak self] in
            guard let edits = self?.core.settingsFile.changes() else { return }
            for await _ in edits { self?.reconcile() }
        }
        reconcile()
    }

    /// Ends everything, writes nothing more and leaves the settings alone. `start` begins again.
    func stop() async {
        watching?.cancel()
        watching = nil
        let previous = transition
        transition = Task { await previous?.value; await self.tearDown() }
        await transition?.value
        hub.stop()
    }

    private func reconcile() {
        let previous = transition
        transition = Task { await previous?.value; await self.apply() }
    }

    private func apply() async {
        guard watching != nil else { return }
        switch (core.settingsFile.value.phoneEnabled, running != nil) {
        case (true, false): await bringUp()
        case (false, true): await tearDown()
        case (true, true):
            running?.publisher.changed()
            await enforce(core.settingsFile.value.phone)
        case (false, false): break
        }
    }

    private func bringUp() async {
        guard let delegate = core.delegate, let memory = core.toolSystem.memory else { return RickLog.error("The iPhone link waited: Rick's task engine or memory is not ready.") }
        let migrated = await Task.detached(priority: .utility) {
            KeychainMigration.run([.init(service: "com.katipally.rick.provider-keys", accounts: CloudProvider.allCases.map(\.rawValue)),
                                   .init(service: "com.katipally.rick.search-keys", accounts: ["tavily"])], phoneEnabled: true)
        }.value
        RickLog.info("Keys copied to iCloud Keychain: \(migrated.copied, privacy: .public), already there: \(migrated.leftLocal.count - migrated.copied, privacy: .public)")
        pushConfirmed = Self.pushResult ?? pushConfirmed
        let device = Self.device, database = core.database, tasks = core.taskStore, away = away
        let cookieBackup = WebKitOptions.cookieBackup(in: core.home)
        let codecs = SyncCodecs.all(database: database, home: core.home, settings: core.settingsFile, memory: memory, lessons: core.lessons,
                                    onScheduleChanged: { NotificationCenter.default.announceScheduleChange() },
                                    cookies: CookieHooks(install: { await BrowserDataModel.installCookies($0, backup: cookieBackup) }, remove: { await BrowserDataModel.removeCookies($0, backup: cookieBackup) }))
            + WorkCodecs.all(database: database, device: device.id, settings: self)
        let sync = SyncCoordinator(database: database, home: core.home, codecs: codecs)
        for sink in SyncCodecs.sinks(of: codecs) { await sync.addSink(sink) }
        await sync.addSink(SessionSink(sessions: chat.sessions, database: database))
        let changes = ChangeCount()
        await sync.addSink(changes)
        await sync.addSink(PhoneAsked { [weak self] in self?.phoneSeen = .now })
        let bridges = SyncBridges(database: database, home: core.home, settings: core.settingsFile, memory: memory, lessons: core.lessons)
        let relay = MacWorkRelay(sync: sync, database: database, delegate: delegate, tasks: tasks,
                                 engineEvents: { id, since in try await tasks.subscribe(id, since: since) }, approver: core.approver, device: device,
                                 summaries: { [core] in await MainActor.run { core.settingsFile.value.phone.sendSummaries } })
        let notify: @MainActor () -> Bool = { [core] in core.notifyTaskUpdates }
        let link = LinkHost(macID: device.id, name: device.name, containerID: SyncZone.containerID)
        let browser: () -> (any BrowserPreviewing)? = { [core] in core.browser }
        let viewer = PhoneViewer(send: { try await link.send($0, to: $1) }, target: { [weak self] in await self?.phoneTarget() }, browser: browser,
                                  media: { link.sendMedia($0, to: $1) }, drops: { link.mediaDrops(for: $0) })
        let control = PhoneControl(send: { try await link.send($0, to: $1) }, frame: { [weak self] device, shown in if let rect = viewer.contentRect(for: device) { return rect }; return await self?.stillFrame(shown) }, target: { [weak self] in await self?.phoneTarget() },
                                   browser: browser, tasks: { [weak self] in self?.drivingTasks() ?? [] }, peers: { Set(link.peers.map(\.device)) }, driving: { [weak self] in self?.driving = $0 })
        let publisher = PresencePublisher(sync: sync, database: database, device: device, platform: "mac", power: { [weak self] in self?.presenceInputs() ?? PresenceInputs() })
        let rules: @MainActor () -> PhoneSettings = { [core] in core.settingsFile.value.phone }
        let connections = ConnectionsPublisher(sync: sync, database: database, device: device.id, read: { [core] in await MainActor.run { Self.connections(of: core) } })
        await sync.addSink(connections)
        running = Running(sync: sync, bridges: bridges, relay: relay,
                          approvals: PhoneApprovals(approver: core.approver, sync: sync, database: database, relay: relay, away: away, device: device, notify: notify, rules: rules),
                          publisher: publisher, connections: connections, notices: NoticeWriter(sync: sync, database: database, enabled: notify, away: away, rules: rules),
                          leases: LeaseService(sync: sync, database: database, deviceID: device.id, deviceName: device.name),
                          blobs: BlobTransfer(database: database, directory: core.home.attachments),
                          link: link, viewer: viewer, control: control,
                          triggers: fetchTriggers(sync: sync, bridges: bridges) + [(NotificationCenter.default, NotificationCenter.default.addObserver(forName: .rickTasksChanged, object: nil, queue: nil) { _ in Task { await relay.tasksChanged() } })],
                          status: Task { [weak self] in for await status in sync.status { self?.link = status; if case .idle = status { self?.drainBlobs() } } },
                          safetyFetch: Task { [weak self] in
                              var seen = changes.value, empty = 0
                              while !Task.isCancelled {
                                  if changes.value != seen { (seen, empty) = (changes.value, 0) }
                                  var wait: TimeInterval = 300
                                  if let self, self.pushConfirmed == false, !self.syncUnavailable { wait = Self.pollBackoff[min(empty, Self.pollBackoff.count - 1)] }
                                  if ProcessInfo.processInfo.isLowPowerModeEnabled { wait *= 2 }
                                  if let hold = await sync.holdUntil { wait = max(wait, hold.timeIntervalSinceNow) }
                                  try? await Task.sleep(for: .seconds(wait * .random(in: 1...1.25)), tolerance: .seconds(2))
                                  guard !Task.isCancelled else { return }
                                  await sync.fetchNow(.poll)
                                  empty = changes.value == seen ? empty + 1 : 0
                                  seen = changes.value
                              }
                          })
        guard let running = self.running else { return }
        chat.leases = running.leases
        await sync.start()
        await bridges.start()
        await relay.start()
        running.approvals.start()
        viewer.onEnd = { [weak control] in control?.viewingEnded($0) }
        running.link.onControl = { [weak self] peer, message in
            self?.phoneSeen = .now
            guard self?.permits(message, from: peer.device, link: link) ?? false else { return }
            control.handle(message, from: peer.device); viewer.handle(message, from: peer.device, over: peer.kind)
        }
        running.link.onMediaDrop = { viewer.mediaDropped(for: $0) }
        running.link.onSync = { data in Task { await sync.receiveLinked(data) } }
        running.link.onReachable = { [weak self] up in
            self?.phoneLinked = up
            let send: (@Sendable (Data) async -> Bool)?
            if up { send = { await link.broadcast(LinkControl(kind: LinkControl.syncKind, body: $0)) } } else { send = nil }
            Task { await sync.setLink(send: send) }
        }
        running.link.pushUnreliable = !pushConfirmed
        running.link.start()
        publisher.start()
        NSApplication.shared.registerForRemoteNotifications()
        tracking = true
        generation += 1
        track()
        watchChat()
        watchConnections()
        Task { await connections.changed() }
        drainBlobs()
        await sync.fetchNow(.launch)
    }

    private func tearDown() async {
        guard let old = running else { return }
        running = nil
        tracking = false
        generation += 1
        chat.leases = nil
        old.triggers.forEach { $0.center.removeObserver($0.token) }
        old.status.cancel()
        old.safetyFetch.cancel()
        draining?.cancel()
        draining = nil
        old.approvals.stop()
        old.control.stop()
        await old.viewer.stopAll()
        old.link.stop()
        old.publisher.stop()
        await old.connections.stop()
        await old.relay.stop()
        await old.sync.stop()
        link = nil
        phoneLinked = false
        NSApplication.shared.unregisterForRemoteNotifications()
    }

    /// Watching and controlling the screen follow "What my iPhone can do". A refused start or request is answered, so the iPhone shows why; refused input is dropped.
    private func permits(_ message: LinkControl, from device: String, link: LinkHost) -> Bool {
        let rules = core.settingsFile.value.phone
        let reason = String(localized: "This is turned off on the Mac.")
        let answer: LinkControl?
        switch message.kind {
        case ViewKind.start where !rules.canView: answer = try? LinkControl(kind: ViewKind.state, ViewState(status: .noPermission, reason: reason))
        case InputKind.controlRequest where !rules.canControl: answer = try? LinkControl(kind: InputKind.controlState, ControlState(driver: .idle, reason: reason))
        case InputKind.pointer, InputKind.key: return rules.canControl
        default: return true
        }
        if let answer { Task { try? await link.send(answer, to: device) } }
        return false
    }

    /// Stops what the iPhone was doing on the screen once the person turns it off here.
    private func enforce(_ rules: PhoneSettings) async {
        guard let running else { return }
        if !rules.canControl { running.control.takeBack() }
        if !rules.canView { await running.viewer.stopAll() }
    }

    /// Uploads attachments a sent message names. One pass at a time; `BlobTransfer` keeps what it could not send for the next one.
    private func drainBlobs() {
        guard draining == nil, let blobs = running?.blobs else { return }
        draining = Task(priority: .utility) { await blobs.drain(); self.draining = nil }
    }

    /// A deleted chat's attachments leave iCloud too. Nothing happens while the link is off.
    func removeFromICloud(_ files: [String]) async { await running?.blobs.removeRemote(files) }

    /// The result of `registerForRemoteNotifications`, passed on to `phone` when it exists and kept for the one that comes up later.
    static func pushRegistration(succeeded: Bool, to phone: PhoneService?) {
        pushResult = succeeded
        phone?.confirmPush(succeeded)
    }

    private func confirmPush(_ succeeded: Bool) {
        pushConfirmed = succeeded
        running?.link.pushUnreliable = !succeeded
    }

    /// iCloud has news, from a push the app delegate received.
    func pushed() async {
        running?.link.nudge()
        await running?.sync.fetchNow(.push)
    }

    /// The moments iCloud may have news (the app comes forward, the Mac wakes or unlocks) plus Low Power Mode, which presence shows. Removed in `tearDown`.
    private func fetchTriggers(sync: SyncCoordinator, bridges: SyncBridges) -> [(center: NotificationCenter, token: any NSObjectProtocol)] {
        func fetch(_ center: NotificationCenter, _ name: Notification.Name) -> (center: NotificationCenter, token: any NSObjectProtocol) {
            (center, center.addObserver(forName: name, object: nil, queue: .main) { _ in Task { await sync.fetchNow(.activate); await bridges.activate() } })
        }
        let lowPower = (center: NotificationCenter.default, token: NotificationCenter.default.addObserver(forName: .NSProcessInfoPowerStateDidChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.running?.publisher.changed() }
        })
        return [fetch(.default, NSApplication.didBecomeActiveNotification), fetch(NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification),
                fetch(DistributedNotificationCenter.default(), .init("com.apple.screenIsUnlocked")), lowPower]
    }

    // MARK: presence

    /// Presence changes when the awake hold, the keeper's power report or a running task changes. Each change re-arms this, so nothing polls.
    private func track() {
        guard tracking else { return }
        let armed = generation
        withObservationTracking {
            _ = hub.status
            _ = core.backgroundTasks.items
            _ = core.settingsFile.value
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, armed == self.generation else { return }
                self.running?.publisher.changed()
                self.running?.control.refresh()
                self.track()
            }
        }
    }

    /// A chat turn that starts while an iPhone holds control is held too. Kept apart from `track` so a status line change does not write presence. Each change re-arms this.
    private func watchChat() {
        guard tracking else { return }
        let armed = generation
        withObservationTracking {
            _ = chat.phase
            _ = chat.foregroundStatus
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, armed == self.generation else { return }
                self.running?.control.refresh()
                self.watchChat()
            }
        }
    }

    /// What the iPhone's Connections list shows moves with the MCP file, a test or dependency result, the skill library and the settings (disabled skills, app control, Safari). Each change re-arms this, so nothing polls.
    private func watchConnections() {
        guard tracking else { return }
        let armed = generation
        withObservationTracking {
            _ = core.mcpServers
            _ = core.mcpStatus
            _ = core.dependencyStatus
            _ = core.skillCatalog
            _ = core.settingsFile.value
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self, armed == self.generation else { return }
                if let connections = self.running?.connections { await connections.changed() }
                self.watchConnections()
            }
        }
    }

    /// The window of the task the iPhone started that is running now, for "View screen". O(active tasks).
    private func phoneTarget() async -> TaskControl.Target? {
        for task in core.backgroundTasks.items where task.isActive {
            if await owns(task.id), let target = TaskControl.shared.target(for: task.id) { return target }
        }
        return nil
    }

    /// The tasks and chat turn that may drive the screen, which an iPhone taking control holds. O(active tasks).
    private func drivingTasks() -> [TaskID] {
        core.backgroundTasks.items.filter { $0.isActive && TaskControl.shared.canHold($0.id) }.map(\.id)
            + (chat.phase == .responding && chat.foregroundStatus?.onMac == true ? [TaskControl.chat] : [])
    }

    /// What a still shows, for input while no video runs: the task's window, or the display the still would show (under the task's window, else the main one). Global points.
    private func stillFrame(_ shown: ViewTarget) async -> CGRect? {
        let task = await phoneTarget()
        let window = task.flatMap { task in
            (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(task.windowID)) as? [[String: Any]])?.first
                .flatMap { $0[kCGWindowBounds as String] as? NSDictionary }.flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
        }
        if shown == .task { return window }
        var display = CGMainDisplayID(), count: UInt32 = 0
        if let window { _ = CGGetDisplaysWithPoint(CGPoint(x: window.midX, y: window.midY), 1, &display, &count) }
        return CGDisplayBounds(display)
    }

    /// The person on this Mac takes control back from the iPhone.
    func takeBack() { running?.control.takeBack() }

    private func presenceInputs() -> PresenceInputs {
        let settings = core.settingsFile.value, kept = hub.status
        return PresenceInputs(plugged: kept.map { !$0.onBattery }, holding: kept?.isHolding ?? false, lowPower: kept?.lowPower ?? ProcessInfo.processInfo.isLowPowerModeEnabled,
                              lidHelperReady: LidHelperControl.service.status == .enabled, stayReachable: settings.stayReachable, lidAwake: kept?.lidAwake ?? false, lidWanted: settings.lidAwake || settings.alwaysOn, holdRelease: kept?.holdRelease,
                              activeTask: core.backgroundTasks.items.first(where: \.isActive)?.title, holdReason: kept?.reason?.label, holdUntil: kept?.reason.flatMap { $0.kind == .alwaysOn ? nil : $0.until }, learnedThrough: core.memoryPass?.learnedThrough)
    }

    /// Whether an iPhone asked for this task, for the "From iPhone" label.
    func owns(_ task: TaskID) async -> Bool { await running?.relay.owns(task) ?? false }

    /// The iPhones that have shown up, newest first. One row per name: a reinstalled app leaves its old rows behind in iCloud, and the newest of them is the phone.
    func phones(limit: Int = 5) async -> [Phone] {
        let phones = try? await core.database.reader.read { db in
            try Row.fetchAll(db, sql: "SELECT device, name, MAX(heartbeat_at) AS heartbeat_at FROM presence WHERE platform = 'ios' GROUP BY name ORDER BY heartbeat_at DESC LIMIT ?", arguments: [limit])
                .map { Phone(id: $0["device"], name: $0["name"], seen: $0["heartbeat_at"]) }
        }
        return phones ?? []
    }

    /// What `reconnect` found. `account` is nil when iCloud is signed in and usable.
    struct Check: Sendable {
        var account: SyncUnavailable?
        var environment: CloudKitEnvironment?
        var syncError: String?
        var presenceWrittenAt: Date?
        var presenceQueued = false
        var sent: SyncSendResult?
        var phones = 0
    }

    /// Brings the link up if the caller has just turned it on, writes this Mac's presence now, sends it, asks iCloud for news, and reports how the link stands.
    func reconnect() async -> Check {
        reconcile()
        await transition?.value
        var sent: SyncSendResult?
        if let running {
            sent = await running.publisher.republish()
            await running.sync.fetchNow(.user)
        }
        let id = Self.device.id, name = SyncName.presence(device: id)
        let stored = try? await core.database.reader.read { db in
            (try Date.fetchOne(db, sql: "SELECT heartbeat_at FROM presence WHERE device = ?", arguments: [id]),
             try Int.fetchOne(db, sql: "SELECT 1 FROM sync_outbox WHERE record_type = ? AND record_name = ?", arguments: [SyncType.presence.rawValue, name]) != nil,
             try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM presence WHERE platform = 'ios'") ?? 0)
        }
        var failure: String?
        if case .failed(let reason)? = sent { failure = reason } else if case .error(let message)? = link { failure = message }
        return Check(account: await LiveSyncAccount().status(), environment: CloudKitEntitlement.environment, syncError: failure, presenceWrittenAt: stored?.0,
                     presenceQueued: stored?.1 ?? false, sent: sent, phones: stored?.2 ?? 0)
    }

    /// False when this build cannot share the link secret through iCloud Keychain, so no iPhone could trust this Mac.
    var linkSharesTrust: Bool { running?.link.sharesTrust ?? true }

    /// The Tailscale address an iPhone away from this Mac's network can use, once it is in iCloud.
    var tailnet: String? { running?.link.tailnet }

    /// A new link secret and Mac key. Connected iPhones drop and trust the new ones once iCloud Keychain delivers them.
    func resetLink() async throws {
        try await running?.link.resetTrust()
    }

    /// Removes Rick's iCloud copy. This Mac's own data stays.
    func eraseFromICloud() async throws {
        guard let running else { throw ChatError.invalidRequest(String(localized: "The iPhone link is not connected yet, so nothing was removed from iCloud.")) }
        try await running.sync.eraseRemote()
        try await running.blobs.eraseRemote()
    }

    // MARK: from the phone

    /// The phone's "Your Mac" sheet changed one of the two settings that keep this Mac reachable, or asked it to stay awake until `awakeUntil`.
    func applyMacPreference(stayReachable: Bool?, lidAwake: Bool?, awakeUntil: Date?) async {
        if let awakeUntil { hub.keepAwake(until: awakeUntil) }
        guard stayReachable != nil || lidAwake != nil else { return }
        do { try await core.settingsFile.updateOffMain { if let stayReachable { $0.stayReachable = stayReachable }; if let lidAwake { $0.lidAwake = lidAwake } } } catch {
            RickLog.error("Could not apply the iPhone's Mac setting: \(RickLog.kind(error), privacy: .public)")
        }
    }

    /// The iPhone's Connections toggles go through the same calls as the Connections panes, so validation and side effects match. A server or skill this Mac does not have is skipped, since `setSkillEnabled` would otherwise record an unknown name.
    /// O(changes x (servers + skills)).
    func applyConnections(_ changes: [ConnectionChange]) async {
        for change in changes {
            do {
                switch change.kind {
                case .mcp where core.mcpServers.contains(where: { $0.name == change.id }): try await core.setMCPEnabled(change.id, change.enabled)
                case .skill where core.skillCatalog.contains(where: { $0.name == change.id }): try await core.setSkillEnabled(change.id, change.enabled)
                default: break
                }
            } catch {
                RickLog.error("Could not apply the iPhone's Connections change: \(RickLog.kind(error), privacy: .public)")
            }
        }
        if let connections = running?.connections { await connections.changed() }
    }

    // MARK: notices

    /// A question from a task goes to the iPhone when it is in hand or the person is away. Finished and failed notices travel with the task's own records.
    func consider(_ notice: BackgroundNotice) {
        guard case .question(_, let options) = notice.kind, let notices = running?.notices else { return }
        Task { await notices.question(title: notice.title, task: notice.taskID, replies: QuickReplies.clean(options)) }
    }

    /// A reply this Mac finished goes to the iPhone's lock screen when the phone shares its conversation and the notice gate (`NoticeWriter`) lets it through.
    private func replied(in thread: String, message: String, text: String, replies: [String]) {
        guard let notices = running?.notices else { return }
        let sessions = chat.sessions
        Task { if await sessions.reachesPhone(thread) { await notices.reply(thread: thread, message: message, text: text, replies: replies) } }
    }

    /// A proactive suggestion goes to the iPhone within the owner's daily count. The quiet-hours and Focus checks were the caller's.
    func nudge(_ line: String, reminder: String?) {
        guard let notices = running?.notices else { return }
        Task { await notices.nudge(line, reminder: reminder) }
    }

    // MARK: connections

    /// What the iPhone may see of Connections. Secrets, commands, environment, headers, OAuth fields and the path of a URL stay here. The status mirrors the MCP pane: a test result wins over what the registry recorded.
    private static func connections(of core: RickCore) -> ConnectionsSnapshot {
        let disabled = Set(core.disabledSkills)
        let servers = core.mcpServers.map { server in
            let status: ConnectionsSnapshot.Server.Status = switch (core.mcpStatus[server.name], core.dependencyStatus[server.name]) {
            case (.needsSignIn?, _), (nil, .needsSignIn?): .needsSignIn
            case (.failed?, _), (nil, .error?): .failed
            case (.connecting?, _): .connecting
            case (.connected?, _), (nil, .connected?): .ok
            default: .untested
            }
            return ConnectionsSnapshot.Server(name: server.name, transport: server.transport.rawValue, account: server.account.isEmpty ? nil : server.account,
                                              host: server.transport == .http ? URL(string: server.url)?.host : nil, enabled: server.enabled, status: status)
        }
        let skills = core.skillCatalog.sorted { $0.name < $1.name }.prefix(WorkLimits.connectionSkillsMax).map { skill in
            ConnectionsSnapshot.Skill(
                name: skill.name, summary: String(Redaction.redact(String(skill.description.prefix { !$0.isNewline })).prefix(WorkLimits.connectionSummaryMax)), enabled: !disabled.contains(skill.name),
                needs: skill.mcp.map { dependency in
                    let state: ConnectionsSnapshot.Skill.Need.State = switch core.dependencyStatus[dependency.server] ?? .configured {
                    case .connected: .connected
                    case .configured: .configured
                    case .missing: .missing
                    case .disabled: .disabled
                    case .error, .needsSignIn: .failed
                    }
                    return ConnectionsSnapshot.Skill.Need(server: dependency.server, state: state)
                })
        }
        let settings = core.settingsFile.value
        return ConnectionsSnapshot(servers: servers, skills: skills, appControl: settings.appControl, safari: settings.safariConnector)
    }

    // MARK: this Mac

    private static var device: MacDeviceInfo {
        let key = "phoneDeviceID", defaults = UserDefaults.standard
        let id = defaults.string(forKey: key) ?? UUID().uuidString
        defaults.set(id, forKey: key)
        var size = 0
        sysctlbyname("hw.model", nil, &size, nil, 0)
        var model = [UInt8](repeating: 0, count: size)
        sysctlbyname("hw.model", &model, &size, nil, 0)
        return MacDeviceInfo(id: id, name: Host.current().localizedName ?? "Mac", model: String(decoding: model.prefix { $0 != 0 }, as: UTF8.self), appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "")
    }
}
