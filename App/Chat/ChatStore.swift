import AppKit
import FoundationModels
import Observation
import RChat
import RComputer
import REngine
import RHome
import RModels
import RStore
import RSync
import RTools

struct DisplayMessage: Identifiable, Equatable {
    let id: String
    let role: MessageRole
    let images: [ImageSource]
    /// A user message in the order it was written, with attachments and mentions as chips. Empty for a reply.
    let segments: [ComposerSegment]
    var reply: Reply { didSet { version &+= 1 } }
    /// The saved facts that shaped this reply.
    var memory: MemoryUse? { didSet { version &+= 1 } }
    private var version = 0
    /// The channel a user message came in on, when it was not the notch.
    var via: TurnChannel?
    /// The message a user message replied to, while that message still exists.
    var replyTo: ReplyQuote?
    /// The emoji each actor put on this message.
    var reactions: MessageReactions = [:] { didSet { version &+= 1 } }
    /// The person's thumbs up or down on this reply.
    var rating: MessageRating? { didSet { version &+= 1 } }
    /// The short replies Rick suggested at the end of this reply.
    var quickReplies: [String] = [] { didSet { version &+= 1 } }

    init(id: String, role: MessageRole, images: [ImageSource] = [], segments: [ComposerSegment] = [], reply: Reply = Reply()) {
        self.id = id; self.role = role; self.images = images; self.segments = segments; self.reply = reply
    }

    /// What the bubble draws. A message that is only images shows just its thumbnails, and an image saved before names existed has no chip.
    var bubbleSegments: [ComposerSegment] {
        guard segments.contains(where: { !$0.isImage }) else { return [] }
        return segments.filter { if case .attachment(let attachment) = $0 { attachment.image?.name != nil || attachment.image == nil } else { true } }
    }

    var text: String { reply.text }
    /// A background task's note in the chat that started it, drawn as a tool step, or the step, with the card or words, a card's tap left; neither is a reply to retry or answer.
    var isNote: Bool {
        guard role == .assistant, case .tool(let step)? = reply.parts.first else { return false }
        return reply.parts.count == 1 ? step.isTaskReport || step.isCardAction : step.isCardAction && reply.parts.count == 2
    }
    /// `!text.isEmpty` without joining the segments.
    var hasText: Bool { reply.parts.contains { if case .text(let text) = $0 { !text.isEmpty } else { false } } }
    var thinking: String { reply.thinking }
    var isStreaming: Bool { reply.end == nil }

    /// Rows are compared by identity and edit count so a large attachment is never re-compared per update.
    static func == (lhs: DisplayMessage, rhs: DisplayMessage) -> Bool { lhs.id == rhs.id && lhs.version == rhs.version }

    static func user(id: String, content: [ContentBlock], via: TurnChannel? = nil, replyTo: ReplyQuote? = nil) -> DisplayMessage {
        let segments = ComposerSegment.segments(from: content)
        var message = DisplayMessage(id: id, role: .user, images: content.compactMap { if case .image(let i) = $0 { i } else { nil } },
                                     segments: segments, reply: Reply(text: ComposerSegment.labelText(of: segments)))
        message.via = via
        message.replyTo = replyTo
        return message
    }

    static func isRow(_ item: SessionManager.StoredMessage) -> Bool { item.kind == "chat" && (item.role == .user || item.role == .assistant) }

    static func row(_ item: SessionManager.StoredMessage) -> DisplayMessage {
        var message = item.role == .assistant ? DisplayMessage(id: item.id, role: item.role, reply: item.reply) : .user(id: item.id, content: item.content, via: item.via.flatMap { TurnChannel(rawValue: $0) }, replyTo: item.replyTo)
        if item.role == .assistant { message.memory = MemoryUse(stored: item.memory) }
        (message.reactions, message.rating) = (item.reactions, item.rating)
        message.quickReplies = item.quickReplies
        return message
    }

    static func rows(from stored: [SessionManager.StoredMessage]) -> [DisplayMessage] {
        stored.filter(isRow).map(row)
    }
}

struct Attachment: Identifiable, Equatable {
    let id = UUID().uuidString
    let filename: String
    var image: ImageSource?
    var text: String?
}

