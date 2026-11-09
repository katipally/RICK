import AppKit
import AVFoundation
import Carbon.HIToolbox
import RComputer
import Speech
import SwiftUI
import RHome
import RStore
import RAgents
import RChat
import REngine
import RMeetings
import RTimeline
import os

@main
struct RickApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    var body: some Scene {
        Window("Rick", id: "placeholder") { EmptyView() }
            .defaultLaunchBehavior(.suppressed)
            .commands {
                CommandGroup(replacing: .appSettings) {
                    Button("Settings…") { delegate.openSettings() }.keyboardShortcut(",")
                }
                CommandMenu("Rick Tools") {
                    Button("Open Rick") { delegate.openRick() }
                    Button("Set Up Rick…") { delegate.setUpRick() }
                    Button("Check Computer Access…") { delegate.checkComputerAccess() }
                    Button("Stop Everything") { delegate.stopEverythingNow() }.keyboardShortcut(.escape, modifiers: .command)
                    CheckForUpdatesButton()
                }
            }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, ObservableObject {
    @Published private(set) var core: RickCore?
    private var manager: NotchScreenManager?
    private var chat: ChatStore?
    private var voice: VoiceController?
    private var pushToTalk: PushToTalkMonitor?
    /// Where background task notices are spoken, through `BackgroundTasks.onNotice`.
    private var announcer: SpokenAnnouncer?
    private var handsFree: HandsFreeController?
    private var stopHotKey: GlobalHotKey?
    private var stopping = false
    private var quitGate = QuitGate()
    private var notifier: TaskNotifier?
    private var item: NSStatusItem?
    private var demoItem: NSMenuItem?
    private var engine: AppEngine?
    private var timelineService: TimelineService?
    private var stuckHelper: StuckHelper?
    private var briefs: BriefLive?
    private var meetingService: MeetingService?
    /// True once the engine, Keychain, probes, voice and file index have been started. XCTest hosts this app and must never start them.
    private(set) static var startedServices = false
    /// The mark's share of the menu bar's height: the dots span most of their square, so it matches the system icons beside it.
    private static let menuBarMarkShare: CGFloat = 0.8

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !TestRun.isActive else { return }
        guard !Self.olderInstanceRunning else { NSApp.terminate(nil); return }
        Self.startedServices = true
        Updater.shared.start()
        ScreenContextMonitor.shared.start()
        NSApp.setActivationPolicy(.accessory)
        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.button?.image = .rickMark(side: NSStatusBar.system.thickness * Self.menuBarMarkShare)
        status.button?.setAccessibilityLabel("Rick")
        let menu = NSMenu()
        menu.addItem(withTitle: String(localized: "Open Rick"), action: #selector(openRick), keyEquivalent: "")
        menu.addItem(withTitle: String(localized: "Open Time Travel"), action: #selector(openTimeTravel), keyEquivalent: "")
        menu.addItem(withTitle: String(localized: "Settings…"), action: #selector(openSettings), keyEquivalent: ",")
        menu.addItem(withTitle: String(localized: "Set Up Rick…"), action: #selector(setUpRick), keyEquivalent: "")
        demoItem = menu.addItem(withTitle: String(localized: "Show Rick How…"), action: #selector(showRickHow), keyEquivalent: "")
        menu.addItem(.separator())
        let stop = menu.addItem(withTitle: String(localized: "Stop Everything"), action: #selector(stopEverythingNow), keyEquivalent: "\u{1B}")
        stop.keyEquivalentModifierMask = .command
        menu.addItem(withTitle: String(localized: "Quit Rick"), action: #selector(quit), keyEquivalent: "q")
        for entry in menu.items { entry.target = self }
        if let update = Updater.shared.menuItem() { menu.insertItem(update, at: 4) }
        menu.delegate = self
        status.menu = menu; item = status
        stopHotKey = GlobalHotKey(keyCode: kVK_Escape, modifiers: cmdKey) { [weak self] in self?.stopEverythingNow() }
        if stopHotKey == nil { RickLog.error("Command-Escape for Stop Everything is taken by another app.") }
        Task { [weak self] in
            guard let self else { return }
            do {
                let home = RickHome.resolved()
                try home.prepare()
                RickLog.use(file: home.logFile)
                Diagnostics.start(home: home)
                let database = try await RickMigration.run(home: home)
                // A timeline that will not open costs only Time Travel, never the rest of Rick.
                var timeline: TimelineStore?
                do { timeline = TimelineStore(database: try await TimelineDatabase.open(directory: home.timeline), directory: home.timeline) }
                catch { RickLog.error("Time Travel could not open its store: \(error.localizedDescription)") }
                var meetingStore: MeetingStore?
                do { meetingStore = MeetingStore(database: try await MeetingDatabase.open(directory: home.meetings), directory: home.meetings) }
                catch { RickLog.error("Meetings could not open its store: \(error.localizedDescription)") }
                let core = RickCore(database: database, home: home, timeline: timeline, meetings: meetingStore)
                let attachments = AttachmentStore(directory: home.attachments)
                // A database Rick fell back to is not the one ~/.rick/history may describe.
                let history = database.isLegacyFallback ? nil : HistoryMirror(database: database, home: home)
                let sessions = SessionManager(database: database, attachments: attachments, history: history)
                Task.detached(priority: .userInitiated) {
                    do { try await attachments.moveInlineImages(from: database) }
                    catch { RickLog.error("Could not move saved images out of the database: \(error.localizedDescription)") }
                    await history?.reconcile()
                }
                core.chatSearch = sessions
                core.onSessionGapChange = { minutes in Task { await sessions.setIdleGap(Double(minutes) * 60) } }
                try await core.load()
                self.core = core
                core.stopEverything = { [weak self] in await self?.stopEverything() }
                Task { await core.prefetchModels() }
                core.watchNetwork()
                let memory = core.toolSystem.memory
                Task.detached(priority: .utility) { await memory?.warm() }
                try await sessions.recoverOrphanedSegments()
                let chat = ChatStore(core: core, sessions: sessions)
                self.chat = chat
                await chat.watchForgetting()
                let spotlight = SpotlightIndex(sessions: sessions, memory: memory, isEnabled: { core.spotlightIndex })
                chat.onTurnFinished = { id in Task { await spotlight.update(chat: id) } }
                core.onSpotlightChange = { Task { await spotlight.apply() } }
                core.onQuiesce { await spotlight.removeAll() }
                Task { await spotlight.start() }
                let audio = VoiceAudioEngine(listensWhileSpeaking: { core.voiceEnabled && core.handsFree.bargeIn })
                let speech = NeuralSpeechOutput(model: core.voiceModel, audio: audio, enabled: { core.naturalVoiceEnabled })
                let canHear = { core.voiceEnabled && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized && SpeechTranscriber.isAvailable }
                let approvals = VoiceApprovals(approver: core.approver, speech: speech, canHear: canHear,
                                         micFree: { [weak self] in (self?.voice?.phase ?? .idle) == .idle }, keyLabel: { core.voiceKey.label })
                let replies = SpokenReplies(speech: speech, enabled: { core.voiceEnabled && approvals.status == .idle }, progress: { core.spokenProgress }, turn: { chat.turnID })
                approvals.start()
                core.voiceApprovals = approvals
                chat.onVoiceRun = { replies.sentByVoice(during: $0) }
                chat.onReplyEvent = { replies.feed(run: $0, event: $1) }
                chat.replyPace = { replies.voice }
                let interrupt = { if chat.phase == .responding || chat.isRevealing, approvals.status == .idle { chat.interrupt() } else { replies.cutOff() } }
                let voice = VoiceController(makeEngine: { SpeechAnalyzerEngine(audio: audio) }, send: { text in
                    if SpokenStop.everything(text) { self.stopEverythingNow(); return true }
                    let sent = chat.sendDictation(text)
                    if sent, chat.phase == .responding, !chat.isInterruptedByVoice { replies.sentByVoice(during: chat.runID) }
                    return sent
                }, capture: {
                    interrupt()
                    approvals.interruptReading()
                    return .answering(approvals: approvals, tasks: core.backgroundTasks)
                })
                let pushToTalk = PushToTalkMonitor(voice: voice)
                let handsFree = HandsFreeController(voice: voice, replies: replies, settings: { core.handsFree }, approvalsIdle: { approvals.status == .idle },
                                                    chatIdle: { chat.phase == .idle }, canHear: canHear)
                let announcer = SpokenAnnouncer(replies: replies, enabled: { core.voiceEnabled && core.speakTaskResults }, chatIdle: { chat.phase == .idle },
                                                voiceIdle: { voice.phase == .idle }, approvalsIdle: { approvals.status == .idle })
                self.announcer = announcer
                let notifier = TaskNotifier(tasks: core.backgroundTasks, approver: core.approver, enabled: { core.notifyTaskUpdates },
                                            notchOpen: { [weak self] in self?.manager?.isShowingTasks ?? false }, open: { [weak self] in self?.manager?.openTask($0) })
                notifier.start()
                self.notifier = notifier
                notifier.onReminder = { [weak self] in self?.manager?.openReminders() }
                let pills = ReminderPills(center: core.proactive, store: core.reminderStore)
                pills.start()
                core.onQuiesce { pills.stop() }
                core.fireReminders = { [weak self] due, now in ReminderFiring.fire(due, at: now, center: core.proactive, store: core.reminderStore, pills: pills, openList: { self?.manager?.openReminders() }) }
                core.backgroundTasks.onNotice = { announcer.enqueue($0); notifier.consider($0) }
                core.backgroundTasks.onStarted = { notifier.requestAccess() }
                let presence = SystemPresence()
                let ambient = AmbientListener(makeSource: { AmbientMic(audio: audio) }, settings: { core.handsFree }, problem: { core.voiceEnabled ? AmbientListener.microphoneProblem : String(localized: "Turn on Voice first.") },
                                              voiceIdle: { voice.phase == .idle }, speaking: { replies.isSpeaking || speech.isSpeaking }, speakerLevel: { speech.level },
                                              duck: { speech.duck($0) }, speakerMeasured: { speech.levelIsLoudness }, echoMode: { audio.echo }, away: { presence.reason })
                self.handsFree = handsFree
                handsFree.interrupt = interrupt
                chat.onStopLeftWork = { replies.announce(String(localized: "Say stop everything to stop the background tasks.")) }
                ambient.onWake = { handsFree.woke(saying: $0) }
                ambient.onBargeIn = { handsFree.bargedIn() }
                core.ambient = ambient
                pushToTalk.onTap = { handsFree.tapped() }
                chat.onUserSend = { replies.cutOff(); handsFree.userSent() }
                chat.onInterrupt = { replies.cutOff() }
                replies.onIdle = { handsFree.finishedSpeaking(); announcer.flush() }
                watchReplies(of: chat, through: replies) { handsFree.chatBecameIdle(); announcer.flush() }
                self.voice = voice
                self.pushToTalk = pushToTalk
                core.onVoiceChange = { [unowned core] in
                    pushToTalk.apply(enabled: core.voiceEnabled, key: core.voiceKey)
                    if !core.voiceEnabled { speech.unload(); replies.cutOff(); voice.cancel() }
                    ambient.apply()
                }
                core.onVoiceChange?()
                if let timeline {
                    // The service reads settings and presence from its own threads, so it gets a locked copy of the settings and a presence that answers from any thread. Neither may hop to the main actor: quit waits on the service while the main thread is not serving it.
                    let settings = OSAllocatedUnfairLock(initialState: core.settingsFile.value)
                    let service = TimelineService(store: timeline, home: home, settings: { settings.withLock { $0 } },
                                                  away: { presence.reason })
                    core.onTimelineChange = { [unowned core] in
                        settings.withLock { $0 = core.settingsFile.value }
                        service.apply()
                        self.stuckHelper?.apply(enabled: core.timelineCaptures)
                        core.purgeScreenMemory()
                    }
                    core.onQuiesce { await service.shutdown() }
                    core.timelineStore = timeline
                    core.timelineService = service
                    service.start()
                    timelineService = service
                }
                let manager = NotchScreenManager()
                self.manager = manager
                if let meetingStore {
                    // Like the timeline, the service reads settings from its own threads, so it gets a locked copy and nothing here hops to the main actor.
                    let settings = OSAllocatedUnfairLock(initialState: core.settingsFile.value)
                    let events = core.toolSystem.events
                    let capture = timelineService
                    // Polling must never raise the Calendar prompt, so events are read only once the person has allowed it.
                    let service = MeetingService(store: meetingStore, home: home, settings: { settings.withLock { $0 } }, calendar: {
                        guard SystemAccess.calendar.status == .allowed else { return [] }
                        let now = Date()
                        let found = (try? await events.events(from: now.addingTimeInterval(-3_600), to: now.addingTimeInterval(900))) ?? []
                        return found.map { UpcomingEvent(id: $0.id, title: $0.title, start: $0.start, end: $0.end, allDay: $0.allDay, location: $0.location, notes: $0.notes) }
                    }, focusedURL: { capture?.focusedURL() }, summarize: { try await MeetingSummarizer.summarize($0) })
                    let controller = MeetingController(service: service, audio: audio)
                    controller.onOffer = { [weak manager] offer in if manager?.needsBanner ?? true { notifier.offer(offer) } }
                    controller.onWithdrawn = { notifier.withdraw($0) }
                    notifier.onMeetingAnswer = { [weak controller] id, record in if record { controller?.accept(id) } else { controller?.decline(id) } }
                    core.onMeetingsChange = { [unowned core] in
                        settings.withLock { $0 = core.settingsFile.value }
                        service.apply()
                    }
                    core.onQuiesce { await controller.shutdown() }
                    core.meetings = controller
                    controller.start()
                    service.start()
                    meetingService = service
                }
                manager.start(core: core, chat: chat, voice: voice)
                manager.speechLevel = { speech.level }
                let proactive = core.proactive
                proactive.environment = ProactiveLive.environment(core: core, chat: chat, voice: voice, manager: manager)
                proactive.onNotify = { notifier.offer($0) }
                proactive.onRetract = { notifier.withdraw(suggestion: $0) }
                notifier.onSuggestionResponse = { [weak manager] id, response in
                    switch response {
                    case .yes: Task { await proactive.performPrimary(on: id) }
                    case .notNow: proactive.notNow(id: id)
                    case .open: proactive.present(id: id); manager?.openChat()
                    }
                }
                core.onQuiesce { proactive.stop(); proactive.clearPending() }
                let stuck = StuckHelper(center: proactive, items: { [weak core] in core?.timelineService?.digest.newItems() },
                                        onHelp: { [weak core, weak chat, weak manager] help in
                                            guard let core, let chat else { return }
                                            await StuckHelper.ask(help, core: core, chat: chat) { manager?.openChat() }
                                        })
                stuckHelper = stuck
                core.onQuiesce { stuck.stop() }
                stuck.apply(enabled: core.timelineCaptures)
                proactive.start()
                let briefs = BriefLive(core: core, presence: presence)
                self.briefs = briefs
                core.onQuiesce { briefs.stop() }
                briefs.start()
                if let digest = timelineService?.digest {
                    let producer = ScreenMemoryProducer(inbox: core.screenMemory, proactive: proactive, memory: core.toolSystem.memory,
                                                        isOn: { [unowned core] in core.settingsFile.value.proactive.enabled && core.settingsFile.value.proactive.screenMemory },
                                                        open: { [weak manager] in manager?.openMemory() })
                    producer.start(digest: digest)
                    core.purgeScreenMemory()
                    core.onQuiesce { [unowned core] in producer.stop(); core.screenMemory.clear() }
                }
                let promises = PromiseWatcher(center: proactive, reminders: core.reminderStore, isOn: { [unowned core] in core.settingsFile.value.proactive.enabled && core.settingsFile.value.proactive.promises },
                                              openReminders: { [weak manager] in manager?.openReminders() })
                promises.start(items: timelineService?.digest.newItems(), recent: { [weak self] in
                    (try? await self?.timelineService?.digest.items(since: Date().addingTimeInterval(-86_400), kinds: [.promise, .deadline], minConfidence: Promises.minConfidence)) ?? []
                })
                chat.onUserWords = { [weak promises] words, chatID in promises?.considerChat(words: words, chatID: chatID) }
                if let meetings = core.meetings {
                    meetings.onFinished = { [weak promises, weak meetings] id in
                        Task {
                            guard let store = meetings?.store, let record = try? await store.record(id: id), record.state == .done, let items = try? await store.actionItems(meeting: id) else { return }
                            await promises?.considerMeeting(id: id, title: record.title, ended: record.ended, items: items)
                        }
                    }
                }
                core.onQuiesce { promises.stop() }
                let followUps = FollowUps(center: proactive, tasks: core.taskStore, isOn: { [unowned core] in core.settingsFile.value.proactive.enabled && core.settingsFile.value.proactive.followUps },
                                          schedule: { [unowned core] goal, note, when in try await FollowUps.park(goal: goal, note: note, when: when, core: core) },
                                          open: { [weak chat, weak manager] target in
                                              switch target {
                                              case .mail(let url): NSWorkspace.shared.open(url)
                                              case .composer(let text): manager?.openChat(); chat?.startConversation(asking: text, about: nil, sendNow: false)
                                              }
                                          })
                followUps.start(items: timelineService?.digest.newItems())
                core.followUpResumed = { [weak followUps] id, note in followUps?.expect(task: id, note: note) }
                core.onQuiesce { followUps.stop() }
                watchSpeaking(of: speech) { manager.isSpeaking = $0 }
                let engine = try AppEngine(core: core)
                self.engine = engine
                do {
                    try await engine.start()
                    Task.detached(priority: .utility) {
                        CommandLineTool.installAndExposeOnPath()
                        await LoginItem.ensureRegistered()
                    }
                } catch let error as EngineError where error.message == EngineServer.alreadyRunning {
                    NSApp.terminate(nil)
                    return
                } catch {
                    RickLog.error("The engine socket did not start: \(error.localizedDescription)")
                }
                RickRuntime.shared.publish(.init(core: core, engine: engine.engine, chat: chat, manager: manager, stopEverything: { [weak self] in await self?.stopEverything() }))
                await presentSetupIfFirstRun(core: core, chat: chat, sessions: sessions)
            } catch {
                RickLog.error("Rick could not start: \(error.localizedDescription)")
                let alert = NSAlert()
                alert.messageText = String(localized: "Rick couldn’t start")
                alert.informativeText = String(localized: "Quit Rick and open it again. If this keeps happening, the details below say what went wrong.\n\n\(error.localizedDescription)")
                alert.runModal()
            }
        }
    }
    /// Checked before the core loads: loading marks the live instance's running tasks interrupted. Of two instances started together, only the younger yields.
    private static var olderInstanceRunning: Bool {
        guard let id = Bundle.main.bundleIdentifier else { return false }
        let me = NSRunningApplication.current
        return NSRunningApplication.runningApplications(withBundleIdentifier: id).contains { other in
            guard other != me, !other.isTerminated else { return false }
            return (other.launchDate ?? .distantFuture, other.processIdentifier) < (me.launchDate ?? .distantFuture, me.processIdentifier)
        }
    }
    func application(_ application: NSApplication, open urls: [URL]) {
        for link in urls.compactMap(DeepLink.init(url:)) { Task { await link.show() } }
    }
    /// A Spotlight result for a chat or a memory arrives as an activity carrying the item's link.
    func application(_ application: NSApplication, continue userActivity: NSUserActivity, restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void) -> Bool {
        guard let link = DeepLink(activity: userActivity) else { return false }
        Task { await link.show() }
        return true
    }
    @objc fileprivate func openRick() { manager?.openChat() }
    @objc fileprivate func openSettings() { manager?.openSettings() }
    @objc fileprivate func openTimeTravel() { manager?.openTimeTravel() }
    @objc fileprivate func setUpRick() { OnboardingWindow.shared.show() }
    @objc fileprivate func showRickHow() { if let core { DemoSession.shared.toggle(core: core) } }

    func menuNeedsUpdate(_ menu: NSMenu) {
        demoItem?.title = DemoSession.shared.isRecording ? String(localized: "Stop Showing Rick") : String(localized: "Show Rick How…")
    }

    /// A fresh install opens setup. Anyone already using Rick is marked finished, so deleting their chats later does not bring it back.
    private func presentSetupIfFirstRun(core: RickCore, chat: ChatStore, sessions: SessionManager) async {
        OnboardingWindow.shared.attach(core: core, chat: chat, openRick: { [weak self] in self?.openRick() })
        let hasSessions = (try? await sessions.segments(limit: 1))?.items.isEmpty != true
        if OnboardingPolicy.shouldShow(settings: core.settingsFile.value, hasKey: !core.keyedProviders.isEmpty, hasSessions: hasSessions) {
            OnboardingWindow.shared.show()
        } else if !core.onboardingCompleted {
            do { try core.completeOnboarding() } catch { RickLog.error("Could not save that setup is finished: \(error.localizedDescription)") }
        }
    }
    fileprivate func checkComputerAccess() {
        Task {
            let result = await ComputerDriverDiagnostics.check()
            let alert = NSAlert()
            alert.messageText = String(localized: "Computer access")
            alert.informativeText = result
            alert.runModal()
        }
    }
    @objc private func quit() { NSApp.terminate(nil) }
    @objc fileprivate func stopEverythingNow() { Task { await stopEverything() } }

    /// Ends all of Rick's activity: the chat reply, speech, tasks, agents, tool servers, the browser, stay-awake and a meeting being recorded. Time Travel capture stays as it was set.
    /// Safe when idle, and a second call while one runs does nothing.
    func stopEverything() async {
        guard let chat, !stopping else { return }
        stopping = true
        defer { stopping = false }
        chat.interrupt()
        voice?.cancel()
        announcer?.clear()
        handsFree?.userSent()
        DemoSession.shared.cancel()
        let engineStop = Task { [engine] in await engine?.stopAll() }
        chat.core.approvals.cancelAll()
        chat.core.proactive.clearPending()
        chat.core.skillReviewer.cancel()
        let (meeting, mcp, browser) = (meetingService, chat.core.mcp, chat.core.toolSystem.browser)
        await bounded(by: Self.stopStepDeadline, fallback: ()) { await meeting?.stopRecording() }
        await bounded(by: Self.stopStepDeadline, fallback: ()) { await mcp.closeAll() }
        await bounded(by: Self.stopStepDeadline, fallback: ()) { await browser?.close() }
        Board.shared.clear()
        voice?.show(String(localized: "Stopped everything"))
        await bounded(by: Self.stopStepDeadline, fallback: ()) { await engineStop.value }
    }

    /// Longest one step of Stop Everything waits, so a hung tool server or browser cannot leave the next stop refused.
    private static let stopStepDeadline: Duration = .seconds(3)
    /// Longest a quit waits for shutdown before the app goes anyway.
    private static let quitDeadline: Duration = .seconds(5)

    /// Runs `steps` in order and returns the name of the one still running when `limit` passes, or nil when all finished. Steps after a missed deadline never start.
    static func runQuitSteps(within limit: Duration, _ steps: [(name: String, run: @Sendable () async -> Void)]) async -> String? {
        let current = OSAllocatedUnfairLock<String?>(initialState: nil)
        let finished = await bounded(by: limit, fallback: false) {
            for step in steps where !Task.isCancelled {
                current.withLock { $0 = step.name }
                await step.run()
            }
            return true
        }
        return finished ? nil : current.withLock { $0 }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let chat else { return .terminateNow }
        switch quitGate.request() {
        case .proceed: return .terminateNow
        case .wait: return .terminateCancel
        case .shutDown:
            // Shutdown cannot ride on `.terminateLater`: its nested event loop does not run the main queue, so main-actor work and the deadline timer never fire. Cancel, run it in the normal loop, then terminate again.
            chat.interrupt()
            chat.core.approvals.cancelAll()
            voice?.cancel()
            stuckHelper?.stop()
            pushToTalk?.apply(enabled: false, key: .option)
            stopHotKey?.unregister()
            let (engine, timelineService, meetingService, manager) = (engine, timelineService, meetingService, manager)
            Task {
                let began = ContinuousClock.now
                let durable = await Self.runQuitSteps(within: Self.quitDeadline, [
                    ("pending response", { await chat.finishPendingResponse() }),
                    ("close segment", { try? await chat.sessions.closeCurrentSegment() }),
                    ("history", { await chat.sessions.flushHistory() })
                ])
                let teardown: [(name: String, run: @Sendable () async -> Void)] = [
                    ("engine", { await engine?.stop() }),
                    ("timeline", { await timelineService?.stop() }),
                    ("meetings", { await meetingService?.stop() }),
                    ("mcp", { await chat.core.mcp.closeAll() }),
                    ("browser", { await chat.core.toolSystem.browser?.close() }),
                    ("notch", { await manager?.stop() })
                ]
                let running = OSAllocatedUnfairLock(initialState: Set(teardown.map(\.name)))
                let missed = await Self.runQuitSteps(within: max(.zero, Self.quitDeadline - (ContinuousClock.now - began)), [
                    ("teardown", {
                        await withTaskGroup(of: Void.self) { group in
                            for step in teardown {
                                group.addTask {
                                    await step.run()
                                    running.withLock { _ = $0.remove(step.name) }
                                }
                            }
                        }
                    })
                ])
                let pending = durable ?? missed.map { _ in running.withLock { $0.sorted().joined(separator: ", ") } }
                if let pending {
                    RickLog.error("Quit gave up after \(Self.quitDeadline) while still in: \(pending)")
                    // Nothing may outlive the app: the agents, tool servers and browser would otherwise keep running with no Rick to stop them.
                    AgentLedger.killAll()
                    chat.core.mcp.killAllNow()
                    chat.core.toolSystem.browser?.killNow()
                }
                quitGate.shutdownEnded()
                NSApp.terminate(nil)
            }
            return .terminateCancel
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

/// Quit takes two passes: the first request starts shutdown and is cancelled, the request that follows shutdown goes through. Requests during shutdown change nothing.
struct QuitGate {
    enum Verdict { case shutDown, wait, proceed }
    private enum Phase { case idle, shuttingDown, readyToQuit }
    private var phase = Phase.idle

    mutating func request() -> Verdict {
        switch phase {
        case .idle: phase = .shuttingDown; return .shutDown
        case .shuttingDown: return .wait
        case .readyToQuit: return .proceed
        }
    }
    mutating func shutdownEnded() { phase = .readyToQuit }
}
