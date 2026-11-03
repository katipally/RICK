import AppKit
import FoundationModels
import Observation
import RChat
import REngine
import RHome
import RModels
import RStore
import RTools

struct DisplayMessage: Identifiable, Equatable {
    let id: String
    let role: MessageRole
    let images: [ImageSource]
    /// A user message in the order it was written, with attachments and mentions as chips. Empty for a reply.
    let segments: [ComposerSegment]
    var reply: Reply { didSet { version &+= 1 } }
    private var version = 0

    init(id: String, role: MessageRole, images: [ImageSource] = [], segments: [ComposerSegment] = [], reply: Reply = Reply()) {
        self.id = id; self.role = role; self.images = images; self.segments = segments; self.reply = reply
    }

    /// What the bubble draws. A message that is only images shows just its thumbnails, and an image saved before names existed has no chip.
    var bubbleSegments: [ComposerSegment] {
        guard segments.contains(where: { !$0.isImage }) else { return [] }
        return segments.filter { if case .attachment(let attachment) = $0 { attachment.image?.name != nil || attachment.image == nil } else { true } }
    }

    var text: String { reply.text }
    /// `!text.isEmpty` without joining the segments.
    var hasText: Bool { reply.parts.contains { if case .text(let text) = $0 { !text.isEmpty } else { false } } }
    var thinking: String { reply.thinking }
    var isStreaming: Bool { reply.end == nil }

    /// Rows are compared by identity and edit count so a large attachment is never re-compared per update.
    static func == (lhs: DisplayMessage, rhs: DisplayMessage) -> Bool { lhs.id == rhs.id && lhs.version == rhs.version }

    static func user(id: String, content: [ContentBlock]) -> DisplayMessage {
        let segments = ComposerSegment.segments(from: content)
        return DisplayMessage(id: id, role: .user, images: content.compactMap { if case .image(let i) = $0 { i } else { nil } },
                              segments: segments, reply: Reply(text: ComposerSegment.labelText(of: segments)))
    }