@MainActor @Observable
final class ChatStore {
    /// `switching` covers session changes that run no inference, so no Stop control applies.
    enum Phase { case idle, responding, switching }
    let core: RickCore
    let sessions: SessionManager
    private var runner: TurnRunner { core.runner }
    var messages: [DisplayMessage] = [] {
        didSet {
            let failed = messages.last.map { AccessNeeded.screenReadFailed(in: $0.reply.parts) } ?? false
            if failed != screenReadFailed { screenReadFailed = failed }
        }
    }
    /// The latest message has a failed screen read, kept apart from `messages` so the closed notch does not redraw with every streamed part. Follows every change to `messages`, so it cannot outlive the message it was read from.
    private(set) var screenReadFailed = false
    /// The message being written, in order. Attachments and mentions sit between the text runs.
    var draft: [ComposerSegment] = []
    /// The message the draft answers, set by Reply and cleared when the draft is sent or the chat changes.
    var replyTarget: String?
    /// The message of the person's the draft replaces: sending it takes that message and everything after it back first.
    private(set) var editing: String?
    /// The message a Delete from here waits on, until the person confirms.
    var pendingDelete: String?
    /// The message `replyTarget` names, when it is still in this chat.
    var replyingTo: DisplayMessage? { replyTarget.flatMap { id in messages.last { $0.id == id } } }
    /// The text field edits all the draft's text as one string, so typing can never drop a chip; the chips show in a row beside it.
    /// Setting changes only the edited stretch, wherever it falls in the runs. The inline editor edits `draft` directly instead.
    var input: String {
        get { draft.text }
        set { draft.setText(newValue) }
    }
    var attachments: [Attachment] { draft.compactMap { if case .attachment(let attachment) = $0 { attachment } else { nil } } }
    /// Changes whenever the draft is sent or cleared, so a slow load can tell it is now for another draft.
    private(set) var draftID = 0
    /// How much of a document one attachment may carry: a quarter of the model's window.
    var attachCharacters: Int { MentionCategories.characters(contextTokens: core.contextSize) }
    var errorText: String? {
        didSet {
            guard let errorText else { errorMark = RickLog.errorCount; errorDetails = nil; return }
            let raw = RickLog.errors(since: errorMark)
            errorDetails = ([Self.environmentLine, errorText] + raw).joined(separator: "\n")
        }
    }
    /// What the banner offers for the error: the typed failure behind `errorText` when a model produced it, else nil.
    var errorFailure: ModelFailure? { errorText.flatMap(ModelFailure.reported(matching:)) }
    /// The friendly error with the app version and system, and the system's own words from the log when it holds any, for the banner's "Copy details".
    private(set) var errorDetails: String?
    /// Errors logged before this belong to an earlier banner.
    @ObservationIgnored private var errorMark = RickLog.errorCount
    private static let environmentLine = "Rick \(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev"), \(ProcessInfo.processInfo.operatingSystemVersionString)"
    var contextNotice: String?
    private static let stillReplying = String(localized: "Rick is still replying. Drop the files again once the reply is done.")
    /// The notice is a retry line, which ends with the next sign of progress.
    @ObservationIgnored private var retryShown = false
    private var lastSkillName: String?
    /// The window in front when the person began speaking, captured beside the microphone starting up. The next spoken turn takes it; a press that is cancelled leaves it for the next press to replace.
    @ObservationIgnored private var glance: Task<Glance, Never>?
    private static let glancePixels = 1_048_576
    /// A capture slower than this is left behind, so the turn never waits on the screen.
    private static let glanceWait = Duration.milliseconds(1500)
    private var lastSource = TurnSource.notch
    /// Whether the newest turn was an explain, so a retry explains too whatever words the locale sent it in.
    private var lastExplain = false
    /// Told, as each turn's picture is settled, what the turn's pointing cues refer to: the picture and its controls, or nil for a turn that has none.
    /// The third value is the label of a "where is" question the turn asked with a picture, which Rick points at itself when the reply draws nothing.
    @ObservationIgnored var onGlance: ((GlanceFrame?, ControlsMap?, String?) -> Void)?
    /// The reply ended without a pointing or ink cue, so a locating question it was asked still gets pointed at.
    @ObservationIgnored var onReplyUnpointed: (() -> Void)?
    private var cuesSeen = 0
    /// The newest turn was spoken, so an approval it raises may be read aloud.
    var lastTurnWasSpoken: Bool { lastSource == .voice }
    /// The finished-tasks line the last message carried. Asking for it clears it, so a retry reuses this copy instead of losing it.
    private var lastResumeCheckpointID: String?
    var phase: Phase = .idle {
        didSet {
            guard remoteStale || followStale, phase == .idle, oldValue != .idle else { return }
            if remoteStale, let activeSegmentID { runner.forgetIfIdle(activeSegmentID) }
            scheduleRemoteMerge(full: remoteStale)
        }
    }
    /// Another device changed the open chat while a turn ran, so the transcript is merged once the turn ends.
    @ObservationIgnored private var remoteStale = false
    /// Chats changed elsewhere while a turn ran, so a newer main thread that came with them is looked for once the turn ends.
    @ObservationIgnored private var followStale = false
    @ObservationIgnored private var remoteMerge: Task<Void, Never>?
    /// What the next merge must do: nil when none is wanted, true to merge the open chat's transcript too, false to look for a newer main thread only.
    @ObservationIgnored private var mergeWanted: Bool?
    @ObservationIgnored private var lastMerge: ContinuousClock.Instant?
    /// The least time between two merges while changes keep arriving, as when a phone streams a reply into the open chat.
    private static let mergeFloor = Duration.seconds(1)
    /// Live "what Rick is doing" for the compact notch and the chat. Held for `minimumWorking` so fast replies still show it.
    private(set) var foregroundStatus: WorkingStatus?
    @ObservationIgnored private var workingSince = ContinuousClock.now
    private var holdTask: Task<Void, Never>?
    @ObservationIgnored var feed = StatusFeed()
    @ObservationIgnored private var statusTask: Task<Void, Never>?
    /// The person's own mouse or keyboard stopped the chat turn, which waits for Resume or Stop. Follows `TaskControl`, so a Resume, an auto-lift and a hold start all update it.
    private(set) var handHeld = false
    /// False once the run has ended, while its status is still being held for `minimumWorking`.
    var canStop: Bool { foregroundStatus != nil && holdTask == nil }
    static let minimumWorking = Duration.milliseconds(500)
    /// Counts runs so a late open request from an earlier run is dropped.
    var runID = 0
    /// The task the current run records under, once it has one, so its log lines can be told from the next run's.
    @ObservationIgnored private(set) var turnID: TaskID?
    /// Asks the notch to open for a finished answer; the run it belongs to comes with it.
    @ObservationIgnored var onOpenRequest: ((Int) -> Void)?
    @ObservationIgnored private var openTask: Task<Void, Never>?
    /// The newest background note being kept; the next one waits for it, so notes land in the order they came.
    @ObservationIgnored var lastNote: Task<Void, Never>?
    @ObservationIgnored private var task: Task<Void, Never>?
    /// The newest streamed reply not drawn yet. Every event but a reply draws it first, so order holds and the final text is never stale.
    @ObservationIgnored private var pendingReply: (id: String, reply: Reply)?
    /// Alive for the `replyInterval` after a reply was drawn; replies arriving meanwhile wait in `pendingReply`.
    @ObservationIgnored private var replyTimer: Task<Void, Never>?
    private static let replyInterval = Duration.milliseconds(33)
    var activeSegmentID: String?
    /// Set while this Mac shares threads with an iPhone. Held only while a rewind or truncate changes a thread, so no other device writes into it meanwhile. Nil keeps every Mac action free of it.
    @ObservationIgnored var leases: (any ThreadLeasing)?
    @ObservationIgnored private var lease: ThreadLease?
    /// Messages sent during a reply. They join it at the next safe step, or start the next turn if the reply ends first.
    @ObservationIgnored private let steer = SteerQueue()
    private(set) var queued: [SteerQueue.Item] = []
    /// Runs the queue started from spoken messages. The run comes with it.
    @ObservationIgnored var onVoiceRun: ((Int) -> Void)?
    /// Sees every event of a run before the store handles it. The run comes with it.
    @ObservationIgnored var onReplyEvent: ((Int, RickEvent) -> Void)?
    /// How the reply should show while it is spoken, or nil when nothing is being said.
    @ObservationIgnored var replyPace: () -> ReplyVoice? = { nil }
    /// What the newest reply on screen has shown of each of its text parts, by the part's index, reported by the view as it shows words. Empty while nothing is showing.
    @ObservationIgnored private var revealed: [Int: String] = [:]
    /// The reply this run streamed, so its parts come in word by word even when one first shows already finished, and a view made again resumes where the last left off.
    @ObservationIgnored var liveReplyID: String?
    /// `revealed` as it was when the person interrupted. The reply keeps no more than this, and its text parts stop showing words at once.
    @ObservationIgnored private var frozen: [Int: String]?
    /// Spoken words that interrupted a reply. They go out as a new message once it has ended.
    @ObservationIgnored private var interruptingDictation: String?
    /// Told when a reply ends with an answer: its conversation, its message, its words and the answers Rick suggested.
    @ObservationIgnored var onReplySettled: ((_ segment: String, _ message: String, _ text: String, _ replies: [String]) -> Void)?
    /// Fires when a message from the person is accepted, whether it starts a reply or joins one.
    @ObservationIgnored var onUserSend: (() -> Void)?
    /// Fires when a spoken "stop" finds the chat idle while background work still runs, which only "stop everything" ends.
    @ObservationIgnored var onStopLeftWork: (() -> Void)?
    /// Told the line to speak when a lone stop ended a walkthrough.
    @ObservationIgnored var onWalkthroughStopped: ((String) -> Void)?
    /// Fires at the start of `interrupt`, before anything is cancelled, so speech stops at once rather than when the chat settles.
    @ObservationIgnored var onInterrupt: (() -> Void)?
    private var lastPrompt: [ContentBlock]?
    /// Facts from the person's words that the newest reply offers to remember.
    let suggester: MemorySuggester
    /// What the person said in a chat turn that just ended, and the conversation it was in, for offering a reminder for something they promised. Not called for a turn that already set one with `schedule`.
    @ObservationIgnored var onUserWords: ((_ words: String, _ chatID: String) -> Void)?

    init(core: RickCore, sessions: SessionManager) {
        self.core = core; self.sessions = sessions
        suggester = MemorySuggester(core: core)
        core.memoryPass = suggester
        core.runner.attach(sessions)
        core.backgroundTasks.onAllSettled = { [weak self] in self?.closeBrowserWhenIdle() }
        core.backgroundTasks.onChatNote = { [weak self] task, step in self?.keepNote(step, for: task) }
        core.onQuiesce { [weak self] in await self?.quiesce() }
        TaskControl.shared.observe { [weak self] in Task { @MainActor in self?.syncHold() } }
        syncHold()
        Task { [weak self, sessions] in await sessions.whenRemotelyChanged { [weak self] segments in Task { @MainActor in self?.remoteChanged(segments) } } }
    }

    private func syncHold() {
        let held = TaskControl.shared.hold(for: TaskControl.chat)?.reason == .hand
        if held != handHeld { handHeld = held }
    }

    var canSend: Bool { phase == .idle && !draft.isBlank && core.canChat }
    var hasDraft: Bool { !draft.isBlank }
    /// A draft, a quoted message or an edit is open, so the chat is not swapped under the person.
    private var isComposing: Bool { hasDraft || replyTarget != nil || editing != nil }
    var latestAssistant: DisplayMessage? { messages.last { $0.role == .assistant && !$0.isNote } }
    /// The newest message that is part of the conversation, not a task's note.
    private var lastTurnMessage: DisplayMessage? { messages.last { !$0.isNote } }
    var canRetry: Bool { phase == .idle && lastPrompt != nil && unsentRun != runID }
    /// The newest reply ended in a failure; other errors leave a good reply alone.
    var newestReplyFailed: Bool { if case .failed = lastTurnMessage?.reply.end { true } else { false } }
    /// The newest reply ended on its own: not stopped, interrupted or failed. Your own message, which counts as complete, is not a reply.
    var endedCleanly: Bool {
        guard let last = lastTurnMessage, last.role == .assistant else { return false }
        return switch last.reply.end {
        case .complete?, .cutOff?: true
        default: false
        }
    }
    /// How the newest run ended in the model's own words, checked against its tools. Cleared when a run begins.
    var outcome: (kind: OutcomeKind, detail: String?)?
    /// How the newest run ended when it used the computer: its reply holds a driver tool's step or a delegated worker's. Nil for any other run, whose reply the pill shows as it is.
    var computerOutcome: (kind: OutcomeKind, detail: String?)? {
        guard let outcome, latestAssistant?.reply.parts.contains(where: { if case .tool(let step) = $0 { DriverToolNames.all.contains(step.name) || step.name == "desktop_worker" } else { false } }) == true else { return nil }
        return outcome
    }
    /// The newest reply stopped at its budget after its wrap-up round, so it holds a usable answer that may be unfinished.
    var endedAtLimit: Bool {
        guard let last = lastTurnMessage, last.role == .assistant else { return false }
        return last.reply.end == .limited
    }
    /// The newest reply stopped at a token or spending limit in Settings > Usage, which Continue lifts.
    /// A reply read back after a relaunch no longer knows its limit, so it counts while today's tokens or this month's spending limit are spent, since only Continue goes past those; any other stop is picked up by saying continue.
    var endedAtBudget: Bool {
        guard endedAtLimit, let reply = lastTurnMessage?.reply else { return false }
        if let limit = reply.limit { return limit.isTokens }
        return core.usage.isSpent(limit: core.settingsFile.value.dailyUsageLimit) || !core.spend.allows(.chat, cap: core.settingsFile.value.spendMonthlyCap)
    }
    /// Carries on after a token or spending limit: a spent day allows one more turn's tokens, a spent month one more turn, and the new turn has its own.
    func continueAfterBudget() {
        guard phase == .idle, endedAtBudget else { return }
        let limits = core.settingsFile.value
        core.usage.extendIfSpent(by: limits.turnUsageLimit, limit: limits.dailyUsageLimit)
        core.spendPass = !core.spend.allows(.chat, cap: limits.spendMonthlyCap)
        guard core.canChat else { return }
        onUserSend?()
        start(content: [.text(String(localized: "Continue", comment: "The message Continue sends after a token limit stopped a reply"))])
    }
    /// The newest reply ended with text to read: cleanly, or at its limit.
    var endedWithAnswer: Bool { (endedCleanly || endedAtLimit) && latestAssistant?.hasText == true }
    /// The finished answer opens the notch by itself: the setting is on and the person typed, or the reply holds a card too big for the pill, or a picture. A spoken turn is answered in the pill.
    var answerOpensNotch: Bool {
        guard core.autoOpenOnAnswer else { return false }
        return lastSource != .voice || latestAssistant?.reply.parts.contains { switch $0 { case .widget(let card): !card.tree.isCompact; case .image: true; default: false } } == true
    }
    /// The run ended without an answer: a reply that failed, or an error before one began. The pill offers Retry (unless the message was never saved) until it is dismissed or another run starts.
    var showsFailure: Bool {
        dismissedRun != runID && (unsentRun == runID || canRetry && (newestReplyFailed || (lastTurnMessage?.role == .user && errorText != nil)))
    }
    private var dismissedRun: Int?
    /// The run whose message failed before it was saved: its text is back in the composer, so there is nothing to retry.
    private var unsentRun: Int?
    func dismissFailure() { dismissedRun = runID; errorText = nil }

    func copyErrorDetails() {
        guard let errorDetails else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(errorDetails, forType: .string)
    }

    /// What the person reads when the chat database fails. The system's own words go to the log.
    static func storageFailure(_ error: Error) -> String {
        RickLog.error("The chat database failed: \(error.localizedDescription)")
        return String(localized: "Couldn’t reach your chat history. Try again, or restart Rick.")
    }

    /// Sends a message to the running reply, which cuts its current step short and takes the message in. A lone "stop" stops the reply instead.
    /// False when nothing is running, the queue is full, or the message is longer than the queue keeps.
    @discardableResult
    func queue(_ text: String) -> Bool {
        guard phase == .responding else { return false }
        if SpokenStop.matches(text) { endWalkthrough(for: text); interrupt(); return true }
        guard text.trimmingCharacters(in: .whitespacesAndNewlines).count <= SteerQueue.maxCharacters else {
            errorText = String(localized: "That message is too long to send while Rick is replying. Wait for the reply, or shorten it.")
            return false
        }
        guard steer.push(text) != nil else {
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { errorText = String(localized: "Too many messages are waiting. Send more when this reply ends.") }
            return false
        }
        queued = steer.pending
        onUserSend?()
        return true
    }

    /// Sends the composer's draft to the running reply, mentions as the text the model reads. The draft stays unless all of it was queued.
    func queueDraft() {
        if draft.contains(where: { if case .attachment = $0 { true } else { false } }) {
            errorText = String(localized: "Attachments can’t join a reply in progress. Remove them, or wait for the reply.")
            return
        }
        let text = ComposerSegment.blocks(from: draft).compactMap { block -> String? in
            switch block {
            case .text(let text): text
            case .mention(let mention): mention.text
            default: nil
            }
        }.joined(separator: " ")
        if queue(text) { draft = [] }
    }

    func withdrawQueued(_ id: Int) { steer.withdraw(id); queued = steer.pending }

    /// What was sent during the reply and never landed. It goes out as the next message; when the reply failed or was stopped it returns to the composer so nothing is lost or restarted.
    private func settleQueue(failed: Bool) {
        let items = steer.drain()
        queued = []
        guard !items.isEmpty else { return }
        let text = SteerQueue.joined(items)
        let held = draft
        if !failed { start(content: [.text(text)], source: .notch, unsent: [.text(text)]) }
        draft = phase == .responding ? held : ([.text(held.text.isEmpty ? text : text + "\n\n")] + held).normalized
    }

    func addAttachment(_ attachment: Attachment) { if phase == .idle { draft += [.attachment(attachment), .text(" ")] } }
    func appendText(_ text: String) { draft.appendText(text) }

    /// Puts what was dropped in the draft: files, images and text, up to `DropIntake.maxAttachments` in all. Whatever is left out, or cannot be read, is named in the error banner with its reason;
    /// a reply in progress cannot take attachments, which a notice says until the run ends.
    func attach(items: [DropIntake.Item]) {
        guard phase == .idle else { contextNotice = Self.stillReplying; return }
        let (accepted, refused) = DropIntake.screen(items, room: DropIntake.maxAttachments - attachments.count)
        let draft = draftID
        Task {
            var notes = refused
            for item in accepted {
                guard attachments.count < DropIntake.maxAttachments else { notes.append(String(localized: "A message holds \(DropIntake.maxAttachments) attachments at most.")); break }
                let attachment = await DropIntake.load(item, characters: attachCharacters)
                // A send or a new chat while the file loaded made a different draft, which this drop was not meant for.
                guard draftID == draft else { return }
                guard phase == .idle else { contextNotice = Self.stillReplying; return }
                if let attachment { addAttachment(attachment) } else { notes.append(String(localized: "Couldn’t read \(Self.name(of: item)). Use an image, a document or a text file.")) }
            }
            if !notes.isEmpty { errorText = notes.joined(separator: " ") }
        }
    }

    private static func name(of item: DropIntake.Item) -> String {
        if case .file(let url) = item { url.lastPathComponent } else { String(localized: "what you dropped") }
    }

    /// `question` joins the composer of the one conversation. It is never sent for the person.
    func startConversation(asking question: String) {
        if draft.text.last?.isWhitespace == false { appendText(" ") }
        appendText(question)
    }
    /// `offset` counts characters of the draft's text; chips already at that spot stay before the new ones.
    func insert(_ segments: [ComposerSegment], atTextOffset offset: Int) { draft.insert(segments, atTextOffset: offset) }

    /// A lone stop while a walkthrough runs ends it here, with no model round trip, and says so. False when the text is not that.
    @discardableResult
    private func endWalkthrough(for text: String) -> Bool {
        guard WalkthroughRunner.active != nil, SpokenStop.matches(text) else { return false }
        WalkthroughRunner.stopActive()
        let line = String(localized: "Okay, stopped.", comment: "Said and shown when the person stops a walkthrough")
        contextNotice = line
        onWalkthroughStopped?(line)
        noteWalkthroughStopped()
        return true
    }

    @ObservationIgnored private var stopNotePending = false

    /// Leaves a reply in the thread saying the person ended the walkthrough, so the next turn does not read the last "call next" as a walkthrough still running. Held until the run ends when a reply is still writing into the thread.
    private func noteWalkthroughStopped() {
        guard let segment = activeSegmentID else { return }
        let content: [ContentBlock] = [.text(String(localized: "Okay, stopped. You ended the walkthrough, so none is running.", comment: "Kept in the chat so the model knows the walkthrough was stopped by the person"))]
        Task {
            do {
                guard let id = try await core.runner.appendReply(content, to: segment) else { stopNotePending = true; return }
                messages.append(DisplayMessage(id: id, role: .assistant, reply: Reply(blocks: content, end: .complete)))
            } catch { RickLog.error("Could not note the stopped walkthrough in the chat: \(error.localizedDescription)") }
        }
    }

    /// A whole message that only says to clear Rick's marks wipes them here, with no model round trip. False when the text is not that.
    @discardableResult
    private func clearMarks(for text: String) -> Bool {
        guard SpokenStop.clearsMarks(text) else { return false }
        ShowTell.eraseInk()
        let line = String(localized: "Cleared.", comment: "Said and shown when the person wipes the marks Rick drew")
        contextNotice = line
        onWalkthroughStopped?(line)
        return true
    }

    /// Sends the draft. `replyTo` is a message of this chat the person chose to answer; the model reads its words before the draft.
    func send(replyTo messageID: String? = nil) {
        guard canSend else { return }
        if endWalkthrough(for: draft.text) { draft = []; return }
        if clearMarks(for: draft.text) { draft = []; return }
        onUserSend?()
        let target = messageID ?? replyingTo?.id
        replyTarget = nil
        start(content: ComposerSegment.blocks(from: draft), replyTo: target, replacing: editing)
    }

    /// The replies Rick suggested for the reply that just ended, which are stored with it, shown under it.
    private func showQuickReplies() async {
        guard let id = latestAssistant?.id, let replies = await sessions.message(id)?.quickReplies, !replies.isEmpty, let at = messages.lastIndex(where: { $0.id == id }) else { return }
        messages[at].quickReplies = replies
    }

    // MARK: editing, replaying and deleting

    /// Puts a message of the person's back in the draft, with its attachments. Sending the draft then replaces that message and everything after it.
    func edit(_ id: String) {
        guard phase == .idle, let message = messages.last(where: { $0.id == id }), message.role == .user, !message.segments.isEmpty else { return }
        draft = message.segments
        editing = id
        draftID += 1
    }

    func cancelEdit() {
        editing = nil
        draft = []
        draftID += 1
    }

    /// Answers the person's message `id` again, after taking back everything that followed it.
    func replay(from id: String) {
        guard phase == .idle, let message = messages.last(where: { $0.id == id }), message.role == .user else { return }
        onUserSend?()
        start(content: ComposerSegment.blocks(from: message.segments), retry: true, replayFrom: id)
    }

    /// Answers again from the message the reply `id` answered.
    func retry(reply id: String) {
        guard let at = messages.lastIndex(where: { $0.id == id }), let user = messages[..<at].last(where: { $0.role == .user }) else { return }
        replay(from: user.id)
    }

    /// Deletes a message and everything after it, here and in iCloud. The reactions, ratings and quotes on the removed messages go with them.
    func deleteFrom(_ id: String) {
        pendingDelete = nil
        guard phase == .idle, let segment = activeSegmentID else { return }
        Task { [weak self] in
            guard let self else { return }
            if let refusal = await claimLease(for: segment) { errorText = refusal; return }
            defer { releaseLease() }
            do {
                try await runner.truncate(segment, from: id, keeping: false)
                cut(from: id, keeping: false)
            } catch { errorText = Self.storageFailure(error) }
        }
    }

    /// Drops the rows from `id` on (after it, with `keeping`) and what pointed at them.
    private func cut(from id: String, keeping: Bool) {
        guard let at = messages.lastIndex(where: { $0.id == id }) else { return }
        messages.removeSubrange((keeping ? at + 1 : at)...)
        if let target = replyTarget, !messages.contains(where: { $0.id == target }) { replyTarget = nil }
        if editing == id { editing = nil }
        lastPrompt = messages.last { $0.role == .user }.map { ComposerSegment.blocks(from: $0.segments) }
        errorText = nil
    }

    /// Rates a reply, or clears the rating when `value` is nil. The row shows it at once; a failed save puts the stored rating back.
    func rate(messageID: String, value: MessageRating.Value?, reason: String? = nil) {
        guard let index = messages.firstIndex(where: { $0.id == messageID }) else { return }
        let rating = value.map { MessageRating($0, reason: reason) }
        messages[index].rating = rating
        Task { [weak self, sessions] in
            do { try await sessions.setRating(rating, on: messageID) }
            catch {
                RickLog.error("Could not save a rating: \(RickLog.kind(error), privacy: .public)")
                let stored = await sessions.ratings(ofMessages: [messageID])[messageID]
                if let self, let index = self.messages.lastIndex(where: { $0.id == messageID }) { self.messages[index].rating = stored }
            }
        }
    }

    /// Puts `emoji` on a message as `actor`'s reaction, or clears it when `emoji` is nil or empty. The row shows it at once; a failed save puts the stored reactions back.
    func setReaction(messageID: String, emoji: String?, actor: ReactionActor = .user) {
        guard let index = messages.firstIndex(where: { $0.id == messageID }) else { return }
        let typed = emoji ?? ""
        let clean = typed.isEmpty ? nil : Reaction.emoji(typed)
        guard typed.isEmpty || clean != nil else { return }
        messages[index].reactions[actor] = clean
        Task { [weak self, sessions] in
            do { try await sessions.setReaction(clean, by: actor, on: messageID) }
            catch {
                RickLog.error("Could not save a reaction: \(RickLog.kind(error), privacy: .public)")
                await self?.showReactions(of: messageID)
            }
        }
    }

    private func showReactions(of id: String) async {
        let marks = await sessions.reactions(ofMessages: [id])[id] ?? [:]
        if let index = messages.lastIndex(where: { $0.id == id }) { messages[index].reactions = marks }
    }

    static let explainRequest = String(localized: "Explain my screen", comment: "The message the /explain command and the menu item send")
    private static let explainNeedsScreen = String(localized: "Screen context is off, so Rick cannot see your screen to explain it. Turn on \"Tell Rick what I am looking at\" in Settings.")

    /// Asks Rick to walk across the screen and point at each part, from `/explain` or the menu. False, with a notice, when a reply is still running; false when no model is ready.
    @discardableResult
    func explainScreen() -> Bool {
        guard core.canChat else { return false }
        guard phase == .idle else { contextNotice = String(localized: "Rick is replying. Try again when it is done."); return false }
        onUserSend?()
        start(content: [.text(Self.explainRequest)], explain: true)
        return true
    }

    /// Sends a card's button press as the user's next message. False when a reply is still running or no model is ready, so the press can be tried again.
    func sendWidgetPress(_ text: String) -> Bool {
        guard phase == .idle, core.canChat else { return false }
        onUserSend?()
        start(content: [.text(text)])
        return true
    }

    /// What the person was looking at when they began speaking.
    private struct Glance: Sendable {
        var image: ImageSource?
        var front: String?
        var frame: GlanceFrame?
        var controls: ControlsMap?
    }

    func beginGlance() {
        glance?.cancel()
        let model = core.selectedModel
        glance = core.settingsFile.value.frontContext ? Task {
            async let line = FrontSnapshot.current()?.line
            let shot = await FrontSnapshot.screenshot(maxPixels: Self.glancePixels, provider: model?.provider?.company, model: model?.name)
            var controls: ControlsMap?
            if let shot { controls = await ControlsMap.read(pid: shot.pid, region: shot.region, pixelSize: shot.pixelSize) }
            return await Glance(image: shot.map { ImageSource(mediaType: "image/jpeg", base64Data: $0.jpeg.base64EncodedString()) }, front: line, frame: shot, controls: controls)
        } : nil
    }

    private static func settled(_ shot: Task<Glance, Never>?, needed: Bool) async -> Glance? {
        guard needed, let shot else { shot?.cancel(); return nil }
        let (first, out) = AsyncStream<Glance?>.makeStream()
        Task { out.yield(await shot.value) }
        let timer = Task { try? await Task.sleep(for: glanceWait); out.yield(nil) }
        defer { shot.cancel(); timer.cancel() }
        for await image in first { return image }
        return nil
    }

    func dropGlance() {
        glance?.cancel()
        glance = nil
    }

    /// Sends dictated text as its own message and leaves a typed draft and attachments alone.
    /// When it cannot be sent the text is kept in the composer instead.
    /// While a reply runs, speaking interrupts it and the words follow as a new message; a lone "stop" only interrupts.
    func sendDictation(_ text: String) -> Bool {
        if phase == .responding {
            if !endWalkthrough(for: text), !SpokenStop.matches(text) { interruptingDictation = [interruptingDictation, text].compactMap { $0 }.joined(separator: " ") }
            interrupt()
            return true
        }
        if phase == .idle, clearMarks(for: text) { return true }
        if phase == .idle, SpokenStop.matches(text) {
            if endWalkthrough(for: text) { return true }
            if core.backgroundTasks.hasActive { onStopLeftWork?() }
            return true
        }
        return sendSpoken(text)
    }

    /// True while spoken words wait for an interrupted reply to end.
    var isInterruptedByVoice: Bool { interruptingDictation != nil }

    private func sendSpoken(_ text: String) -> Bool {
        let held = draft
        var withWords = held
        withWords.appendText(held.text.isEmpty ? text : " " + text)
        start(content: [.text(text)], source: .voice, unsent: withWords)
        let sent = phase == .responding
        draft = sent ? held : withWords
        return sent
    }

    /// Sends the words that interrupted the reply that just ended, and tells the voice which run they started.
    private func sendInterruptingDictation() {
        guard let text = interruptingDictation else { return }
        interruptingDictation = nil
        onUserSend?()
        if sendSpoken(text) { onVoiceRun?(runID) }
    }

    var canResumeTask: Bool { phase == .idle && draft.isBlank && core.canChat }

    func resumeTask(_ record: TaskRecord) {
        guard canResumeTask, !record.status.isWorking, record.status != .completed else { return }
        onUserSend?()
        start(content: [.text("Resume saved task: " + record.goal)], resuming: record.id)
    }

    /// `unsent` is what goes back into the composer if the message cannot be saved; it defaults to the current draft.
    private func start(content: [ContentBlock], source: TurnSource = .notch, retry: Bool = false, resuming checkpointID: String? = nil, unsent: [ComposerSegment]? = nil, explain: Bool = false, replyTo: String? = nil, replacing: String? = nil, replayFrom: String? = nil) {
        guard phase == .idle else { return }
        let source = retry ? lastSource : source
        let resumeID = retry ? lastResumeCheckpointID : checkpointID
        let mentioned = TurnRunner.skillName(in: content)
        let skillName = resumeID == nil ? (retry ? (lastSkillName ?? mentioned) : mentioned) : nil
        do { _ = try core.pickedSkill(named: skillName) } catch {
            errorText = error.localizedDescription
            return
        }
        core.refreshModelStatus()
        if let blocker = core.modelBlocker {
            errorText = blocker.noted().message
            return
        }
        phase = .responding
        core.skillReviewer.cancel()
        runID += 1
        suggester.chatMoved()
        turnID = nil
        (revealed, frozen, liveReplyID) = ([:], nil, nil)
        beginWorking()
        errorText = nil
        contextNotice = nil
        let restore = unsent ?? draft
        draft = []
        editing = nil
        if unsent == nil { draftID += 1 } // dictation hands the same draft back
        let run = runID
        let replyBefore = latestAssistant?.id
        let screenWords = TurnIntent.Words(content.typedWords)
        let explains = explain || (retry && lastExplain) || TurnIntent.explainsScreen(screenWords)
        if explains, !core.settingsFile.value.frontContext { contextNotice = Self.explainNeedsScreen }
        let needsScreen = explains || TurnIntent.mayNeedScreen(screenWords)
        var shot = source == .voice && !retry ? glance : nil
        // A typed message has no earlier moment to read, so its picture is taken as it is sent: of the app that was in front of Rick, which the open notch does not change.
        // A retried explain looks again, since the screen has moved on since the first try.
        if needsScreen, retry ? explains : source == .notch { beginGlance(); shot = glance }
        glance = nil
        task = Task { [weak self] in
            guard let self else { return }
            var settledFailed = false
            defer { self.core.approvals.cancelAll(keeping: self.core.keepsApproval); self.phase = .idle; self.task = nil; self.endWorking(); if self.stopNotePending { self.stopNotePending = false; self.noteWalkthroughStopped() }; if self.contextNotice == Self.stillReplying { self.contextNotice = nil }; if self.endedWithAnswer, self.latestAssistant?.id != replyBefore { self.requestOpen() }; self.settleQueue(failed: settledFailed || Task.isCancelled); self.sendInterruptingDictation() }
            var userPersisted = retry
            var taken = false
            defer { self.releaseLease() }
            do {
                let shownBefore = activeSegmentID
                if let segment = activeSegmentID, let from = replacing ?? replayFrom {
                    if let refusal = await self.claimLease(for: segment) {
                        errorText = refusal
                        (draft, unsentRun, editing) = (restore, runID, replacing)
                        return
                    }
                    try await runner.truncate(segment, from: from, keeping: replayFrom != nil)
                    self.releaseLease()
                    cut(from: from, keeping: replayFrom != nil)
                    taken = true
                }
                let opened = try await runner.open(retry ? activeSegmentID.map(TurnRunner.Target.retry) ?? .live : .live, content: content, source: source, replyTo: replyTo)
                userPersisted = true
                activeSegmentID = opened.segmentID
                if opened.startedNew { messages = [] }
                else if shownBefore != opened.segmentID { messages = await shownRows(of: opened.segmentID) } // the thread reopened after a relaunch
                if let removed = opened.removedReplyID { messages.removeAll { $0.id == removed } }
                if let id = opened.userMessageID, source == .notch && core.settingsFile.value.phoneEnabled {
                    do { try await sessions.record(via: TurnChannel.notch.rawValue, for: id) } catch { RickLog.error("Could not mark a message as from \(TurnChannel.notch.rawValue): \(error.localizedDescription)") }
                }
                if let id = opened.userMessageID {
                    let shown = await persisted(content)
                    if !messages.contains(where: { $0.id == id }) { messages.append(.user(id: id, content: shown, replyTo: await sessions.quote(of: replyTo))) }
                }
                lastPrompt = content
                lastSkillName = skillName
                lastSource = source
                lastExplain = explains
                lastResumeCheckpointID = resumeID
                let recorder = resumeID == nil ? await TurnRecorder.begin(goal: content.compactMap { switch $0 { case .text(let text): text; case .mention(let mention): mention.text; default: nil } }.joined(separator: "\n\n"), origin: TaskRecord.chatOrigin, conversation: opened.segmentID, store: core.taskStore) : nil
                let words = content.typedWords
                var job = TurnJob(taskID: recorder?.taskID, source: source, prompt: words, content: content, userWords: words,
                                  revealed: { [weak self] in await self?.visibleReply }, steer: steer,
                                  skill: skillName, resuming: resumeID)
                job.messageID = opened.userMessageID
                job.spend = (tag: .chat, model: core.selectedModel?.setting ?? "")
                let glance = await Self.settled(shot, needed: needsScreen)
                (job.glance, job.front) = (glance?.image, glance?.front)
                job.glanceControls = glance?.controls.map(\.prompt).flatMap { $0.isEmpty ? nil : $0 }
                job.explain = explains
                cuesSeen = 0
                onGlance?(glance?.frame, glance?.controls, glance != nil ? TurnIntent.locatedPhrase(screenWords) : nil)
                let firstNew = messages.count
                turnID = job.taskID
                let result = await runner.run(job, in: opened.segmentID, recorder: recorder) { update in
                    switch update {
                    case .event(let event):
                        flushReply(); handle(event, run: run)
                        if case .toolFinished(let name, _, _, _, _) = event, name == ReactTool.toolName, let id = opened.userMessageID { await showReactions(of: id) }
                    case .userMessage(let id, let content): flushReply(); messages.append(.user(id: id, content: content))
                    case .replyStarted(let id): beginReply(id)
                    case .reply(let id, let reply): show(reply, id: id)
                    }
                }
                flushReply()
                if result.failure == nil { await showQuickReplies() }
                if endedWithAnswer, !Task.isCancelled, frozen == nil, let reply = latestAssistant, reply.id != replyBefore { onReplySettled?(opened.segmentID, reply.id, reply.text, reply.quickReplies) }
                if result.failure == nil, !Task.isCancelled, cuesSeen == 0 { onReplyUnpointed?() }
                // An interrupt that landed after the runner read what was shown still cuts the reply.
                if frozen != nil { cutFinishedReply() }
                settledFailed = result.failure != nil
                await attachMemory(of: job.taskID, to: firstNew, in: opened.segmentID)
                if let failure = result.failure, !result.replyStored { errorText = failure }
                if let message = result.saveError { errorText = message }
                if result.failure == nil, !Task.isCancelled, frozen == nil {
                    let steps = messages.dropFirst(firstNew).flatMap { $0.role == .assistant ? $0.reply.parts : [] }
                    if source.isChat { suggester.turnEnded() }
                    if source.isChat, !steps.contains(where: { if case .tool(let step) = $0 { step.name == "schedule" } else { false } }) { onUserWords?(words, opened.segmentID) }
                }
            } catch is CancellationError {
                if !userPersisted { (draft, unsentRun, editing) = (restore, runID, taken ? nil : replacing) }
            } catch {
                settledFailed = true
                errorText = Self.storageFailure(error)
                if !userPersisted { (draft, unsentRun, editing) = (restore, runID, taken ? nil : replacing) }
            }
        }
    }

    /// The line to show when an iPhone is taking messages back from the thread this rewind would cut, else nil. Best effort: with iCloud out of reach the Mac goes on without a lease, so it is never blocked.
    private func claimLease(for segment: String?) async -> String? {
        guard let leases else { return nil }
        let thread = if let segment { segment } else { await sessions.mainChat()?.id }
        guard let thread else { return nil }
        do { lease = try await leases.acquire(segment: thread) } catch ThreadLeaseError.heldElsewhere(let device) {
            return String(localized: "Rick is updating this chat on \(device). Try again in a moment.")
        } catch ThreadLeaseError.needsICloud {
        } catch { RickLog.error("Could not take the thread lease: \(RickLog.kind(error), privacy: .public)") }
        return nil
    }

    private func releaseLease() {
        guard let leases, let held = lease else { return }
        lease = nil
        Task { await leases.release(held) }
    }

    /// `content` as the database holds it: pictures in files, so the shown message does not keep their base64 text in memory. The turn itself still reads `content`.
    private func persisted(_ content: [ContentBlock]) async -> [ContentBlock] {
        guard let store = sessions.attachments, content.contains(where: { if case .image = $0 { true } else { false } }) else { return content }
        return await Task.detached { content.map { (try? store.stored($0)) ?? $0 } }.value
    }

    func beginReply(_ id: String) {
        flushReply()
        (revealed, liveReplyID) = ([:], id)
        messages.append(DisplayMessage(id: id, role: .assistant))
    }

    /// Streamed replies draw at most once per `replyInterval`: the first at once, the newest of the rest when it ends. A finished reply always draws at once.
    private func show(_ reply: Reply, id: String) {
        if reply.end != nil { flushReply() }
        else if replyTimer != nil { pendingReply = (id, reply); return }
        else { replyTimer = Task { [weak self] in try? await Task.sleep(for: Self.replyInterval); if !Task.isCancelled { self?.flushReply() } } }
        draw(reply, id: id)
    }

    private func flushReply() {
        replyTimer?.cancel(); replyTimer = nil
        guard let (id, reply) = pendingReply else { return }
        pendingReply = nil
        draw(reply, id: id)
    }

    private func draw(_ reply: Reply, id: String) {
        let span = Perf.begin(.uiFlush)
        defer { Perf.end(span) }
        if let index = messages.lastIndex(where: { $0.id == id }) { messages[index].reply = reply }
    }

    /// Marks the replies from index `start` on with the memories the turn used, and saves them with those replies.
    private func attachMemory(of task: TaskID?, to start: Int, in segment: String) async {
        guard let task, let store = core.toolSystem.memory else { return }
        let replies = activeSegmentID == segment ? messages.dropFirst(start).filter { $0.role == .assistant }.map(\.id) : []
        let block = core.turnMemory.take(task)
        let recalled = await store.takeRecalled(task: task)
        guard block != nil || !recalled.isEmpty, !replies.isEmpty else { return }
        let facts = block == nil ? [] : await store.facts()
        let snapshot = block.map { MemoryProvenance.ids(in: $0, facts: facts) } ?? []
        let use = await MemoryUse.recording(snapshot: snapshot, recalled: recalled, in: store)
        guard !use.isEmpty else { return }
        // Detached so the turn ending (its task cancelled) cannot cancel the save; awaiting the value never rethrows that cancellation.
        let (sessions, stored) = (self.sessions, use.stored)
        do { try await Task.detached { try await sessions.recordMemory(stored, for: replies) }.value }
        catch is CancellationError { RickLog.debug("Saving the memories a reply used was cancelled") }
        catch { RickLog.error("Could not save the memories a reply used: \(error.localizedDescription)") }
        let marked = Set(replies)
        for index in messages.indices where marked.contains(messages[index].id) { messages[index].memory = use }
    }

    /// From now on a fact the person forgets, in the Memory pane, a reply's note, or by the `memory` tool, loses its text in the notes of past replies, saved and on screen.
    func watchForgetting() async {
        await core.toolSystem.memory?.whenRemoved { [weak self, sessions] id in
            do { try await sessions.scrubMemory(factID: id) } catch { RickLog.error("Could not scrub a forgotten memory from past replies: \(error.localizedDescription)") }
            await self?.scrubMemory(of: id)
        }
    }

    private func scrubMemory(of factID: String) {
        for index in messages.indices where messages[index].memory?.texts[factID] != nil { messages[index].memory?.texts[factID] = "" }
    }

    /// What the Notch shows of one event of the model's turn, and what it tells the voice.
    private func handle(_ event: RickEvent, run: Int) {
        if case .cue(let cue) = event {
            if cue.action != .clear { cuesSeen += 1 }
        }
        onReplyEvent?(run, event)
        track(event)
        if retryShown, !isRetry(event) { contextNotice = nil; retryShown = false }
        switch event {
        case .notice(let text): contextNotice = text
        case .outcome(let kind, let detail): outcome = (kind, detail)
        case .retrying(let attempt, let seconds, let reason): contextNotice = String(localized: "Retrying in \(seconds) s, attempt \(attempt): \(reason)."); retryShown = true
        case .steered: queued = steer.pending
        default: break
        }
    }

    func beginWorking() {
        holdTask?.cancel(); holdTask = nil
        statusTask?.cancel(); statusTask = nil
        workingSince = .now
        outcome = nil
        feed.begin(at: .now)
        foregroundStatus = feed.shown
    }

    /// Asks once the status has shown for `minimumWorking`, so fast replies still show it.
    private func requestOpen() {
        let run = runID
        let remaining = Self.minimumWorking - (ContinuousClock.now - workingSince)
        openTask?.cancel()
        openTask = Task { [weak self] in
            if remaining > .zero { try? await Task.sleep(for: remaining) }
            guard !Task.isCancelled, let self, runID == run else { return }
            onOpenRequest?(run)
        }
    }

    private func isRetry(_ event: RickEvent) -> Bool { if case .retrying = event { true } else { false } }

    func track(_ event: RickEvent) {
        switch event {
        case .turnEnded, .failed: endWorking()
        default:
            guard foregroundStatus != nil, holdTask == nil else { return }
            showStatus(after: feed.apply(event, at: .now))
        }
    }

    /// Shows what the feed has chosen, and comes back when a waiting status has had its minimum behind it.
    private func showStatus(after wait: Duration?) {
        foregroundStatus = feed.shown
        guard let wait, statusTask == nil else { return }
        statusTask = Task { [weak self] in
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self else { return }
            statusTask = nil
            showStatus(after: feed.settle(at: .now))
        }
    }

    func endWorking() {
        guard foregroundStatus != nil, holdTask == nil else { return }
        statusTask?.cancel(); statusTask = nil
        let remaining = Self.minimumWorking - (ContinuousClock.now - workingSince)
        guard remaining > .zero else { foregroundStatus = nil; return }
        holdTask = Task { [weak self] in
            try? await Task.sleep(for: remaining)
            guard !Task.isCancelled else { return }
            self?.foregroundStatus = nil
            self?.holdTask = nil
        }
    }

    /// What the person has seen of each text part of the newest reply: where an interrupt froze it, or where it is now. Nil when no part was shown.
    private var visibleReply: [Int: String]? { frozen ?? (revealed.isEmpty ? nil : revealed) }

    /// The view shows `shown` of text part `index` of reply `message`. Only the newest reply's parts are kept.
    func reveal(_ shown: String, part index: Int, of message: String) {
        if latestAssistant?.id == message { revealed[index] = shown }
    }

    /// What text part `index` of reply `message` has shown so far, so a view made again starts from there.
    func shown(part index: Int, of message: String) -> String? { latestAssistant?.id == message ? revealed[index] : nil }

    /// How text part `index` of reply `message` shows its words: not at all past what is shown once the person interrupted it, not before the text parts above it are all shown,
    /// and while the voice speaks, no further than it has said. O(text of the reply) for the part the voice is in, O(parts) otherwise.
    func pace(part index: Int, of message: String) -> StreamFlow.Pace {
        guard let reply = latestAssistant?.reply, latestAssistant?.id == message, index < reply.parts.count, case .text(let text) = reply.parts[index] else { return .own }
        if frozen != nil { return .frozen }
        var start = reply.origin
        for earlier in 0..<index {
            guard case .text(let above) = reply.parts[earlier] else { continue }
            if let shown = revealed[earlier], !above.utf8.dropFirst(shown.utf8.count).allSatisfy({ $0 == 32 || $0 == 10 || $0 == 9 || $0 == 13 }) { return .waiting }
            start += above.utf8.count
        }
        guard let voice = replyPace() else { return .own }
        guard let at = voice.at else { return .voice(rate: voice.rate, limit: nil) }
        let bytes = text.utf8.count
        let (from, to) = (at.range.lowerBound - start, at.range.upperBound - start)
        if from >= bytes { return .voice(rate: voice.rate, limit: .infinity) }
        if to <= 0 { return .voice(rate: voice.rate, limit: 0) }
        func words(_ range: Range<Int>) -> Double { Double(WordPacer.wordCount(String(decoding: text.utf8.dropFirst(range.lowerBound).prefix(range.count), as: UTF8.self))) }
        let saying = max(0, from)..<min(bytes, to)
        return .voice(rate: voice.rate, limit: words(0..<saying.lowerBound) + at.heard * words(saying))
    }

    /// The run has ended, but its reply is still coming onto the screen: the voice is saying it, or a text part is not all shown yet.
    var isRevealing: Bool {
        guard phase == .idle, frozen == nil else { return false }
        if replyPace() != nil { return true }
        guard let parts = latestAssistant?.reply.parts else { return false }
        return revealed.contains { index, shown in index < parts.count && parts[index] != .text(shown) }
    }

    /// The person's own Stop: ends the run and drops spoken words still waiting to follow it.
    func stop() {
        interruptingDictation = nil
        interrupt()
    }

    /// Stop for one task's row: ends the run only while it is the turn recorded as `id`.
    func stop(turn id: TaskID) -> Bool {
        guard phase == .responding, turnID == id else { return false }
        stop()
        return true
    }

    /// Stops the voice, freezes the reply at the words already shown, and ends the run. A reply that had finished but was still being shown is cut where it was.
    func interrupt() {
        let revealing = isRevealing
        if frozen == nil, !revealed.isEmpty { frozen = revealed }
        onInterrupt?(); openTask?.cancel(); task?.cancel(); TaskControl.shared.release(TaskControl.chat); core.approvals.cancelAll(keeping: core.keepsApproval); closeBrowser()
        if revealing { cutFinishedReply() }
    }

    private func cutFinishedReply() {
        guard let shown = frozen, let index = messages.lastIndex(where: { $0.role == .assistant && !$0.isNote }) else { return }
        var reply = messages[index].reply
        guard reply.cut(toShown: shown) else { return }
        reply.finish(.stopped)
        messages[index].reply = reply
        let (id, status, blocks) = (messages[index].id, MessageRecord.Status(reply.end), reply.blocks)
        if let segment = activeSegmentID { runner.amendLastReply(in: segment, content: blocks, status: status) }
        Task { [sessions] in
            do { try await sessions.updateStatus(messageID: id, status: status, content: blocks) } catch { RickLog.error("Could not save the reply as cut short: \(error.localizedDescription)") }
        }
    }
    /// The last background task is done, and `closeBrowser` could not close the browser for it earlier.
    private func closeBrowserWhenIdle() {
        guard phase == .idle else { return }
        Task { [browser = core.toolSystem.browser] in await browser?.close() }
    }
    /// The browser is shared, so a background task still using it keeps it.
    private func closeBrowser() {
        guard core.delegate?.running.isEmpty ?? true else { return }
        Task { [browser = core.toolSystem.browser] in await browser?.close() }
    }
    func finishPendingResponse() async { await task?.value }
    /// Ends the reply in progress and lets the history mirror finish, so nothing writes into the data folder once it is erased.
    private func quiesce() async {
        suggester.clear()
        interrupt()
        await finishPendingResponse()
        await sessions.flushHistory()
    }
    func retryLast() {
        guard canRetry, let content = lastPrompt else { return }
        onUserSend?()
        start(content: content, retry: true)
    }
    func conversationDeleted(_ id: String) {
        guard id == activeSegmentID, phase == .idle else { return }
        resetConversation()
    }

    /// Clear all state tied to a conversation together, including retry metadata
    /// and drafts, so a new/deleted chat cannot inherit another chat's task.
    private func resetConversation() {
        if let activeSegmentID { runner.forget(activeSegmentID) }
        pendingReply = nil; flushReply()
        messages = []; lastPrompt = nil; activeSegmentID = nil; replyTarget = nil; editing = nil; pendingDelete = nil
        lastSkillName = nil; lastResumeCheckpointID = nil; unsentRun = nil
        _ = steer.drain(); queued = []
        draft = []; errorText = nil; contextNotice = nil
        suggester.chatMoved()
        draftID += 1
        closeBrowser()
    }

    /// The newest messages of a conversation, which the chat opens on; `showEarlier` pages back through the rest.
    func shownRows(of segment: String) async -> [DisplayMessage] {
        let stored = await sessions.recentMessages(inSegment: segment, limit: Self.shownMessages)
        noteEarlier(stored, of: segment)
        return DisplayMessage.rows(from: stored)
    }
    static let shownMessages = 100

    /// Where the transcript's oldest loaded row sits while older messages of that conversation may remain. Nil once the start is loaded.
    private(set) var earlier: (segment: String, before: Int)?
    /// The live conversation has messages above the transcript's first row.
    var hasEarlier: Bool { earlier != nil && earlier?.segment == activeSegmentID }
    @ObservationIgnored private var pagingEarlier = false

    /// A page shorter than `shownMessages` reached the conversation's start.
    private func noteEarlier(_ stored: [SessionManager.StoredMessage], of segment: String) {
        earlier = stored.count < Self.shownMessages ? nil : stored.first.map { (segment: segment, before: $0.seq) }
    }

    /// Pages the `shownMessages` stored before the oldest loaded row into the top of the transcript.
    /// Each page is one indexed read, O(log N + page) for N messages, and one prepend, O(rows shown), so a long history costs only what is paged in.
    func showEarlier() async {
        guard let page = earlier, page.segment == activeSegmentID, !pagingEarlier else { return }
        pagingEarlier = true
        defer { pagingEarlier = false }
        let stored = await sessions.recentMessages(inSegment: page.segment, before: page.before, limit: Self.shownMessages)
        // The conversation switched or reloaded meanwhile, so this page belongs to rows no longer shown.
        guard page.segment == activeSegmentID, earlier?.before == page.before else { return }
        let shown = Set(messages.map(\.id))
        messages.insert(contentsOf: DisplayMessage.rows(from: stored).filter { !shown.contains($0.id) }, at: 0)
        noteEarlier(stored, of: page.segment)
    }

    /// Another device or the direct link changed these chats. The model's copy of each is dropped so its next turn reads what the other device said, and the open chat is merged into the transcript.
    private func remoteChanged(_ segments: Set<String>) {
        segments.forEach(runner.forgetIfIdle)
        if phase == .idle { return scheduleRemoteMerge(full: activeSegmentID.map { segments.contains($0) } ?? false) }
        followStale = true
        if let active = activeSegmentID, segments.contains(active) { remoteStale = true }
    }

    /// The first change merges at once and later ones follow `mergeFloor` after the last merge, so a burst is one merge however many changes it holds. A change to another chat only looks for a newer main thread, one indexed read.
    private func scheduleRemoteMerge(full: Bool) {
        mergeWanted = (mergeWanted ?? false) || full
        remoteStale = false
        followStale = false
        guard remoteMerge == nil else { return }
        remoteMerge = Task { [self] in
            defer { remoteMerge = nil }
            while let merge = mergeWanted {
                if let lastMerge { try? await Task.sleep(until: lastMerge + Self.mergeFloor, tolerance: .milliseconds(100), clock: .continuous) }
                guard !Task.isCancelled else { return }
                mergeWanted = nil
                lastMerge = .now
                await mergeStored(full: merge)
            }
        }
    }

    /// Brings the transcript in line with the store: rows already shown keep their text and reveal state and only refresh their reactions, rating and quick replies, new rows join in order,
    /// and rows deleted elsewhere go. Nothing is touched while a turn runs; it is merged when the turn ends. O(shownMessages) here and O(rows log N) in the database; only rows not shown are built.
    private func mergeStored(full: Bool) async {
        guard phase == .idle else { if full { remoteStale = true } else { followStale = true }; return }
        // The main thread is shared, so a newer one that arrived wins unless a side chat or a draft is open; the person is never moved mid-turn.
        if !isComposing, let newest = await sessions.newerMainThread(than: activeSegmentID), phase == .idle, !isComposing { return continueConversation(segmentID: newest) }
        guard full, let segment = activeSegmentID else { return }
        let fresh = await sessions.recentMessages(inSegment: segment, limit: Self.shownMessages).filter(DisplayMessage.isRow)
        let freshIDs = Set(fresh.map(\.id))
        let gone = await sessions.missing(ofMessages: messages.map(\.id).filter { !freshIDs.contains($0) })
        guard segment == activeSegmentID else { return }
        guard phase == .idle else { remoteStale = true; return }
        let shown = Dictionary(messages.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let merged = fresh.map { item -> DisplayMessage in
            guard var kept = shown[item.id] else { return DisplayMessage.row(item) }
            if kept.reactions != item.reactions { kept.reactions = item.reactions }
            if kept.rating != item.rating { kept.rating = item.rating }
            if kept.quickReplies != item.quickReplies { kept.quickReplies = item.quickReplies }
            return kept
        }
        // Rows above the newest page stay, as do rows a task note added meanwhile.
        let start = messages.firstIndex { freshIDs.contains($0.id) } ?? messages.count
        let next = messages[..<start].filter { !gone.contains($0.id) } + merged + messages[start...].filter { !freshIDs.contains($0.id) && !gone.contains($0.id) }
        if next != messages { messages = next }
    }

    func continueConversation(segmentID: String) {
        guard phase == .idle else { return }
        phase = .switching
        task = Task {
            defer { phase = .idle; task = nil }
            let stored: [SessionManager.StoredMessage]
            do { stored = try await sessions.resumeConversation(segmentID, limit: Self.shownMessages) }
            catch { errorText = Self.storageFailure(error); return }
            resetConversation()
            runner.forget(segmentID)
            messages = DisplayMessage.rows(from: stored)
            noteEarlier(stored, of: segmentID)
            activeSegmentID = segmentID
            lastPrompt = stored.compactMap(\.transcriptMessage).last(where: { $0.role == .user })?.content
            lastSkillName = nil
            errorText = nil
            contextNotice = nil
        }
    }
}
