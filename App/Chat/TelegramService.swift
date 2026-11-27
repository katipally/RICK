import AppKit
import CoreGraphics
import Observation
import RChat
import RCore
import REngine
import RHome
import RStore
import RTools

/// Rick on Telegram. The owner pastes a bot token, sends the bot the code Rick shows and confirms the account on the Mac; Rick then answers only that chat as the notch would: same tools, same approvals, only the medium differs.
/// Rick Keeper holds the token and talks to Telegram; this service takes its updates through `KeeperHub` and sends everything back as pushes.
@MainActor @Observable
final class TelegramService {
    enum Status: Equatable {
        case off, keeperDown, connecting, pairing(code: String, until: Date), confirming(TelegramUser), pairingEnded(TelegramPairing.Ending), connected, offline, conflict, revoked
    }

    /// What the keeper downloaded for one update: paths under the inbox, or why it could not.
    struct Inbound {
        var voice: String?, file: String?, name: String?, failure: String?
    }

    private(set) var status = Status.off
    /// The last thing that went wrong in words for Settings, or nil.
    private(set) var problem: String?
    let config: ConfigFile<TelegramConfig>

    @ObservationIgnored private let core: RickCore
    @ObservationIgnored private let chat: ChatStore
    @ObservationIgnored private let images: AttachmentStore
    @ObservationIgnored private let http: TelegramHTTP
    @ObservationIgnored private let keychain: Keychain
    @ObservationIgnored let hub: KeeperHub
    @ObservationIgnored private var approvals: TelegramApprovals?
    @ObservationIgnored private var outbox: Task<Void, Never>?
    @ObservationIgnored private var typing: Task<Void, Never>?
    @ObservationIgnored private var pairing = TelegramPairing()
    @ObservationIgnored private var expiry: Task<Void, Never>?
    @ObservationIgnored private var held: String?
    @ObservationIgnored private var quiet = false
    @ObservationIgnored private var countdown: (message: Int, cancelled: Bool)?
    @ObservationIgnored private var locked = false
    @ObservationIgnored private var stopped = false
    @ObservationIgnored private var observers: [any NSObjectProtocol] = []
    /// Ends all of Rick's activity; the app supplies it.
    @ObservationIgnored var stopEverything: () -> Void = {}
    @ObservationIgnored var idleSeconds: () -> TimeInterval = { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!) }
    @ObservationIgnored var notchOpen: () -> Bool = { false }
    @ObservationIgnored var now: () -> Date = { .now }

    init(core: RickCore, chat: ChatStore, attachments: AttachmentStore, hub: KeeperHub, http: @escaping TelegramHTTP = TelegramClient.live, keychain: Keychain = TelegramConfig.keychain) {
        self.core = core; self.chat = chat; images = attachments; self.hub = hub; self.http = http; self.keychain = keychain
        config = ConfigFile(url: core.home.telegram, fallback: TelegramConfig(), decode: { try JSONDecoder().decode(TelegramConfig.self, from: $0) }, encode: { try JSONEncoder().encode($0) })
    }

    var isPaired: Bool { config.value.isPaired }
    var isAway: Bool { TelegramPresence.isAway(idle: idleSeconds(), locked: locked, notchOpen: notchOpen()) }
    /// The next update the app has not handled, which the keeper resumes from after an attach.
    var offset: Int? { config.value.offset }
    private var canSend: Bool { isPaired && !stopped && core.settingsFile.value.telegramEnabled }
    private var inbox: URL { core.home.run.appendingPathComponent("inbox", isDirectory: true).resolvingSymlinksInPath() }

    // MARK: lifecycle

    func start() {
        stopped = false
        config.start()
        hub.telegram = self
        hub.onChange = { [weak self] in self?.refresh() }
        chat.onRemoteReply = { [weak self] in self?.deliver($0) }
        core.cancelWindow.onChange = { [weak self] in self?.countdownChanged($0) }
        let approvals = TelegramApprovals(approver: core.approver, owner: { [weak self] in self?.carries($0) ?? false },
                                          send: { [weak self] text, buttons in await self?.send(text, buttons: buttons) },
                                          edit: { [weak self] id, text in await self?.edit(id, text) })
        approvals.start()
        self.approvals = approvals
        observers = [
            DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in Task { @MainActor in self?.locked = true } },
            DistributedNotificationCenter.default().addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in Task { @MainActor in self?.locked = false } }
        ]
        if core.settingsFile.value.telegramEnabled { openPairing() } else { refresh() }
    }

    /// Checks the token with Telegram, hands it to the keeper, turns the channel on and shows a pairing code.
    func save(token raw: String) async throws {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard token.wholeMatch(of: /\d{5,}:[A-Za-z0-9_-]{20,}/) != nil else { throw TelegramError.api(code: 401, description: "That does not look like a bot token. BotFather sends it as 123456:ABC...", retryAfter: nil) }
        let probe = TelegramClient(token: token, http: http)
        let me = try await probe.getMe()
        try await probe.deleteWebhook()
        try config.update { $0 = TelegramConfig(); $0.botUsername = me.username }
        try core.settingsFile.update { $0.telegramEnabled = true }
        try? keychain.delete(TelegramConfig.tokenAccount)
        hub.push(.token(token))
        await KeeperControl.ensureRegistered()
        openPairing()
    }

    /// Forgets the paired person, so nobody is heard until a new code is sent and confirmed, and shows that new code.
    func unpair() async {
        outbox?.cancel()
        try? config.update { $0.ownerID = nil; $0.chatID = nil; $0.ownerName = nil; $0.offset = nil }
        openPairing()
    }

    /// A new code, after the last one expired, was burned by wrong tries or its sender was declined.
    func newCode() { openPairing() }

    /// The person accepted the account that sent the code: only now is its chat stored as paired.
    func acceptPairing() throws {
        guard case .confirming(let user, let chatID) = pairing.phase else { return }
        try config.update { $0.ownerID = user.id; $0.chatID = chatID; $0.ownerName = user.username ?? (user.displayName.isEmpty ? nil : user.displayName) }
        pairing.cancel()
        refresh()
        say("Paired with Rick on \(Host.current().localizedName ?? "this Mac").")
    }

    func declinePairing() {
        pairing.decline()
        refresh()
    }

    /// Takes the token out of the keeper and stops it. The keeper is given a moment to confirm before it is unregistered.
    func disable() async {
        let forgotten = hub.push(.token(nil))
        pairing.cancel()
        expiry?.cancel()
        try? core.settingsFile.update { $0.telegramEnabled = false }
        try? keychain.delete(TelegramConfig.tokenAccount)
        refresh()
        if hub.isLinked { _ = await hub.completion(of: forgotten, within: .seconds(5)) }
        await KeeperControl.unregister()
    }

    private func openPairing() {
        if isPaired { pairing.cancel() } else { pairing.begin(now: now()) }
        armExpiry()
        refresh()
    }

    /// Ends the code, or the account waiting to be confirmed, at its deadline.
    private func armExpiry() {
        expiry?.cancel()
        guard let end = pairing.deadline else { return }
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(0, end.timeIntervalSinceNow)))
            guard !Task.isCancelled, let self else { return }
            // The timer is for this deadline alone, so it expires it even if the clock woke a moment early.
            pairing.expire(now: end)
            refresh()
        }
    }

    /// A keeper that attaches while Telegram is off is told to forget its token.
    func keeperAttached() {
        if !core.settingsFile.value.telegramEnabled { hub.push(.token(nil)) }
    }

    /// Ends everything running without touching settings, so a data wipe is not undone by a late offset write. `start` begins again.
    func stop() async {
        stopped = true
        observers.forEach { DistributedNotificationCenter.default().removeObserver($0) }
        observers = []
        chat.onRemoteReply = nil
        core.cancelWindow.onChange = nil
        outbox?.cancel()
        typing?.cancel()
        expiry?.cancel()
        hub.onChange = {}
        hub.stop()
        approvals = nil
        pairing.cancel()
        refresh()
    }

    /// Takes one update the keeper polled. The offset is saved before the keeper is told it was accepted, so an update the keeper stopped waiting on is never lost or run twice.
    func keeperUpdate(_ update: TelegramUpdate, inbound: Inbound) async throws -> KeeperReply {
        guard !stopped else { throw EngineError(.unavailable, "Rick is shutting down.") }
        defer { clearInbox(inbound) }
        if let offset = config.value.offset, update.updateId < offset { return .duplicate }
        await handle(update, inbound: inbound)
        guard !stopped else { throw EngineError(.unavailable, "Rick is shutting down.") }
        do { try config.update { $0.offset = update.updateId + 1 } } catch { RickLog.error("Could not save the Telegram offset: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]") }
        return .accepted
    }

    private func refresh() {
        (status, problem) = derive()
    }

    private func derive() -> (Status, String?) {
        guard !stopped, core.settingsFile.value.telegramEnabled else { return (.off, nil) }
        guard let poll = hub.status?.poll else { return (.keeperDown, nil) }
        switch poll {
        case .connected:
            guard !isPaired else { return (.connected, nil) }
            switch pairing.phase {
            case .waiting(let code, let until): return (.pairing(code: code, until: until), nil)
            case .confirming(let user, _): return (.confirming(user), nil)
            case .ended(let ending): return (.pairingEnded(ending), nil)
            case .off: return (.pairingEnded(.expired), nil)
            }
        case .offline: return (.offline, nil)
        case .conflict: return (.conflict, "Another program is reading this bot's messages. Rick keeps trying.")
        case .unauthorized: return (.revoked, "Telegram refused the token. Paste a new one.")
        case .off: return (.connecting, nil)
        }
    }

    private func clearInbox(_ inbound: Inbound) {
        for url in [inbound.voice, inbound.file].compactMap(inboxFile) {
            try? FileManager.default.removeItem(at: url)
            let folder = url.deletingLastPathComponent()
            if folder.deletingLastPathComponent() == inbox { try? FileManager.default.removeItem(at: folder) }
        }
    }

    /// The file at `path` when it is inside the inbox. The app reads and deletes nothing else on the keeper's word.
    private func inboxFile(_ path: String?) -> URL? {
        guard let url = path.map({ URL(fileURLWithPath: $0).resolvingSymlinksInPath() }), url.path.hasPrefix(inbox.path + "/") else { return nil }
        return url
    }

    // MARK: inbound

    func handle(_ update: TelegramUpdate, inbound: Inbound = Inbound()) async {
        if let press = update.callbackQuery { return await pressed(press) }
        guard let message = update.message else { return }
        switch pairing.judge(message, config: config.value, now: now()) {
        case .ignore: refresh()
        case .candidate:
            armExpiry()
            refresh()
            hub.push(.send(chat: message.chat.id, text: "Code accepted. Confirm this account on your Mac to finish pairing.", buttons: nil, wantsID: false))
        case .owner:
            await owner(message, inbound)
        }
    }

    private func owner(_ message: TelegramMessage, _ inbound: Inbound) async {
        let text = (message.text ?? message.caption ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let route = TelegramRoute.of(text, countdownOpen: countdown != nil, approvalWaiting: approvals?.waitingID != nil)
        switch route {
        case .cancelCountdown: core.cancelWindow.cancel()
        case .answerApproval: if approvals?.heard(text) != true { await forward(message, text, inbound) }
        case .stopEverything:
            quiet = true
            stopEverything()
            say("Stopped.")
        case .status: say(statusLine())
        case .message: await forward(message, text, inbound)
        }
    }

    private func forward(_ message: TelegramMessage, _ typed: String, _ inbound: Inbound) async {
        var text = typed
        if message.voice != nil, text.isEmpty {
            guard let heard = await transcript(of: inbound) else { return }
            text = heard
        }
        // Someone else's words, forwarded: an address in them is not one the owner named.
        if message.forwardOrigin != nil, !text.isEmpty { text = QuotedText.marker + text }
        if let waiting = held, text.lowercased() == "go" {
            held = nil
            return await run(waiting, attachments: [])
        }
        if TelegramText.isStale(message, now: now()) {
            held = text
            return say("\u{201C}\(text.prefix(300))\u{201D}\nThat is from a while ago. Reply go to run it.")
        }
        let attachments = await attachments(of: message, inbound)
        guard !text.isEmpty || !attachments.isEmpty else { return }
        await run(text.isEmpty ? "Here is a file." : text, attachments: attachments)
    }

    private func run(_ text: String, attachments: [Attachment]) async {
        quiet = false
        guard chat.receiveRemote(text: text, attachments: attachments) else {
            if chat.phase != .responding { say(chat.errorText ?? "Rick could not take that right now.") }
            return
        }
        keepTyping()
    }

    /// What a voice note says, heard on this Mac, or nil after saying why it could not be.
    private func transcript(of inbound: Inbound) async -> String? {
        guard let url = inboxFile(inbound.voice), inbound.failure == nil else {
            say("I could not read that voice note.")
            return nil
        }
        do {
            let ogg = try await Task.detached { try Data(contentsOf: url) }.value
            let heard = try await VoiceNoteTranscriber.transcribe(ogg, locale: .current)
            let text = DictionaryCorrector.correct(heard, using: core.voiceDictionary)
            if !text.isEmpty { return text }
            say("I could not hear anything in that voice note.")
        } catch let error as VoiceError {
            say(error.localizedDescription)
        } catch {
            RickLog.error("Telegram voice note failed: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]")
            say("I could not read that voice note.")
        }
        return nil
    }

    /// The largest photo, or a document, as something the turn can read. A file that cannot be read says so.
    private func attachments(of message: TelegramMessage, _ inbound: Inbound) async -> [Attachment] {
        guard let file = message.photo?.last ?? message.document else { return [] }
        let name = (inbound.name ?? file.fileName).map { ($0 as NSString).lastPathComponent } ?? "photo.jpg"
        if let url = inboxFile(inbound.file), inbound.failure == nil,
           let loaded = await AttachmentLoader.loadOffMain(url: url, characters: MentionCategories.characters(contextTokens: core.contextSize)) { return [loaded] }
        say("I could not read \(name).")
        return []
    }

    private func pressed(_ press: TelegramCallback) async {
        guard TelegramPairing.owns(press, config: config.value), let data = press.data else { return }
        var note: String?
        if data == "w:stop" {
            countdown?.cancelled = true
            core.cancelWindow.cancel()
            note = "Cancelled."
        } else { note = approvals?.pressed(data) }
        hub.push(.answerCallback(id: press.id, text: note))
    }

    private func statusLine() -> String {
        let running = core.backgroundTasks.items.filter(\.isActive)
        let tasks = running.isEmpty ? "No background tasks." : running.prefix(5).map { "- \($0.title)" }.joined(separator: "\n")
        return (chat.phase == .responding ? "Working on your last message.\n" : "Idle.\n") + tasks
    }

    // MARK: outbound

    /// Sends in order, so a message that waits for its id never lets a later one overtake it.
    private func enqueue(_ work: @escaping @MainActor () async -> Void) {
        let previous = outbox
        outbox = Task { await previous?.value; await work() }
    }

    func say(_ text: String) { enqueue { [self] in push(text) } }

    private func push(_ text: String) {
        guard let chatID = config.value.chatID else { return }
        for piece in TelegramText.chunks(text) { hub.push(.send(chat: chatID, text: piece, buttons: nil, wantsID: false)) }
    }

    /// One message, or nil when it could not go or the keeper did not confirm it in time.
    private func send(_ text: String, buttons: [ChatButton] = []) async -> Int? {
        guard let chatID = config.value.chatID else { return nil }
        return await hub.sendAwaitingID(chat: chatID, text: text, buttons: buttons)
    }

    private func edit(_ id: Int, _ text: String) {
        guard let chatID = config.value.chatID else { return }
        hub.push(.edit(chat: chatID, id: id, text: text))
    }

    /// Typing lasts about five seconds, so it is renewed every four for as long as the reply runs. A keeper that is not linked would only replay stale ones later.
    private func keepTyping() {
        guard typing == nil else { return }
        typing = Task { [weak self] in
            while let self, !Task.isCancelled, chat.phase == .responding {
                if hub.isLinked, let chatID = config.value.chatID { hub.push(.typing(chat: chatID)) }
                try? await Task.sleep(for: .seconds(4))
            }
            self?.typing = nil
        }
    }

    private func deliver(_ reply: ChatStore.RemoteReply) {
        if let id = reply.conversation { try? config.update { $0.remember(conversation: id) } }
        let silent = quiet && reply.text.isEmpty
        quiet = false
        enqueue { [self] in
            for image in reply.images { await sendPhoto(image) }
            guard !silent else { return }
            let text = reply.text.isEmpty ? (reply.failure ?? (reply.images.isEmpty ? "Done." : "")) : reply.text
            push(text)
        }
    }

    /// The picture goes to the outbox folder and is pushed by path; the keeper deletes it after sending.
    private func sendPhoto(_ image: ImageSource) async {
        guard let chatID = config.value.chatID, let data = images.data(for: image) ?? Data(base64Encoded: image.base64Data) else { return }
        let extensionName = String(image.mediaType.split(separator: "/").last?.filter { $0.isLetter || $0.isNumber } ?? "png")
        let folder = core.home.run.appendingPathComponent("outbox", isDirectory: true)
        let file = folder.appendingPathComponent(UUID().uuidString + "." + extensionName)
        do {
            try await Task.detached {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try data.write(to: file, options: .atomic)
            }.value
        } catch { return RickLog.error("Telegram photo could not be staged: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]") }
        hub.push(.photo(chat: chatID, path: file.path, mediaType: image.mediaType))
    }

    // MARK: cancel window and approvals

    private func countdownChanged(_ pending: CancelWindow.Pending?) {
        guard config.value.isPaired else { return }
        if let pending, pending.channel == .telegram {
            let seconds = Int(TurnChannel.telegram.cancelWindow?.components.seconds ?? 12)
            enqueue { [self] in
                let id = await send("\(pending.headline) in \(seconds)s", buttons: [ChatButton(label: "Stop", data: "w:stop")])
                countdown = id.map { ($0, false) }
            }
        } else if pending == nil, let shown = countdown {
            countdown = nil
            enqueue { [self] in edit(shown.message, shown.cancelled ? "Cancelled." : "Done.") }
        }
    }

    /// Whether an approval belongs on the phone: it came from a phone turn, or from a task while the owner is away.
    private func carries(_ request: ApprovalRequest) -> Bool {
        canSend && (request.channel == .telegram || (request.caller == "task" && isAway))
    }

    // MARK: tasks and nudges

    /// A task result, question or approval goes to the phone when a phone message started the task or the owner is away. One message per notice.
    func consider(_ notice: BackgroundNotice) {
        guard canSend else { return }
        let line: String
        switch notice.kind {
        case .finished(let ok, let summary): line = "\(ok ? "Done" : "Failed"): \(notice.title)\n\(summary)"
        case .question(let question, let options): line = "\(notice.title) needs you: \(question)" + (options.isEmpty ? "" : "\nOptions: " + options.joined(separator: ", "))
        case .progress: return
        }
        Task {
            let conversation = try? await core.taskStore.task(notice.taskID)?.conversation
            guard conversation.map(config.value.conversations.contains) == true || isAway else { return }
            say(line)
        }
    }

    /// A proactive suggestion goes to the phone only while the owner is away, three a day.
    func nudge(_ line: String) {
        guard isPaired, isAway else { return }
        let day = Date.now.formatted(.iso8601.year().month().day())
        var allowed = false
        try? config.update { allowed = $0.allowNudge(on: day) }
        if allowed { say(line) }
    }
}
