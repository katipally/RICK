import AppKit
import AVFoundation
import Carbon.HIToolbox
import RComputer
import Speech
import SwiftUI
import RHome
import RStore
import RAgents
import RCore
import RChat
import REngine
import RMeetings
import RSources
import RTools
import os

@main
struct RickApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    var body: some Scene {
        // A scene with no window of its own: a URL or Spotlight open instantiates a window scene, and `AppDelegate.application(_:open:)` already handles the link.
        Settings { EmptyView() }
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
    private var dictation: DictationController?
    /// Where background task notices are spoken, through `BackgroundTasks.onNotice`.
    private var announcer: SpokenAnnouncer?
    private var handsFree: HandsFreeController?
    private var stopHotKey: GlobalHotKey?
    private var stopping = false
    private var quitGate = QuitGate()
    private var notifier: TaskNotifier?
    private var item: NSStatusItem?
    private var demoItem: NSMenuItem?
    private var freeModeItem: NSMenuItem?
    private var engine: AppEngine?
    private var handoff: ChatHandoff?
    private var meetingService: MeetingService?
    /// True once the engine, Keychain, probes, voice and file index have been started. XCTest hosts this app and must never start them.
    private(set) static var startedServices = false
    /// Work nothing waits for starts here, after the notch is up.
    private let afterLaunch = AfterLaunch()
    private var launchSpan: Perf.Token?
    /// The mark's share of the menu bar's height: the dots span most of their square, so it matches the system icons beside it.
    private static let menuBarMarkShare: CGFloat = 0.8

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !TestRun.isActive else { return }
        guard !Self.olderInstanceRunning else { NSApp.terminate(nil); return }
        Self.startedServices = true
        launchSpan = Perf.begin(.launchTotal)
        afterLaunch.run { Updater.shared.start() }
        ScreenContextMonitor.shared.start()
        NSApp.setActivationPolicy(.accessory)
        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.button?.image = .rickMark(side: NSStatusBar.system.thickness * Self.menuBarMarkShare)
        status.button?.setAccessibilityLabel("Rick")
        let menu = NSMenu()
        menu.addItem(withTitle: String(localized: "Open Rick"), action: #selector(openRick), keyEquivalent: "")
        menu.addItem(withTitle: String(localized: "Settings…"), action: #selector(openSettings), keyEquivalent: ",")
        menu.addItem(withTitle: String(localized: "Set Up Rick…"), action: #selector(setUpRick), keyEquivalent: "")
        demoItem = menu.addItem(withTitle: String(localized: "Show Rick How…"), action: #selector(showRickHow), keyEquivalent: "")
        menu.addItem(.separator())
        let stop = menu.addItem(withTitle: String(localized: "Stop Everything"), action: #selector(stopEverythingNow), keyEquivalent: "\u{1B}")
        stop.keyEquivalentModifierMask = .command
        let freeMode = menu.addItem(withTitle: String(localized: "End Free Mode"), action: #selector(endFreeMode), keyEquivalent: "")
        freeMode.isHidden = true; freeModeItem = freeMode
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
                // Reading the team verifies the signature chain, which must not run on the main actor; it overlaps the steps below and is awaited where the engine is built.
                async let peers = PeerPolicy.sameTeam(identifiers: AppEngine.clientIdentifiers)
                try await Perf.measure(.launchHomePrepare) { try await Self.prepared(home) }
                RickLog.use(file: home.logFile)
                Diagnostics.start(home: home)
                async let meetingsDatabase = Perf.measure(.launchMeetings) { try await MeetingDatabase.open(directory: home.meetings) }
                let database = try await Perf.measure(.launchMigrate) { try await RickMigration.run(home: home) }
                var meetingStore: MeetingStore?
                do { meetingStore = MeetingStore(database: try await meetingsDatabase, directory: home.meetings) }
                catch { RickLog.error("Meetings could not open its store: \(error.localizedDescription)") }
                let core = RickCore(database: database, home: home, meetings: meetingStore)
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
                core.onSessionGapChange = { minutes, hour in Task { await sessions.setDayStart(hour: hour); await sessions.setIdleGap(Double(minutes) * 60) } }
                async let recovered: Void = sessions.recoverOrphanedSegments()
                try await Perf.measure(.launchCoreLoad) { try await core.load() }
                self.core = core
                core.stopEverything = { [weak self] in await self?.stopEverything() }
                let memory = core.toolSystem.memory
                afterLaunch.run {
                    Task { await Perf.measure(.launchPrefetchModels) { await core.prefetchModels() } }
                    core.watchNetwork()
                    core.warmForTurn()
                    DesktopOCR.warm()
                    Task { OwnIdentities.trust(await LiveContacts.shared.myHandles()) }
                    ComputerPermissions.watch()
                    RickCore.installedApps.watch()
                    Task.detached(priority: .utility) { _ = LoginShellPath.directories }
                }
                try await recovered
                let chat = ChatStore(core: core, sessions: sessions)
                self.chat = chat
                await chat.watchForgetting()
                let audio = VoiceAudioEngine(listensWhileSpeaking: { core.voiceEnabled && core.handsFree.bargeIn })
                let speech = NeuralSpeechOutput(model: core.voiceModel, audio: audio, busy: { chat.phase != .idle || (self.voice?.phase ?? .idle) != .idle })
                let canHear = { core.voiceEnabled && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized && SpeechTranscriber.isAvailable }
                let approvals = VoiceApprovals(approver: core.approver, speech: speech, canHear: canHear,
                                         micFree: { [weak self] in (self?.voice?.phase ?? .idle) == .idle }, isSpoken: { $0.caller == "chat" && chat.lastTurnWasSpoken }, keyLabel: { core.voiceKey.label })
                let replies = SpokenReplies(speech: speech, enabled: { core.voiceReady && approvals.status == .idle }, progress: { core.spokenProgress }, turn: { chat.turnID })
                approvals.start()
                core.voiceApprovals = approvals
                chat.onVoiceRun = { replies.sentByVoice(during: $0) }
                chat.onReplyEvent = { replies.feed(run: $0, event: $1) }
                chat.replyPace = { replies.voice }
                let interrupt = { if chat.phase == .responding || chat.isRevealing, approvals.status == .idle { chat.interrupt() } else { replies.cutOff() } }
                let voice = VoiceController(makeEngine: { SpeechAnalyzerEngine(audio: audio, vocabulary: core.dictation.dictionary) }, dictionary: { core.dictation.dictionary }, send: { text in
                    if SpokenStop.everything(text) { self.stopEverythingNow(); return true }
                    let sent = chat.sendDictation(text)
                    if sent, chat.phase == .responding, !chat.isInterruptedByVoice { replies.sentByVoice(during: chat.runID) }
                    return sent
                }, capture: {
                    approvals.interruptReading()
                    if core.voiceEnabled { core.prepareVoice(); speech.prewarm() }
                    let answering = VoiceController.Capture.answering(approvals: approvals, tasks: core.backgroundTasks)
                    if answering == nil { chat.beginGlance() } else { chat.dropGlance() }
                    return answering
                }, interrupt: interrupt)
                voice.onCancel = { chat.dropGlance() }
                let pushToTalk = PushToTalkMonitor(voice: voice)
                let handsFree = HandsFreeController(voice: voice, replies: replies, settings: { core.handsFree }, approvalsIdle: { approvals.status == .idle },
                                                    chatIdle: { chat.phase == .idle }, canHear: canHear)
                let announcer = SpokenAnnouncer(replies: replies, enabled: { core.voiceReady }, taskResults: { core.speakTaskResults }, chatIdle: { chat.phase == .idle },
                                                voiceIdle: { voice.phase == .idle }, approvalsIdle: { approvals.status == .idle })
                self.announcer = announcer
                let notifier = TaskNotifier(tasks: core.backgroundTasks, approver: core.approver, enabled: { core.notifyTaskUpdates },
                                            notchOpen: { [weak self] in self?.manager?.isShowingTasks ?? false }, open: { [weak self] in self?.manager?.openTask($0) })
                notifier.start()
                self.notifier = notifier
                notifier.onReminder = { [weak self] in self?.manager?.openRoutines() }
                let pills = ReminderPills(center: core.proactive, store: core.routineStore)
                pills.start()
                core.onQuiesce { pills.stop() }
                core.fireReminders = { [weak self] due, now in ReminderFiring.fire(due, at: now, center: core.proactive, store: core.routineStore, pills: pills, notify: { due, now in Task { await notifier.remind(due, at: now) } }, openList: { self?.manager?.openRoutines() }) }
                core.proactive.onShown = { if let line = SpokenProactive.line(for: $0), core.speakProactive || SpokenProactive.isTimer($0) { announcer.say(line) } }
                core.backgroundTasks.onNotice = { announcer.enqueue($0); notifier.consider($0) }
                core.backgroundTasks.onStarted = { notifier.requestAccess() }
                let presence = SystemPresence()
                let ambient = AmbientListener(makeSource: { AmbientMic(audio: audio) }, settings: { core.handsFree }, problem: { core.voiceEnabled ? AmbientListener.microphoneProblem : String(localized: "Turn on Voice first.") },
                                              voiceIdle: { voice.phase == .idle }, speaking: { replies.isSpeaking || speech.isSpeaking }, speakerLevel: { speech.level },
                                              duck: { speech.duck($0) }, speakerMeasured: { speech.levelIsLoudness }, echoMode: { audio.echo }, away: { presence.reason })
                self.handsFree = handsFree
                handsFree.interrupt = interrupt
                chat.onStopLeftWork = { replies.announce(String(localized: "Say stop everything to stop the background tasks.")) }
                ambient.onBargeIn = { handsFree.bargedIn() }
                core.ambient = ambient
                pushToTalk.onTap = { handsFree.tapped() }
                pushToTalk.onPress = { core.warmForTurn(); if core.voiceReady { speech.prewarm() } }
                chat.onUserSend = { replies.cutOff(); handsFree.userSent() }
                chat.onInterrupt = { replies.cutOff() }
                replies.onIdle = { handsFree.finishedSpeaking(); announcer.flush() }
                watchReplies(of: chat, through: replies) { handsFree.chatBecameIdle(); announcer.flush() }
                let dictation = DictationController(settings: { core.dictationInEffect }, busy: {
                    (voice.phase != .idle && voice.phase != .notice) || replies.isSpeaking || speech.isSpeaking
                }, sensitive: { SensitiveApps.covers(bundleID: $0.bundleID, name: $0.appName, extra: core.settingsFile.value.sensitiveApps) },
                                                    makeEngine: { SpeechAnalyzerEngine(audio: audio, vocabulary: $0) }, notify: { voice.show($0) },
                                                    suggest: { words in core.dictationSuggestions = Array((core.dictationSuggestions + words.filter { !core.dictationSuggestions.contains($0) }).suffix(6)) })
                core.speakStep = { text in
                    guard core.voiceReady, !dictation.isRecording else { return }
                    _ = await speech.speak(text)
                }
                core.stopSpeakingStep = { speech.stop() }
                self.voice = voice
                self.pushToTalk = pushToTalk
                self.dictation = dictation
                core.onVoiceChange = { [unowned core] in
                    if core.dictationKeyTaken { RickLog.error("Dictation is off: its key, \(core.dictationKey?.label ?? ""), is also the key for talking to Rick.") }
                    pushToTalk.apply(enabled: core.voiceEnabled, key: core.voiceKey)
                    dictation.apply()
                    if !core.voiceEnabled { speech.unload(); replies.cutOff(); voice.cancel(); audio.coolDown() }
                    ambient.apply()
                }
                core.onVoiceChange?()
                let accessible = OSAllocatedUnfairLock(initialState: ComputerPermissions.cached.accessibility)
                NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
                    Task { @MainActor in
                        let granted = await ComputerPermissions.refreshed().accessibility
                        let was = accessible.withLock { let before = $0; $0 = granted; return before }
                        guard granted, !was else { return }
                        pushToTalk.reinstall()
                        dictation.reinstall()
                    }
                }
                let manager = NotchScreenManager()
                self.manager = manager
                if let meetingStore {
                    // The service reads settings from its own threads, so it gets a locked copy and nothing here hops to the main actor.
                    let settings = OSAllocatedUnfairLock(initialState: core.settingsFile.value)
                    let events = core.toolSystem.events
                    // Reading events must never raise the Calendar prompt, so events are read only once the person has allowed it.
                    let service = MeetingService(store: meetingStore, home: home, settings: { settings.withLock { $0 } }, calendar: {
                        guard SystemAccess.calendar.status == .allowed else { return [] }
                        let now = Date()
                        let found = (try? await events.events(from: now.addingTimeInterval(-3_600), to: now.addingTimeInterval(86_400))) ?? []
                        return found.map { UpcomingEvent(id: $0.id, title: $0.title, start: $0.start, end: $0.end, allDay: $0.allDay, location: $0.location, notes: $0.notes) }
                    }, summarize: { try await MeetingSummarizer.summarize($0) })
                    let controller = MeetingController(service: service, audio: audio)
                    controller.onOffer = { [weak manager] offer in if manager?.needsBanner ?? true { notifier.offer(offer) } }
                    controller.onWithdrawn = { notifier.withdraw($0) }
                    notifier.onMeetingAnswer = { [weak controller] id, record in if record { controller?.accept(id) } else { controller?.decline(id) } }
                    core.onMeetingsChange = { [unowned core] in
                        let latest = core.settingsFile.value
                        settings.withLock { $0 = latest }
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
                if let launchSpan {
                    let ready = Int(-Self.processStart.timeIntervalSinceNow * 1_000)
                    Perf.end(launchSpan, "since_process_start_ms=\(ready)")
                    RickLog.info("launch ready \(ready) ms")
                    self.launchSpan = nil
                }
                afterLaunch.begin()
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
                proactive.start()
                Task { await LegacyTimelineOffer.present(home: home, center: proactive) }
                let promises = PromiseWatcher(center: proactive, routines: core.routineStore, isOn: { [unowned core] in core.settingsFile.value.proactive.enabled && core.settingsFile.value.proactive.promises },
                                              openRoutines: { [weak manager] in manager?.openRoutines() })
                let sideChats = SideChatOffer(center: proactive, sessions: chat.sessions, tasks: core.taskStore, isOn: { [unowned core] in core.settingsFile.value.proactive.enabled && core.settingsFile.value.proactive.sideChats },
                                              move: { [weak chat] topic, keywords, chatID in await chat?.moveTopic(topic, keywords: keywords, from: chatID) })
                chat.onUserWords = { [weak promises] words, chatID in
                    promises?.considerChat(words: words, chatID: chatID)
                    Task { await sideChats.consider(words: words, chatID: chatID) }
                }
                if let meetings = core.meetings {
                    meetings.onFinished = { [weak promises, weak meetings] id in
                        Task {
                            guard let store = meetings?.store, let record = try? await store.record(id: id), record.state == .done, let items = try? await store.actionItems(meeting: id) else { return }
                            await promises?.considerMeeting(id: id, title: record.title, ended: record.ended, items: items)
                        }
                    }
                }
                core.onQuiesce { promises.stop() }
                let followUps = FollowUps(center: proactive, tasks: core.taskStore,
                                          open: { [weak chat, weak manager] target in
                                              switch target {
                                              case .mail(let url): NSWorkspace.shared.open(url)
                                              case .composer(let text): manager?.openChat(); chat?.startConversation(asking: text)
                                              }
                                          })
                followUps.start()
                core.followUpResumed = { [weak followUps] id, note in followUps?.expect(task: id, note: note) }
                core.onQuiesce { followUps.stop() }
                // Each source starts only when its switch is on; with all of them off the service only waits. Nothing below needs it, so it opens beside the engine and Spotlight start.
                let meetingsStore = meetingStore, settingsFile = core.settingsFile
                Task {
                    let opened = await Perf.measure(.launchSources) { await SourcesLive.start(core: core, home: home, meetings: meetingsStore) }
                    guard let personal = opened else { return }
                    let habits = HabitSuggester(center: proactive, sources: personal, routines: core.routineStore, isOn: { settingsFile.value.sources.habits })
                    habits.start()
                    core.onQuiesce { habits.stop() }
                }
                watchSpeaking(of: speech) { manager.isSpeaking = $0 }
                let companion = CursorCompanion()
                Board.shared.onPoint = { companion.fly(to: $0) }
                let companionWatch = Task {
                    for await state in Observations({ CompanionState.resolve(voiceReady: core.voiceReady && core.cursorCompanion, voice: voice.phase, responding: chat.phase == .responding, spokenTurn: chat.lastTurnWasSpoken, speaking: speech.isSpeaking) }) { companion.show(state) }
                }
                core.onQuiesce { companionWatch.cancel(); Board.shared.onPoint = nil; companion.show(nil) }
                let engine = try AppEngine(core: core, policy: await peers)
                self.engine = engine
                do {
                    try await engine.start()
                    Task.detached(priority: .utility) {
                        CommandLineTool.installAndExposeOnPath()
                        await LoginItem.ensureRegistered()
                    }
                } catch let error as EngineError where error.message == EngineServer.alreadyRunning {
                    Self.requestQuit()
                    return
                } catch {
                    RickLog.error("The engine socket did not start: \(error.localizedDescription)")
                }
                let spotlight = SpotlightSync(sessions: sessions, memory: memory, routines: core.routineStore)
                let handoff = ChatHandoff()
                self.handoff = handoff
                handoff.follow(chat, in: manager)
                core.onQuiesce { await spotlight.stop(); handoff.stop() }
                Task.detached(priority: .utility) { await spotlight.start() }
                let appIndexing = Task {
                    await afterLaunch.ready()
                    await core.appConnector.reload()
                    for await maps in Observations({ core.appConnector.maps }) { await spotlight.appsChanged(maps) }
                }
                core.onQuiesce { appIndexing.cancel() }
                RickRuntime.shared.publish(.init(core: core, engine: engine.engine, chat: chat, manager: manager, spotlight: spotlight, stopEverything: { [weak self] in await self?.stopEverything() }))
                await presentSetupIfFirstRun(core: core, sessions: sessions)
            } catch {
                RickLog.error("Rick could not start: \(error.localizedDescription)")
                let alert = NSAlert()
                alert.messageText = String(localized: "Rick couldn’t start")
                alert.informativeText = String(localized: "Quit Rick and open it again. If this keeps happening, the details below say what went wrong.\n\n\(error.localizedDescription)")
                alert.runModal()
            }
        }
    }
    /// When this process started, from the kernel, so launch time counts what ran before the app's own code.
    private static let processStart: Date = {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var query: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&query, UInt32(query.count), &info, &size, nil, 0) == 0 else { return Date() }
        let started = info.kp_proc.p_un.__p_starttime
        return Date(timeIntervalSince1970: TimeInterval(started.tv_sec) + TimeInterval(started.tv_usec) / 1e6)
    }()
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
    func application(_ application: NSApplication, continue userActivity: NSUserActivity, restorationHandler: @escaping ([any NSUserActivityRestoring]) -> Void) -> Bool {
        guard let link = DeepLink(activity: userActivity) else { return false }
        Task { await link.show() }
        return true
    }
    @objc fileprivate func openRick() { manager?.openChat() }
    @objc fileprivate func openSettings() { manager?.openSettings() }
    @objc fileprivate func setUpRick() { OnboardingLauncher.shared.show() }
    @objc fileprivate func showRickHow() { if let core { DemoSession.shared.toggle(core: core) } }

    func menuNeedsUpdate(_ menu: NSMenu) {
        freeModeItem?.isHidden = core?.approver.sessionPass != .granted
        demoItem?.title = DemoSession.shared.isRecording ? String(localized: "Stop Showing Rick") : String(localized: "Show Rick How…")
    }

    /// A fresh install opens setup. Anyone already using Rick is marked finished, so deleting their chats later does not bring it back.
    private func presentSetupIfFirstRun(core: RickCore, sessions: SessionManager) async {
        OnboardingLauncher.shared.attach { [weak self] in self?.manager?.openOnboarding() }
        // An unreadable history is unknown, not empty: decide next launch rather than show setup or mark it finished.
        guard let recent = try? await sessions.segments(limit: 1) else { return }
        let hasSessions = !recent.items.isEmpty
        if OnboardingPolicy.shouldShow(settings: core.settingsFile.value, hasKey: !core.keyedProviders.isEmpty, hasSessions: hasSessions) {
            OnboardingLauncher.shared.show()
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

    /// Quits from code that runs inside a main-queue block, such as a main-actor task. `terminate` called there starts a `.terminateLater` wait that never lets main-actor work run, so it is posted as a run-loop source instead.
    static func requestQuit() { RunLoop.main.perform { MainActor.assumeIsolated { NSApp.terminate(nil) } } }
    @objc private func endFreeMode() { core?.approver.endSessionPass() }
    @objc fileprivate func stopEverythingNow() { Task { await stopEverything() } }

    /// Ends all of Rick's activity: the chat reply, speech, tasks, agents, tool servers, the browser, stay-awake and a meeting being recorded.
    /// Safe when idle, and a second call while one runs does nothing.
    func stopEverything() async {
        guard let chat, !stopping else { return }
        stopping = true
        defer { stopping = false }
        chat.stop()
        voice?.cancel()
        announcer?.clear()
        handsFree?.userSent()
        dictation?.cancel()
        WalkthroughRunner.stopActive()
        DemoSession.shared.cancel()
        let engineStop = Task { [engine] in await engine?.stopAll() }
        chat.core.approvals.cancelAll()
        chat.core.approver.endSessionPass()
        chat.core.proactive.clearPending()
        chat.core.skillReviewer.cancel()
        let (meeting, mcp, tools) = (meetingService, chat.core.mcp, chat.core.toolSystem)
        await bounded(by: Self.stopStepDeadline, fallback: ()) { await meeting?.stopRecording() }
        await bounded(by: Self.stopStepDeadline, fallback: ()) { await mcp.closeAll() }
        await bounded(by: Self.stopStepDeadline, fallback: ()) { await tools.closeBrowsers() }
        Board.shared.clear()
        voice?.show(String(localized: "Stopped everything"))
        await bounded(by: Self.stopStepDeadline, fallback: ()) { await engineStop.value }
    }

    /// Longest one step of Stop Everything waits, so a hung tool server or browser cannot leave the next stop refused.
    private static let stopStepDeadline: Duration = .seconds(3)
    /// Longest a quit waits for shutdown before the app goes anyway.
    private static let quitDeadline: Duration = .seconds(5)

    /// Creates the home folders off the main actor, which `Perf.measure` would otherwise run them on.
    @concurrent private static func prepared(_ home: RickHome) async throws { try home.prepare() }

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
        case .wait: return .terminateLater
        case .shutDown:
            // Cancelling and terminating again would answer a quit Apple event with "User canceled (-128)", so the reply is held until shutdown ends. The nested loop of `.terminateLater` runs main-actor work only when `terminate` came from a run-loop source, never from inside a main-queue block: see `requestQuit`.
            chat.interrupt()
            chat.core.approvals.cancelAll()
            voice?.cancel()
            pushToTalk?.apply(enabled: false, key: .option)
            stopHotKey?.unregister()
            let (engine, meetingService, manager) = (engine, meetingService, manager)
            Task {
                let began = ContinuousClock.now
                let durable = await Self.runQuitSteps(within: Self.quitDeadline, [
                    ("pending response", { await chat.finishPendingResponse() }),
                    ("close segment", { try? await chat.sessions.closeCurrentSegment() }),
                    ("history", { await chat.sessions.flushHistory() })
                ])
                let teardown: [(name: String, run: @Sendable () async -> Void)] = [
                    ("engine", { await engine?.stop() }),
                    ("meetings", { await meetingService?.stop() }),
                    ("mcp", { await chat.core.mcp.closeAll() }),
                    ("browser", { await chat.core.toolSystem.closeBrowsers() }),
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
                for _ in 0..<quitGate.shutdownEnded() { NSApp.reply(toApplicationShouldTerminate: true) }
            }
            return .terminateLater
        }
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

/// The first quit request starts shutdown and its reply is held until it ends. A request during shutdown is held too, and answered when shutdown ends: cancelling it would answer a quit Apple event with -128 and refuse a logout. One after it goes through.
struct QuitGate {
    enum Verdict { case shutDown, wait, proceed }
    private enum Phase { case idle, shuttingDown, readyToQuit }
    private var phase = Phase.idle
    private var waiting = 0

    mutating func request() -> Verdict {
        switch phase {
        case .idle: phase = .shuttingDown; return .shutDown
        case .shuttingDown: waiting += 1; return .wait
        case .readyToQuit: return .proceed
        }
    }
    /// How many held requests to answer: the first and every one that came during shutdown.
    mutating func shutdownEnded() -> Int { phase = .readyToQuit; return 1 + waiting }
}

/// The one point where work that nothing waits for starts: once the notch is up and the launch has had a moment to settle, so none of it competes with the first paint or the first answer.
@MainActor
final class AfterLaunch {
    /// How long after the notch is up the deferred work starts. Measured: no.
    static let settle = Duration.seconds(2)
    private var jobs: [@MainActor () -> Void] = []
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var isReady = false

    /// Runs `job` once the launch has settled, or now when it already has. Jobs start their own tasks, so one slow job holds up none.
    func run(_ job: @escaping @MainActor () -> Void) {
        if isReady { job() } else { jobs.append(job) }
    }

    /// Returns once the launch has settled.
    func ready() async {
        if isReady { return }
        await withCheckedContinuation { waiting.append($0) }
    }

    /// The notch is up: the settle starts.
    func begin() {
        Task { [self] in
            try? await Task.sleep(for: Self.settle)
            isReady = true
            let due = jobs
            jobs = []
            for job in due { job() }
            for waiter in waiting { waiter.resume() }
            waiting = []
        }
    }
}
