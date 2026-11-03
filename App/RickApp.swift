import AppKit
import AVFoundation
import Speech
import SwiftUI
import RHome
import RStore
import RChat
import REngine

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
                    Button("Open Chat") { delegate.openRick() }
                    Button("Check Computer Access…") { delegate.checkComputerAccess() }
                }
            }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    @Published private(set) var core: RickCore?
    private var manager: NotchScreenManager?
    private var chat: ChatStore?
    private var voice: VoiceController?
    private var pushToTalk: PushToTalkMonitor?
    /// Where background task notices are spoken, through `BackgroundTasks.onNotice`.
    private var announcer: SpokenAnnouncer?
    private var item: NSStatusItem?
    private var engine: AppEngine?
    /// True once the engine, Keychain, probes, voice and file index have been started. XCTest hosts this app and must never start them.
    private(set) static var startedServices = false
    /// The mark's share of the menu bar's height: the dots span most of their square, so it matches the system icons beside it.
    private static let menuBarMarkShare: CGFloat = 0.8

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !TestRun.isActive else { return }
        guard !Self.olderInstanceRunning else { NSApp.terminate(nil); return }
        Self.startedServices = true
        ScreenContextMonitor.shared.start()
        NSApp.setActivationPolicy(.accessory)
        let status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.button?.image = .rickMark(side: NSStatusBar.system.thickness * Self.menuBarMarkShare)
        status.button?.setAccessibilityLabel("Rick")
        let menu = NSMenu()
        menu.addItem(withTitle: "Open Rick", action: #selector(openRick), keyEquivalent: "")
        menu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Rick", action: #selector(quit), keyEquivalent: "q")
        for entry in menu.items { entry.target = self }
        status.menu = menu; item = status
        Task {
            do {
                let home = RickHome.resolved()
                try home.prepare()
                RickLog.use(file: home.logFile)
                let database = try await RickMigration.run(home: home)
                let core = RickCore(database: database, home: home)
                let attachments = AttachmentStore(directory: home.attachments)
                // A database Rick fell back to is not the one ~/.rick/history may describe.
                let history = database.isLegacyFallback ? nil : HistoryMirror(database: database, home: home)
                let sessions = SessionManager(database: database, attachments: attachments, history: history)
                Task.detached(priority: .utility) {
                    do { try await attachments.moveInlineImages(from: database) }
                    catch { RickLog.error("Could not move saved images out of the database: \(error.localizedDescription)") }
                    await history?.reconcile()
                }
                core.onSessionGapChange = { minutes in Task { await sessions.setIdleGap(Double(minutes) * 60) } }
                try await core.load()
                self.core = core
                try await sessions.recoverOrphanedSegments()
                let chat = ChatStore(core: core, sessions: sessions)
                self.chat = chat
                let speech = NeuralSpeechOutput(model: core.voiceModel, enabled: { core.naturalVoiceEnabled })
                let canHear = { core.voiceEnabled && AVCaptureDevice.authorizationStatus(for: .audio) == .authorized && SpeechTranscriber.isAvailable }
                let approvals = VoiceApprovals(approver: core.approver, speech: speech, canHear: canHear,
                                         micFree: { [weak self] in (self?.voice?.phase ?? .idle) == .idle }, keyLabel: { core.voiceKey.label })
                let replies = SpokenReplies(speech: speech, enabled: { core.voiceEnabled && approvals.status == .idle }, progress: { core.spokenProgress })
                approvals.start()
                core.voiceApprovals = approvals
                chat.onVoiceRun = { replies.sentByVoice(during: $0) }
                chat.onReplyEvent = { replies.feed(run: $0, event: $1) }
                let voice = VoiceController(send: { text in
                    let sent = chat.sendDictation(text)
                    if sent, chat.phase == .responding { replies.sentByVoice(during: chat.runID) }
                    return sent
                }, capture: {
                    replies.cutOff()
                    approvals.interruptReading()
                    return .answering(approvals: approvals, tasks: core.backgroundTasks)
                })
                let pushToTalk = PushToTalkMonitor(voice: voice)
                let handsFree = HandsFreeController(voice: voice, replies: replies, settings: { core.handsFree }, approvalsIdle: { approvals.status == .idle },
                                                    chatIdle: { chat.phase == .idle }, canHear: canHear)
                let announcer = SpokenAnnouncer(replies: replies, enabled: { core.voiceEnabled && core.speakTaskResults }, chatIdle: { chat.phase == .idle },
                                                voiceIdle: { voice.phase == .idle }, approvalsIdle: { approvals.status == .idle })
                self.announcer = announcer
                core.backgroundTasks.onNotice = { announcer.enqueue($0) }
                pushToTalk.onTap = { handsFree.tapped() }
                chat.onUserSend = { replies.cutOff(); handsFree.userSent() }
                replies.onIdle = { handsFree.finishedSpeaking(); announcer.flush() }
                watchReplies(of: chat, through: replies) { handsFree.chatBecameIdle(); announcer.flush() }
                self.voice = voice
                self.pushToTalk = pushToTalk
                core.onVoiceChange = { [unowned core] in
                    pushToTalk.apply(enabled: core.voiceEnabled, key: core.voiceKey)
                    if !core.voiceEnabled { speech.unload(); replies.cutOff(); voice.cancel() }
                }
                core.onVoiceChange?()
                let manager = NotchScreenManager()
                self.manager = manager
                manager.start(core: core, chat: chat, voice: voice)
                manager.speechLevel = { speech.level }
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
                } catch {
                    RickLog.error("The engine socket did not start: \(error.localizedDescription)")
                }
            } catch {
                let alert = NSAlert()
                alert.messageText = "Rick couldn’t start"
                alert.informativeText = error.localizedDescription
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
    @objc fileprivate func openRick() { manager?.openChat() }
    @objc fileprivate func openSettings() { manager?.openSettings() }
    fileprivate func checkComputerAccess() {
        Task {
            let result = await ComputerDriverDiagnostics.check()
            let alert = NSAlert()
            alert.messageText = "Computer access"
            alert.informativeText = result
            alert.runModal()
        }
    }
    @objc private func quit() { NSApp.terminate(nil) }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let chat else { return .terminateNow }
        chat.interrupt()
        chat.core.approvals.cancelAll()
        voice?.cancel()
        pushToTalk?.apply(enabled: false, key: .option)
        Task {
            await engine?.stop()
            await chat.finishPendingResponse()
            await chat.core.mcp.closeAll()
            await chat.core.toolSystem.browser?.close()
            try? await chat.sessions.closeCurrentSegment()
            await chat.sessions.flushHistory()
            manager?.stop()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}