    static func rows(from stored: [SessionManager.StoredMessage]) -> [DisplayMessage] {
        stored.filter { $0.kind == "chat" && ($0.role == .user || $0.role == .assistant) }.map { item in
            guard item.role == .assistant else { return .user(id: item.id, content: item.content) }
            return DisplayMessage(id: item.id, role: item.role, reply: item.reply)
        }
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
    var messages: [DisplayMessage] = []
    /// The message being written, in order. Attachments and mentions sit between the text runs.
    var draft: [ComposerSegment] = []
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
    var errorText: String?
    var contextNotice: String?
    /// The notice is a retry line, which ends with the next sign of progress.
    @ObservationIgnored private var retryShown = false
    private var lastSkillName: String?
    /// The finished-tasks line the last message carried. Asking for it clears it, so a retry reuses this copy instead of losing it.
    private var lastReportLine = ""
    private var lastResumeCheckpointID: String?
    private(set) var phase: Phase = .idle
    /// Live "what Rick is doing" for the compact notch and the chat. Held for `minimumWorking` so fast replies still show it.
    private(set) var foregroundStatus: WorkingStatus?
    @ObservationIgnored private var workingSince = ContinuousClock.now
    private var holdTask: Task<Void, Never>?
    /// False once the run has ended, while its status is still being held for `minimumWorking`.
    var canStop: Bool { foregroundStatus != nil && holdTask == nil }
    static let minimumWorking = Duration.milliseconds(500)
    /// Counts runs so a late open request from an earlier run is dropped.
    private(set) var runID = 0
    /// Asks the notch to open for the first answer text; the run it belongs to comes with it.
    @ObservationIgnored var onOpenRequest: ((Int) -> Void)?
    @ObservationIgnored private var openTask: Task<Void, Never>?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var transcript: [NeutralMessage] = []
    /// The summary a local turn wrote for the start of `transcript`, kept so later turns reuse it instead of folding again.
    @ObservationIgnored private let folds = FoldMemory()
    @ObservationIgnored private var pendingSave: Task<Void, Never>?
    private(set) var activeSegmentID: String?
    /// Messages sent during a reply. They join it at the next safe step, or start the next turn if the reply ends first.
    @ObservationIgnored private let steer = SteerQueue()
    private(set) var queued: [SteerQueue.Item] = []
    /// Queued messages that were spoken, so a reply to them is said aloud even when they start the next run.
    @ObservationIgnored private var voiceQueued: Set<Int> = []
    /// Runs the queue started from spoken messages. The run comes with it.
    @ObservationIgnored var onVoiceRun: ((Int) -> Void)?
    /// Sees every event of a run before the store handles it. The run comes with it.
    @ObservationIgnored var onReplyEvent: ((Int, RickEvent) -> Void)?
    /// Fires when a message from the person is accepted, whether it starts a reply or joins one.
    @ObservationIgnored var onUserSend: (() -> Void)?
    private var lastPrompt: [ContentBlock]?
    private static let appleSkillTokens = 2_000
    /// The memory block of the current chat, read when its first message is sent and never again, so the prompt prefix holds.
    @ObservationIgnored private var frozenMemory: (segmentID: String, block: String)?

    init(core: RickCore, sessions: SessionManager) {
        self.core = core; self.sessions = sessions
        core.backgroundTasks.onAllSettled = { [weak self] in self?.closeBrowserWhenIdle() }
    }
    var canSend: Bool { phase == .idle && !draft.isBlank }
    var hasDraft: Bool { draft.hasContent }
    var latestAssistant: DisplayMessage? { messages.last { $0.role == .assistant } }
    var canRetry: Bool { phase == .idle && lastPrompt != nil && unsentRun != runID }
    /// The error banner offers Retry only for this; other errors leave a good reply alone.
    var newestReplyFailed: Bool { if case .failed = messages.last?.reply.end { true } else { false } }
    /// The newest reply ended on its own: not stopped, interrupted or failed. Your own message, which counts as complete, is not a reply.
    var endedCleanly: Bool {
        guard let last = messages.last, last.role == .assistant else { return false }
        return switch last.reply.end {
        case .complete?, .cutOff?: true
        default: false
        }
    }
    /// The run ended without an answer: a reply that failed, or an error before one began. The pill offers Retry (unless the message was never saved) until it is dismissed or another run starts.
    var showsFailure: Bool {
        dismissedRun != runID && (unsentRun == runID || canRetry && (newestReplyFailed || (messages.last?.role == .user && errorText != nil)))
    }
    private var dismissedRun: Int?
    /// The run whose message failed before it was saved: its text is back in the composer, so there is nothing to retry.
    private var unsentRun: Int?
    func dismissFailure() { dismissedRun = runID; errorText = nil }

    /// Sends a message to the running reply, which cuts its current step short and takes the message in. A lone "stop" stops the reply instead.
    /// False when nothing is running, the queue is full, or the message is longer than the queue keeps.
    @discardableResult
    func queue(_ text: String, byVoice: Bool = false) -> Bool {
        guard phase == .responding else { return false }
        if SpokenStop.matches(text) { interrupt(); return true }
        guard text.trimmingCharacters(in: .whitespacesAndNewlines).count <= SteerQueue.maxCharacters else {
            errorText = "That message is too long to send while Rick is replying. Wait for the reply, or shorten it."
            return false
        }
        guard let item = steer.push(text) else { return false }
        if byVoice { voiceQueued.insert(item.id) }
        queued = steer.pending
        onUserSend?()
        return true
    }

    /// Sends the composer's draft to the running reply, mentions as the text the model reads. The draft stays unless all of it was queued.
    func queueDraft() {
        if draft.contains(where: { if case .attachment = $0 { true } else { false } }) {
            errorText = "Attachments can’t join a reply in progress. Remove them, or wait for the reply."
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
        let spoken = items.contains { voiceQueued.contains($0.id) }
        voiceQueued = []
        queued = []
        guard !items.isEmpty else { return }
        let text = SteerQueue.joined(items)
        let held = draft
        if !failed {
            start(content: [.text(text)], unsent: [.text(text)])
            if spoken, phase == .responding { onVoiceRun?(runID) }
        }
        draft = phase == .responding ? held : ([.text(held.text.isEmpty ? text : text + "\n\n")] + held).normalized
    }

    func addAttachment(_ attachment: Attachment) { if phase == .idle { draft += [.attachment(attachment), .text(" ")] } }
    func appendText(_ text: String) { draft.appendText(text) }
    /// `offset` counts characters of the draft's text; chips already at that spot stay before the new ones.
    func insert(_ segments: [ComposerSegment], atTextOffset offset: Int) { draft.insert(segments, atTextOffset: offset) }

    func send() {
        guard canSend else { return }
        onUserSend?()
        start(content: ComposerSegment.blocks(from: draft))
    }

    /// Sends a card's button press as the user's next message. False when a reply is still running or no model is ready, so the press can be tried again.
    func sendWidgetPress(_ text: String) -> Bool {
        guard phase == .idle, core.canChat else { return false }
        onUserSend?()
        start(content: [.text(text)])
        return true
    }

    /// Sends dictated text as its own message and leaves a typed draft and attachments alone.
    /// When it cannot be sent the text is kept in the composer instead.
    func sendDictation(_ text: String) -> Bool {
        if phase == .idle, SpokenStop.matches(text) { return true }
        let held = draft
        var withWords = held
        withWords.appendText(held.text.isEmpty ? text : " " + text)
        let sent: Bool
        if phase == .responding { sent = queue(text, byVoice: true) } else { start(content: [.text(text)], unsent: withWords); sent = phase == .responding }
        draft = sent ? held : withWords
        return sent
    }

    var canResumeTask: Bool { phase == .idle && draft.isBlank && core.canChat }

    func resumeTask(_ record: TaskRecord) {
        guard canResumeTask, !record.status.isWorking, record.status != .completed else { return }
        onUserSend?()
        start(content: [.text("Resume saved task: " + record.goal)], resuming: record.id)
    }

    /// `unsent` is what goes back into the composer if the message cannot be saved; it defaults to the current draft.
    private func start(content: [ContentBlock], retry: Bool = false, resuming checkpointID: String? = nil, unsent: [ComposerSegment]? = nil) {
        guard phase == .idle else { return }
        let resumeID = retry ? lastResumeCheckpointID : checkpointID
        let readOnlyDesktop = DesktopRequestPolicy.requiresReadOnly(content.typedWords)
        let mentioned = Self.skillName(in: content)
        let skillName = resumeID == nil ? (retry ? (lastSkillName ?? mentioned) : mentioned) : nil
        let pickedSkill = core.enabledSkills.first { $0.name == skillName }
        if let skillName, pickedSkill == nil {
            errorText = "Skill ‘\(skillName)’ is disabled or unavailable. Enable it in Settings."
            return
        }
        core.refreshModelStatus()
        guard core.canChat else {
            errorText = core.modelStatus.detail
            return
        }
        phase = .responding
        core.skillReviewer.cancel()
        runID += 1
        beginWorking()
        errorText = nil
        contextNotice = nil
        let restore = unsent ?? draft
        draft = []
        if unsent == nil { draftID += 1 } // dictation hands the same draft back
        let run = runID
        task = Task { [weak self] in
            guard let self else { return }
            var settledFailed = false
            defer { self.core.approvals.cancelAll(keeping: self.core.keepsApproval); self.phase = .idle; self.task = nil; self.endWorking(); self.settleQueue(failed: settledFailed || Task.isCancelled) }
            var live: (id: String, index: Int)?
            var engine: ChatEngine?
            var reply = Reply()
            var failure: String?
            var cutOff = false
            var userPersisted = retry
            var localBackend: DeferredBackend?
            var computer: ComputerTurn?
            var remote: @Sendable () async -> LocalBackend? = { nil }
            var recorder: TurnRecorder?
            // Started first so the servers connect while the database and model load.
            var preparing: Task<SkillMCPPlan, Never>?
            do {
                if !readOnlyDesktop, let pickedSkill, !pickedSkill.mcp.isEmpty { preparing = Task { await core.mcp.prepare(pickedSkill.mcp) } }
                if retry {
                    if let activeSegmentID { try await sessions.resumeSegment(activeSegmentID) }
                    if transcript.last?.role == .assistant { transcript.removeLast() }
                    if let last = messages.last, last.role == .assistant {
                        try await sessions.deactivateMessage(last.id)
                        messages.removeLast()
                    }
                }
                let context = try await sessions.beginUserTurn()
                activeSegmentID = context.segmentID
                if context.startedNewSegment { transcript = []; messages = []; folds.reset() }
                if !retry {
                    let userID = try await sessions.append(role: .user, content: content, status: .complete)
                    userPersisted = true
                    lastPrompt = content
                    transcript.append(NeutralMessage(role: .user, content: content))
                    messages.append(.user(id: userID, content: content))
                }
                lastPrompt = content
                lastSkillName = skillName
                lastResumeCheckpointID = resumeID
                try Task.checkCancellation()
                let local = core.deferredModel()
                localBackend = local.backend
                try Task.checkCancellation()
                var routedModel: RoutedChatModel?
                var answered: (model: String, provider: String)?
                var providerChanged = false
                // What really answered is known only once routing has started a model, and after a fallback it is not what started first.
                func recordAnswer() async throws {
                    guard let live else { return }
                    let now = await core.answer(of: routedModel, local: local.backend)
                    guard let now, now != answered ?? ("", "") else { return }
                    answered = now
                    reply.apply(.answered(model: now.model, provider: now.provider))
                    providerChanged = true
                    try await sessions.updateStatus(messageID: live.id, status: .streaming, model: now.model, provider: now.provider)
                }
                let id = try await sessions.append(role: .assistant, content: [], status: .streaming)
                messages.append(DisplayMessage(id: id, role: .assistant))
                live = (id, messages.count - 1)
                if resumeID == nil {
                    recorder = await TurnRecorder.begin(goal: content.compactMap { switch $0 { case .text(let text): text; case .mention(let mention): mention.text; default: nil } }.joined(separator: "\n\n"), store: core.taskStore)
                }
                let waiting = preparing
                let plan = await withTaskCancellationHandler { await waiting?.value } onCancel: { waiting?.cancel() }
                try Task.checkCancellation()
                let userWords = transcript.last { $0.role == .user }?.content
                    .typedWords ?? ""
                let skillNote = pickedSkill.map { "\nThe user selected \($0.name). Follow this workflow within the user's request and available tools:\n\($0.instructions(maxTokens: Self.appleSkillTokens))" } ?? ""
                let notes = await memoryBlock(segment: context.segmentID, query: userWords, contextTokens: local.backend.contextSize)
                let intent = TurnIntent.classify(userWords, history: transcript, desktop: readOnlyDesktop || pickedSkill != nil)
                if !retry || lastReportLine.isEmpty { lastReportLine = core.backgroundTasks.takeReportLine() }
                let turnContext = [RickTools.nowLine(now: .now, calendar: core.toolSystem.calendar), intent == .desktop ? ScreenContextMonitor.shared.targetHint : "", lastReportLine]
                    .filter { !$0.isEmpty }.joined(separator: "\n")
                // The message keeps its context line, so the next turn replays it unchanged and the prompt prefix holds.
                if !turnContext.isEmpty, let latest = transcript.lastIndex(where: { $0.role == .user }) { transcript[latest].context = turnContext }
                let kit = await core.turnKit(local: local.backend, localSeesImages: local.seesImages, messages: transcript, turnContext: turnContext, userWords: userWords, taskID: recorder?.taskID,
                                             caller: "chat", readOnly: readOnlyDesktop, waits: core.waitStore, tasks: core.delegate, plan: plan, skillNote: skillNote, notes: notes, stop: { [weak self] in self?.interrupt() })
                var request = kit.request
                request.folds = folds
                let trace = kit.trace, turn = kit.computer
                computer = turn
                remote = kit.remote
                let model: any ChatModel
                if let resumeID { model = turn.modelForResumingTask(resumeID) }
                else {
                    let fits = kit.fits, queue = steer
                    let routed = await core.routed(request, local: local.backend, localSeesImages: local.seesImages, adapt: fits.adapt) {
                        FoundationChatModel(backend: $0, tools: RecoveringTools.wrap(fits.fit(window: $0.contextSize).tools), trace: trace, steer: queue)
                    }
                    model = routed.model
                    routedModel = routed.model
                    request = routed.request
                }
                var lastCheckpoint = ContinuousClock.now
                let running = ChatEngine(model: model)
                engine = running
                for await event in running.run(request) {
                    onReplyEvent?(run, event)
                    track(event)
                    try await recordAnswer()
                    if retryShown, !isRetry(event) { contextNotice = nil; retryShown = false }
                    var stepBoundary = false
                    var changed = true
                    switch event {
                    case .textSnapshot, .thinkingSnapshot: reply.apply(event); await recorder?.record(event)
                    case .toolStarted, .toolFinished: reply.apply(event); await recorder?.record(event); stepBoundary = true
                    case .notice(let text): contextNotice = text; changed = false
                    case .retrying(let attempt, let seconds, let reason): contextNotice = "Retrying in \(seconds) s, attempt \(attempt): \(reason)."; retryShown = true; changed = false
                    case .steered(let text):
                        queued = steer.pending
                        reply.finish(.complete)
                        publish(reply, to: live)
                        let blocks = reply.blocks
                        await pendingSave?.value
                        if let live { try await sessions.updateStatus(messageID: live.id, status: .complete, content: blocks) }
                        if let message = transcriptMessage(role: .assistant, content: blocks, status: .complete) { transcript.append(message) }
                        let userID = try await sessions.append(role: .user, content: [.text(text)], status: .complete)
                        transcript.append(NeutralMessage(role: .user, content: [.text(text)]))
                        messages.append(.user(id: userID, content: [.text(text)]))
                        let nextID = try await sessions.append(role: .assistant, content: [], status: .streaming, model: answered?.model, provider: answered?.provider)
                        messages.append(DisplayMessage(id: nextID, role: .assistant))
                        live = (nextID, messages.count - 1)
                        reply = reply.continued()
                        await recorder?.record(event)
                    case .widget, .widgetUpdate, .image: reply.apply(event); await recorder?.record(event); stepBoundary = true
                    case .childStarted, .childEnded: await recorder?.record(event); changed = false
                    case .failed(let error): failure = error; changed = false
                    case .cutOff: cutOff = true; changed = false
                    default: changed = false
                    }
                    if changed || providerChanged { publish(reply, to: live); providerChanged = false }
                    if stepBoundary || ContinuousClock.now - lastCheckpoint >= .seconds(1) {
                        lastCheckpoint = .now
                        checkpoint(reply, id: live?.id)
                    }
                }
                try await recordAnswer()
            } catch is CancellationError {
            } catch {
                failure = error.localizedDescription
                if !userPersisted { (draft, unsentRun) = (restore, runID) }
            }
            preparing?.cancel()
            // Stop returns from the stream before the model or a tool has unwound; a new turn must not overlap it.
            if let engine, !(await engine.stop(timeout: .seconds(5))) {
                RickLog.error("The model was still running 5 seconds after the response ended; continuing without it.")
            }
            computer?.finish()
            // Stop cancels this task, so cancellation is read once, here.
            let stopped = Task.isCancelled
            // Stop ends the stream with undelivered snapshots dropped; the engine still holds the newest.
            if stopped, let engine {
                for event in [RickEvent.textSnapshot(text: engine.latestText), .thinkingSnapshot(text: engine.latestThinking)] { reply.apply(event); await recorder?.record(event) }
            }
            settledFailed = failure != nil
            guard let live else {
                if let failure { errorText = failure }
                return
            }
            let liveID = live.id
            if !stopped, failure == nil, reply.text.isEmpty {
                failure = "The local model returned no answer. Try again or start a new conversation."
            }
            settledFailed = failure != nil
            let end: ReplyEnd = stopped ? .stopped : failure.map(ReplyEnd.failed) ?? (cutOff ? .cutOff : .complete)
            reply.finish(end)
            if let recorder {
                // A turn that set a wait leaves its task waiting: the engine checks it in code and continues the task when it ends.
                var parked = false
                if end == .complete { parked = await core.waitStore.park(recorder.taskID, recorder: recorder, text: reply.text, store: core.taskStore) }
                if !parked {
                    _ = try? await core.waitStore.cancelAll(of: recorder.taskID, reason: "The task ended.")
                    await recorder.finish(end)
                }
            }
            publish(reply, to: live)
            let status = MessageRecord.Status(reply.end)
            let blocks = reply.blocks
            // An independent task so database cancellation cannot discard the partial answer.
            let previous = pendingSave
            let save = Task.detached { [sessions] in
                await previous?.value
                try await sessions.updateStatus(messageID: liveID, status: status, content: blocks)
            }
            do { try await save.value }
            catch { errorText = "Couldn’t save the response: " + error.localizedDescription }
            pendingSave = nil
            if let message = transcriptMessage(role: .assistant, content: blocks, status: status) { transcript.append(message) }
            if let localBackend, let backend = await core.reviewBackend(remote: remote, local: localBackend) { scheduleSkillReview(reply, content: content, backend: backend) }
        }
    }

    /// The skill the message picks: a skill chip anywhere in it, else `$name` as the first word of its text.
    static func skillName(in content: [ContentBlock]) -> String? {
        for case .mention(let mention) in content where mention.kind == .skill { return mention.name }
        return RickSkill.invocation(in: content.compactMap { if case .text(let text) = $0 { text } else { nil } }.joined(separator: " "))
    }

    /// Runs after the reply is saved and shown; the reviewer decides whether the turn is worth it.
    private func scheduleSkillReview(_ reply: Reply, content: [ContentBlock], backend: LocalBackend) {
        let steps = reply.parts.compactMap { if case .tool(let step) = $0 { step } else { nil } }
        let request = content.typedWords
        core.skillReviewer.schedule(SkillReview.Turn(request: request, steps: steps, reply: reply.text), end: reply.end, backend: backend)
    }

    private func memoryBlock(segment: String, query: String, contextTokens: Int) async -> String {
        if let frozenMemory, frozenMemory.segmentID == segment { return frozenMemory.block }
        let block = await core.memoryNote(matching: query, contextTokens: contextTokens)
        frozenMemory = (segment, block)
        return block
    }

    private func publish(_ reply: Reply, to live: (id: String, index: Int)?) {
        guard let live, messages.indices.contains(live.index), messages[live.index].id == live.id else { return }
        messages[live.index].reply = reply
    }

    /// Saves partial progress without waiting; saves run in order so the final one always lands last.
    private func checkpoint(_ reply: Reply, id: String?) {
        guard let id else { return }
        let blocks = reply.blocks
        let previous = pendingSave
        pendingSave = Task.detached { [sessions] in
            await previous?.value
            try? await sessions.updateStatus(messageID: id, status: .streaming, content: blocks)
        }
    }

    func beginWorking() {
        holdTask?.cancel(); holdTask = nil
        workingSince = .now
        foregroundStatus = .thinking
    }

    /// Opens after the status has shown for `minimumWorking`, so fast replies still show it.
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
        if case .textSnapshot(let text) = event, !text.isEmpty, holdTask == nil,
           let status = foregroundStatus, status != .writing { requestOpen() }
        switch event {
        case .turnEnded, .failed: endWorking()
        default:
            guard foregroundStatus != nil, holdTask == nil, let status = WorkingStatus(event), status != foregroundStatus else { return }
            foregroundStatus = status
        }
    }

    func endWorking() {
        guard foregroundStatus != nil, holdTask == nil else { return }
        let remaining = Self.minimumWorking - (ContinuousClock.now - workingSince)
        guard remaining > .zero else { foregroundStatus = nil; return }
        holdTask = Task { [weak self] in
            try? await Task.sleep(for: remaining)
            guard !Task.isCancelled else { return }
            self?.foregroundStatus = nil
            self?.holdTask = nil
        }
    }

    func interrupt() { openTask?.cancel(); task?.cancel(); core.approvals.cancelAll(keeping: core.keepsApproval); closeBrowser() }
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
        transcript = []; messages = []; folds.reset(); lastPrompt = nil; activeSegmentID = nil
        lastSkillName = nil; lastReportLine = ""; lastResumeCheckpointID = nil; unsentRun = nil
        _ = steer.drain(); queued = []
        draft = []; errorText = nil; contextNotice = nil
        draftID += 1
        closeBrowser()
    }

    func newSession() {
        guard phase == .idle else { return }
        phase = .switching
        task = Task {
            defer { phase = .idle; task = nil }
            do {
                try await sessions.closeCurrentSegment()
                resetConversation()
            } catch { errorText = error.localizedDescription }
        }
    }
    func continueConversation(segmentID: String) {
        guard phase == .idle else { return }
        phase = .switching
        task = Task {
            defer { phase = .idle; task = nil }
            let stored: [SessionManager.StoredMessage]
            do { stored = try await sessions.resumeConversation(segmentID) }
            catch { errorText = error.localizedDescription; return }
            let context = await sessions.modelTranscript(from: stored)
            resetConversation()
            messages = DisplayMessage.rows(from: stored)
            transcript = context
            activeSegmentID = segmentID
            lastPrompt = transcript.last(where: { $0.role == .user })?.content
            lastSkillName = nil
            errorText = nil
            contextNotice = nil
        }
    }
}
