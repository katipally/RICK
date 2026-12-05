import Foundation
import RChat
import RCore
import RHome
import RStore
import RToolsCore
import os

public struct TurnJob: Sendable {
    public var taskID: TaskID?
    /// Where the turn came from. It decides the few things a surface may not have: see `TurnSource`.
    public var source: TurnSource
    public var prompt: String
    /// The message the model answers: the prompt, and any pictures or mentions that came with it.
    public var content: [ContentBlock]
    /// What the person typed for this turn, and nothing a model, a card, a wait or a watch wrote. It alone widens the workspace and lets `memory save` skip a prompt.
    public var userWords: String
    /// What decides the turn's kind and the memories it reads when `userWords` is empty, as a background task's brief or a watch's instructions do. It widens nothing.
    public var intentWords: String?
    /// The messages before this one. A turn that belongs to a conversation has them filled in by the runner.
    public var history: [NeutralMessage]
    /// Limits the person asked for, or nil for the defaults.
    public var budget: TurnBudget?
    /// Whether a turn with a set `budget` still takes the long limits once it drives the computer, as a long job's turns do inside their time slice.
    public var lengthens = false
    /// Where the person asked for this task to run, or nil for the route chosen in Settings.
    public var model: ModelArgument?
    /// What the person has seen so far of each text part of the reply, by the part's index, or nil when no one is watching it. A stopped or steered reply keeps no more than this.
    public var revealed: @Sendable () async -> [Int: String]?
    /// Messages sent to this task while it runs. The turn loop drains it between rounds.
    public var steer: SteerQueue
    /// The prompt was written earlier by someone else, as a watch's is, so it cannot count as the user's words in this turn: it names no folder as theirs and asks for no memory.
    public var storedPrompt: Bool
    /// The skill the message picked, by name.
    public var skill: String?
    /// A saved worker task to carry on from its checkpoint instead of answering the message.
    public var resuming: TaskID?
    /// The `WorkerRole` id of a crew helper's turn, which limits the tools it is built with.
    public var role: String?
    /// Set when the prompt is a brief the model wrote, so what the turn may send to starts from this and not from the brief.
    public var trust: TrustSeed?
    /// The conversation this turn belongs to, or nil for a turn that keeps none. Filled in by the runner.
    public var conversation: String?
    /// The side chat's title and pinned facts, when the conversation is one. Filled in by the runner.
    public var chatNote: String?
    /// How the conversation stood before this turn: what it ended with and how long the person was away. Filled in by the runner.
    public var thread: SessionManager.ThreadState?
    /// The summary the conversation's earlier turns were folded into, once there is one. Filled in by the runner.
    public var foldSummary: String?
    /// A long job's goal note and latest progress, added to the instructions so a context squeeze never folds them.
    public var pinned: String?
    /// A long job's progress notes. They come from earlier replies, so they go in as labeled data with the turn's context and never into the instructions.
    public var pinnedNotes: String?
    /// Tokens the earlier turns of the same long job were billed for, taken off this turn's allowance so the job shares one.
    public var spentBefore = 0
    /// A screenshot of the window the person was looking at when they began speaking. It is sent only when the turn's route already reads images, and it is never saved with the message.
    public var glance: ImageSource?
    /// The front-app line read together with `glance`, so the two describe the same moment. A turn without it reads the front app when it is prepared.
    public var front: String?
    /// The numbered controls of the window in `glance`, one per line, as `ControlsMap.prompt` writes them. Read with the picture, so the two describe the same moment.
    public var glanceControls: String?
    /// The person asked for a tour of the screen: with a glance, the model walks across it part by part and points at each.
    public var explain = false
    /// The medium the message arrived on. A phone turn is a `.notch` turn in every other respect.
    public var channel = TurnChannel.notch
    /// The stored message of the person this turn answers, filled by the surface after `open`. Nil for watches, tasks and continuations.
    public var messageID: String?
    /// What the turn's cost is charged to, and the `provider:model-id` priced when the model that answered is not known. Nil charges nothing.
    public var spend: (tag: SpendTag, model: String)?
    /// Told what the turn cost in US dollars, once it is priced and before `beforeEnd`.
    public var charged: (@Sendable (Double) async -> Void)?
    /// How a watch run's `watch_report` reaches whoever runs it. The surface that builds the tools hands it to `ToolSystem.watchReport`.
    public var watchReport: (@Sendable (WatchOutcome, String, String?) async -> Void)?

    public init(taskID: TaskID?, source: TurnSource, prompt: String, content: [ContentBlock]? = nil, userWords: String, intentWords: String? = nil, history: [NeutralMessage] = [], budget: TurnBudget? = nil,
                model: ModelArgument? = nil, revealed: @escaping @Sendable () async -> [Int: String]? = { nil }, steer: SteerQueue = SteerQueue(), storedPrompt: Bool = false, skill: String? = nil, resuming: TaskID? = nil, role: String? = nil) {
        self.taskID = taskID; self.source = source; self.prompt = prompt; self.content = content ?? [.text(prompt)]; self.userWords = userWords; self.intentWords = intentWords; self.history = history
        self.budget = budget; self.model = model; self.revealed = revealed; self.steer = steer; self.storedPrompt = storedPrompt; self.skill = skill; self.resuming = resuming; self.role = role
    }
}

extension TurnSource {
    /// The source of a task by where it came from: a background task, a watch, or anything a client started. A run of a retired routine reads as a background task.
    public init(origin: String) { self = [TaskRecord.backgroundOrigin, TaskRecord.crewOrigin, "routine"].contains(origin) ? .task : origin == TurnSource.watch.rawValue ? .watch : .cli }
}

/// What a turn shows a surface as it goes. Updates arrive in order, on the caller's actor.
public enum TurnUpdate: Sendable {
    /// Every event of the model's turn, before the runner acts on it.
    case event(RickEvent)
    /// A message the person sent during the reply was stored as its own message.
    case userMessage(id: String, content: [ContentBlock])
    /// A new reply message began: the first of the turn, or the one after a steered message.
    case replyStarted(id: String)
    /// The reply message now reads like this.
    case reply(id: String, Reply)
}

public struct TurnResult: Sendable {
    public var end: ReplyEnd
    /// Why the turn failed, or nil when it did not.
    public var failure: String?
    /// Set when the finished reply could not be saved.
    public var saveError: String?
    /// Whether a reply message exists in the conversation to show the failure.
    public var replyStored: Bool
    /// How the model said the turn ended, or nil when it did not get that far.
    public var outcome: TurnOutcome?
}

/// The one loop every surface runs a turn through: the Notch, the voice, the command line, background tasks and watches. It owns the conversation's history (with the summary a local turn wrote for it),
/// stores the messages, drives the model, records the task, parks a turn that set a wait or asked a question, and ends it the same way for all of them.
/// A surface supplies only what is its own: how it shows the updates, and a `prepare` that builds the model and tools.
public final class TurnRunner: Sendable {
    /// Starts the message of a failure that came from the model being unreachable. Clients read the task's `modelUnavailable` outcome, not this text.
    public static let modelUnavailablePrefix = "Model unavailable: "

    /// Which conversation a message joins.
    public enum Target: Sendable {
        /// The live one, which a long idle gap starts anew.
        case live
        /// A conversation of its own, such as the command line's.
        case new
        case existing(String)
        /// A conversation whose turn goes on from its last reply, so no message is added.
        case continuing(String)
        /// The live one, with its last reply taken back so the message is answered again.
        case retry(String)
    }

    public struct Opened: Sendable {
        public let segmentID: String
        /// The conversation is a new one, so a surface drops the rows it showed.
        public let startedNew: Bool
        /// The stored message of the person, or nil on a retry, which keeps the one it has.
        public let userMessageID: String?
        /// The reply a retry took back.
        public let removedReplyID: String?
    }

    /// The most conversations kept in memory. A history holds its pictures, so this stays small; one that is dropped reloads from the store.
    private static let kept = 4
    /// How many of a conversation's newest messages a retry looks through for the reply to take back.
    private static let retryLookback = 20
    static let noAnswer = "The model returned no answer. Try again or start a new conversation."

    private struct Conversation {
        var transcript: [NeutralMessage] = []
        let folds: FoldMemory
        var busy = false
        /// Another device changed the conversation while a reply was writing into it.
        var stale = false
    }

    private struct State {
        var sessions: SessionManager?
        var ended: (@Sendable (TaskID) async -> Void)?
        var folded: (@Sendable (String) async -> Void)?
        /// Least recently used first.
        var order: [String] = []
        var conversations: [String: Conversation] = [:]

        /// Marks `id` the most recently used. False when it is not held.
        mutating func touch(_ id: String) -> Bool {
            guard conversations[id] != nil else { return false }
            order.removeAll { $0 == id }; order.append(id)
            return true
        }

        mutating func install(_ conversation: Conversation, for id: String) {
            conversations[id] = conversation
            order.removeAll { $0 == id }; order.append(id)
            while order.count > TurnRunner.kept, let idle = order.first(where: { conversations[$0]?.busy == false }) {
                conversations[idle] = nil; order.removeAll { $0 == idle }
            }
        }

        /// False when a reply is already writing into the conversation.
        mutating func claim(_ id: String) -> Bool {
            guard conversations[id]?.busy == false else { return false }
            conversations[id]?.busy = true
            return true
        }
    }

    public typealias Prepare = @Sendable (TurnJob) async throws -> PreparedTurn
    private let state: OSAllocatedUnfairLock<State>
    private let store: TaskStore
    private let waits: WaitStore?
    private let prepare: Prepare
    private let spend: SpendLedger?
    /// The owner's price file, which wins over `PriceTable`.
    private let prices: URL?

    public init(store: TaskStore, waits: WaitStore?, sessions: SessionManager? = nil, spend: SpendLedger? = nil, prices: URL? = nil, prepare: @escaping Prepare) {
        self.store = store; self.waits = waits; self.prepare = prepare; self.spend = spend; self.prices = prices
        state = OSAllocatedUnfairLock(initialState: State(sessions: sessions))
    }

    public func attach(_ sessions: SessionManager) { state.withLock { $0.sessions = sessions } }
    public var sessions: SessionManager? { state.withLock { $0.sessions } }

    /// Told of a task whose turn ended for good, not one parked on a wait or a question, so what was allowed for just that task can end with it.
    public func whenTaskEnds(_ handler: @escaping @Sendable (TaskID) async -> Void) { state.withLock { $0.ended = handler } }

    /// Told when a conversation's fold or prune memory changes (`FoldMemory` save), so the app can learn before a long chat drops out of view.
    public func whenFolded(_ handler: @escaping @Sendable (String) async -> Void) { state.withLock { $0.folded = handler } }

    // MARK: conversations

    /// Joins the conversation `target` names and stores the person's message in it. The conversation is held until `run` ends, so two replies never write into one at once.
    /// `replyTo` is a message of the person's choosing that this one answers; the model reads its words before the message, as a reloaded history does.
    public func open(_ target: Target, content: [ContentBlock], source: TurnSource, replyTo: String? = nil) async throws -> Opened {
        guard let sessions else { throw ChatError.invalidRequest("Conversations are not available here.") }
        let segment: String
        var startedNew = false
        switch target {
        case .live:
            let context = try await sessions.beginUserTurn(source: source.rawValue)
            segment = context.segmentID; startedNew = context.startedNewSegment
        case .new:
            segment = try await sessions.startConversation(source: source.rawValue); startedNew = true
        case .existing(let id), .continuing(let id):
            guard await sessions.segment(id) != nil else { throw ChatError.invalidRequest("This conversation no longer exists.") }
            segment = id
        case .retry(let id):
            try await sessions.resumeSegment(id)
            segment = id
        }
        if startedNew { state.withLock { $0.install(conversation(for: segment, in: sessions), for: segment) } } else { try await load(segment, from: sessions) }
        guard state.withLock({ $0.claim(segment) }) else { throw ChatError.invalidRequest("That conversation is still replying. Wait for it to finish.") }
        do {
            if case .retry = target {
                var removed: String?
                if let last = await sessions.recentMessages(inSegment: segment, limit: Self.retryLookback).last(where: { !$0.content.isTaskReport }), last.role == .assistant {
                    try await sessions.deactivateMessage(last.id)
                    removed = last.id
                }
                state.withLock { if $0.conversations[segment]?.transcript.last?.role == .assistant { $0.conversations[segment]?.transcript.removeLast() } }
                return Opened(segmentID: segment, startedNew: false, userMessageID: nil, removedReplyID: removed)
            }
            if case .continuing = target { return Opened(segmentID: segment, startedNew: false, userMessageID: nil, removedReplyID: nil) }
            let quote = await sessions.quote(of: replyTo)
            let id = try await sessions.append(role: .user, content: content, status: .complete, to: segment, replyTo: quote?.id)
            state.withLock { $0.conversations[segment]?.transcript.append(NeutralMessage(role: .user, content: (quote.map { [$0.block] } ?? []) + content)) }
            return Opened(segmentID: segment, startedNew: startedNew, userMessageID: id, removedReplyID: nil)
        } catch {
            release(segment)
            throw error
        }
    }

    /// Stores a prompt (when there is one) and its result in a conversation as one exchange, for a task that ran beside a reply in it. False, with nothing written, while the conversation is replying; the pair is written under one claim, so no turn lands between them.
    public func appendExchange(prompt: String?, reply: String, to segment: String) async throws -> Bool {
        guard let sessions else { return true }
        guard await sessions.segment(segment) != nil else { return true }
        try await load(segment, from: sessions)
        guard state.withLock({ $0.claim(segment) }) else { return false }
        defer { release(segment) }
        if let prompt { _ = try await sessions.append(role: .user, content: [.text(prompt)], status: .complete, to: segment) }
        _ = try await sessions.append(role: .assistant, content: [.text(reply)], status: .complete, to: segment)
        state.withLock {
            if let prompt { $0.conversations[segment]?.transcript.append(NeutralMessage(role: .user, content: [.text(prompt)])) }
            if let message = transcriptMessage(role: .assistant, content: [.text(reply)], status: .complete) { $0.conversations[segment]?.transcript.append(message) }
        }
        return true
    }

    /// Stores `content` as a reply in a conversation that no reply is writing into, and in what the next turn reads, for something done outside a turn, such as a tap on a card. Nil, with nothing written, while the conversation is replying.
    public func appendReply(_ content: [ContentBlock], to segment: String) async throws -> String? {
        guard let sessions, await sessions.segment(segment) != nil else { return nil }
        try await load(segment, from: sessions)
        guard state.withLock({ $0.claim(segment) }) else { return nil }
        defer { release(segment) }
        let id = try await sessions.append(role: .assistant, content: content, status: .complete, to: segment)
        state.withLock { state in
            if let message = transcriptMessage(role: .assistant, content: content, status: .complete) { state.conversations[segment]?.transcript.append(message) }
        }
        return id
    }

    /// Takes back a message (unless `keeping`) and everything after it, and drops what is held for the conversation so the next turn reads it as it now stands. Throws while a reply is writing into it.
    /// A following `.retry` answers the newest message left, which is how a message is replayed.
    public func truncate(_ segment: String, from messageID: String, keeping: Bool) async throws {
        guard let sessions else { throw ChatError.invalidRequest("Conversations are not available here.") }
        guard state.withLock({ $0.conversations[segment]?.busy != true }) else { throw ChatError.invalidRequest("That conversation is still replying. Wait for it to finish.") }
        try await sessions.truncate(inSegment: segment, from: messageID, keeping: keeping)
        forget(segment)
    }

    /// Lets go of a conversation `open` claimed, when its turn never reached `run`.
    public func release(_ segment: String) {
        state.withLock {
            $0.conversations[segment]?.busy = false
            if $0.conversations[segment]?.stale == true { $0.conversations[segment] = nil; $0.order.removeAll { $0 == segment } }
        }
    }

    /// Puts `content` in place of the newest reply a conversation holds, for a reply the person cut short after it had ended, so the next turn reads what was kept.
    public func amendLastReply(in segment: String, content: [ContentBlock], status: MessageRecord.Status) {
        let message = transcriptMessage(role: .assistant, content: content, status: status)
        state.withLock { state in
            guard state.conversations[segment]?.transcript.last?.role == .assistant else { return }
            state.conversations[segment]?.transcript.removeLast()
            if let message { state.conversations[segment]?.transcript.append(message) }
        }
    }

    /// Drops what is held for a conversation, so the next message reads it again from the store.
    public func forget(_ segment: String) { state.withLock { $0.conversations[segment] = nil; $0.order.removeAll { $0 == segment } } }

    /// `forget` for a conversation another device changed: one a turn is writing into keeps what it holds until the turn ends, since dropping it mid-turn would lose the turn's history.
    public func forgetIfIdle(_ segment: String) {
        state.withLock {
            guard $0.conversations[segment]?.busy != true else { $0.conversations[segment]?.stale = true; return }
            $0.conversations[segment] = nil
            $0.order.removeAll { $0 == segment }
        }
    }

    /// Drops every conversation no reply is writing into, for a memory warning; the next turn in one reads it from the store again. O(kept).
    public func trim() {
        state.withLock { state in
            state.conversations = state.conversations.filter { $0.value.busy }
            state.order = state.order.filter { state.conversations[$0] != nil }
        }
    }

    /// A conversation that keeps its fold with `segment` as it changes.
    private func conversation(for segment: String, in sessions: SessionManager, transcript: [NeutralMessage] = [], restoring fold: FoldSnapshot? = nil) -> Conversation {
        Conversation(transcript: transcript, folds: FoldMemory(restoring: fold, save: { [weak self] snapshot in
            Task {
                do {
                    try await sessions.setFold(snapshot, for: segment)
                    await self?.state.withLock { $0.folded }?(segment)
                } catch { RickLog.error("Could not save the conversation's fold: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]") }
            }
        }))
    }

    /// Reads a conversation from the store: its saved fold, and only the messages after the fold, so a long conversation costs what its recent turns do. O(log N + messages after the fold).
    private func load(_ segment: String, from sessions: SessionManager) async throws {
        if state.withLock({ $0.touch(segment) }) { return }
        let saved = await sessions.fold(for: segment)
        let transcript = await sessions.modelTranscript(from: await sessions.messages(inSegment: segment, after: saved?.boundary ?? -1))
        let held = conversation(for: segment, in: sessions, transcript: transcript, restoring: saved?.fold)
        state.withLock { if $0.conversations[segment] == nil { $0.install(held, for: segment) } }
    }

    // MARK: running

    /// Runs one turn to its end and reports it to `observe` as it goes. `segment` is the conversation `open` returned, or nil for a turn that keeps none, whose `job.history` stands.
    /// `beforeEnd` runs once the model has stopped and before the task ends, told whether the turn failed, which budget limit ended it and the usage it was billed for; it returns false for a turn the engine is leaving running to be resumed at the next launch.
    /// Cost per event is O(1) plus one snapshot save a second; the history is read once per turn.
    public func run(_ job: TurnJob, in segment: String?, recorder: TurnRecorder?, beforeEnd: (@Sendable (_ failed: Bool, _ limit: TurnLimit?, _ usage: TurnUsage) async -> Bool)? = nil, isolation: isolated (any Actor)? = #isolation,
                    observe: (TurnUpdate) async -> Void) async -> TurnResult {
        let writer = MemoryWriter(path: .tool, messageID: job.messageID, surface: job.channel == .notch ? job.source.rawValue : job.channel.rawValue)
        return await MemoryWriter.$current.withValue(writer) { await runTurn(job, in: segment, recorder: recorder, beforeEnd: beforeEnd, isolation: isolation, observe: observe) }
    }

    private func runTurn(_ job: TurnJob, in segment: String?, recorder: TurnRecorder?, beforeEnd: (@Sendable (_ failed: Bool, _ limit: TurnLimit?, _ usage: TurnUsage) async -> Bool)?, isolation: isolated (any Actor)?,
                         observe: (TurnUpdate) async -> Void) async -> TurnResult {
        defer { if let segment { release(segment) } }
        let sessions = segment == nil ? nil : self.sessions
        var job = job
        var reply = Reply()
        var live: String?
        var answered: (model: String, provider: String)?
        var failure: String?, unavailable = false, cutOff = false, limited = false, limit: TurnLimit?, outcome: TurnOutcome?, billed = TurnUsage()
        var pendingSave: Task<Void, Never>?
        var lastCheckpoint = ContinuousClock.now
        var prepared: PreparedTurn?
        var running: ChatEngine?
        /// The text of the replies a steer closed in this turn, as they were kept. Nil until a steer.
        var earlier: String?

        /// Saves partial progress without waiting; saves run in order so the final one always lands last.
        func checkpoint() {
            guard let sessions, let id = live else { return }
            let blocks = reply.blocks, previous = pendingSave
            pendingSave = Task.detached {
                await previous?.value
                do { try await sessions.updateStatus(messageID: id, status: .streaming, content: blocks) } catch { RickLog.error("Could not save the partial reply: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]") }
            }
        }
        func remember(_ message: NeutralMessage?) {
            guard let segment, let message else { return }
            state.withLock { $0.conversations[segment]?.transcript.append(message) }
        }
        /// The journal keeps the whole turn as the person saw it, while after a steer the reply holds only its own text and a cut one less than the model said.
        func record(_ event: RickEvent) async {
            if case .textSnapshot = event, let earlier { await recorder?.record(.textSnapshot(text: earlier + reply.text)) } else { await recorder?.record(event) }
        }

        do {
            if let segment, let sessions {
                let id = try await sessions.append(role: .assistant, content: [], status: .streaming, to: segment)
                live = id
                await observe(.replyStarted(id: id))
                let held = state.withLock { $0.conversations[segment] }
                // The stored message, with its pictures loaded when the conversation was read from the store.
                // A turn that goes on from a reply has no new message to answer, so its own content stands. History the job brought, such as the chat a task started from, comes after the conversation's.
                let transcript = held?.transcript ?? []
                if let latest = transcript.last, latest.role == .user { job.content = latest.content; job.history = Array(transcript.dropLast()) + job.history } else { job.history = transcript + job.history }
                job.conversation = segment
                job.chatNote = await sessions.sideNote(for: segment)
                job.thread = await sessions.threadState(segment: segment)
                job.foldSummary = held?.folds.summary
            }
            try Task.checkCancellation()
            let ready = try await prepare(job)
            prepared = ready
            var request = ready.request
            request.foldsEarly = (job.thread?.idle ?? 0) >= SessionManager.ThreadState.awayAfter
            request.turnID = job.taskID
            request.trust = job.trust
            if let segment {
                // Only the message this turn answers carries the context it was sent with; a turn that goes on from a reply answers none.
                let answering = state.withLock { $0.conversations[segment]?.transcript.last?.role == .user }
                request.folds = state.withLock { state in
                    if answering, let latest = state.conversations[segment]?.transcript.indices.last {
                        if let sent = ready.sent { state.conversations[segment]?.transcript[latest] = sent } else { state.conversations[segment]?.transcript[latest].context = ready.context.isEmpty ? nil : ready.context }
                    }
                    return state.conversations[segment]?.folds
                }
                if answering {
                    do { try await sessions?.setTurnContext(ready.context, inSegment: segment) } catch { RickLog.error("Could not save the message's turn context: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]") }
                }
            }
            let engine = ChatEngine(model: ready.model)
            running = engine
            for await event in engine.run(request) {
                await observe(.event(event))
                var boundary = false, changed = true
                switch event {
                case .textSnapshot, .thinkingSnapshot:
                    reply.apply(event); await record(event)
                case .toolStarted, .toolFinished, .widget, .widgetUpdate, .image:
                    reply.apply(event); await recorder?.record(event); boundary = true
                case .answered(let model, let provider):
                    reply.apply(event); await recorder?.record(event)
                    answered = (model, provider)
                    if let sessions, let live { try await sessions.updateStatus(messageID: live, status: .streaming, model: model, provider: provider) }
                case .outcome(let kind, let detail):
                    outcome = TurnOutcome(kind, detail)
                    await recorder?.record(event); changed = false
                case .turnStats(_, let reached, let usage):
                    limited = reached != nil; limit = reached; if let usage { billed += usage }
                    reply.apply(event); await recorder?.record(event)
                case .toolDetail:
                    let steps = reply.parts.count
                    reply.apply(event); await recorder?.record(event); changed = reply.parts.count != steps; boundary = changed
                case .notice, .childStarted, .childEnded:
                    await recorder?.record(event); changed = false
                case .steered(let text):
                    let unseen = await job.revealed().map { reply.cut(toShown: $0) } ?? false
                    reply.finish(unseen ? .stopped : .complete)
                    reply.attach(running?.takeReplay())
                    if let live { await observe(.reply(id: live, reply)) }
                    let (status, blocks) = (MessageRecord.Status(reply.end), reply.blocks)
                    earlier = (earlier ?? "") + reply.text
                    await pendingSave?.value
                    if let segment, let sessions, let id = live {
                        try await sessions.updateStatus(messageID: id, status: status, content: blocks)
                        remember(transcriptMessage(role: .assistant, content: blocks, status: status))
                        let userID = try await sessions.append(role: .user, content: [.text(text)], status: .complete, to: segment)
                        remember(NeutralMessage(role: .user, content: [.text(text)]))
                        await observe(.userMessage(id: userID, content: [.text(text)]))
                        let next = try await sessions.append(role: .assistant, content: [], status: .streaming, model: answered?.model, provider: answered?.provider, to: segment)
                        live = next
                        await observe(.replyStarted(id: next))
                    }
                    reply = reply.continued()
                    await recorder?.record(event)
                    changed = false
                case .failed(let message): failure = message; changed = false
                case .cutOff: cutOff = true; changed = false
                default: changed = false
                }
                if changed, let live { await observe(.reply(id: live, reply)) }
                if boundary || ContinuousClock.now - lastCheckpoint >= .seconds(1) { lastCheckpoint = .now; checkpoint() }
            }
        } catch is CancellationError {
        } catch let error as ChatError {
            if case .unavailable = error {
                unavailable = true
                failure = (job.source.isChat ? "" : Self.modelUnavailablePrefix) + error.localizedDescription
            } else { failure = error.localizedDescription }
        } catch { failure = error.localizedDescription }
        // Stop returns from the stream before the model or a tool has unwound; a new turn must not overlap it.
        if let running, !(await running.stop(timeout: .seconds(5))) { RickLog.error("The model was still running 5 seconds after the turn ended; continuing without it.") }
        await prepared?.cleanup()
        await recorder?.flush()
        if let charge = job.spend, let cost = PriceTable.cost(billed, model: answered.map { "\($0.provider):\($0.model)" } ?? charge.model, overrides: prices) {
            spend?.add(cost, charge.tag)
            await job.charged?(cost)
        }
        if let beforeEnd, !(await beforeEnd(failure != nil, limit, billed)) { return TurnResult(end: .interrupted, failure: nil, saveError: nil, replyStored: live != nil) }

        // Stop cancels the caller's task, so cancellation is read once, here.
        let stopped = Task.isCancelled
        let text = running?.latestText ?? ""
        var parked = false
        if !stopped, failure == nil, let recorder {
            if let asked = prepared?.question?.question { parked = await park(recorder.taskID, asking: asked, recorder: recorder, text: text) }
            if !parked, let waits { parked = await waits.park(recorder.taskID, recorder: recorder, text: text, store: store) }
        }
        if !parked, let id = recorder?.taskID {
            do { _ = try await waits?.cancelAll(of: id, reason: "The task ended.") } catch { RickLog.error("Could not cancel the waits of task \(id, privacy: .public): \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]") }
        }
        // Stop ends the stream with undelivered snapshots dropped; the engine still holds the newest.
        if stopped, let running { for event in [RickEvent.textSnapshot(text: running.latestText), .thinkingSnapshot(text: running.latestThinking)] { reply.apply(event); await record(event) } }
        if stopped, let shown = await job.revealed(), reply.cut(toShown: shown) { await recorder?.record(.textSnapshot(text: (earlier ?? "") + reply.text)) }
        if !stopped, !parked, failure == nil, text.isEmpty { failure = Self.noAnswer }
        let end: ReplyEnd = parked ? .complete : stopped ? .stopped : failure.map(unavailable ? ReplyEnd.unavailable : ReplyEnd.failed) ?? (limited ? .limited : cutOff ? .cutOff : .complete)
        if let failure, let typed = ModelFailure.reported(matching: failure.replacingOccurrences(of: Self.modelUnavailablePrefix, with: "")) {
            await recorder?.record(.modelFailure(kind: typed.kind.rawValue, message: typed.message, actions: typed.actions.map(\.rawValue)))
        }
        reply.finish(end)
        reply.attach(running?.takeReplay())
        if !parked, let recorder {
            if case .complete = end, let running { TaskReplies.shared.hold(running.latestReplies, for: recorder.taskID) }
            await recorder.finish(end)
            await state.withLock { $0.ended }?(recorder.taskID)
        }
        if let live { await observe(.reply(id: live, reply)) }

        var saveError: String?
        if let sessions, let id = live {
            let status = MessageRecord.Status(reply.end), blocks = reply.blocks, previous = pendingSave
            var suggested: [String]?
            if case .complete = reply.end { suggested = running?.latestReplies }
            let replies = suggested
            // An independent task so database cancellation cannot discard the partial answer.
            let save = Task.detached { await previous?.value; try await sessions.updateStatus(messageID: id, status: status, content: blocks, quickReplies: replies) }
            do { try await save.value } catch { saveError = "Couldn’t save the response: " + error.localizedDescription }
            remember(transcriptMessage(role: .assistant, content: blocks, status: status))
        }
        // A person's own words are what a learned skill may come from; a task or watch request is not theirs. A mention holds text from a window title or a contact, not the person's.
        let typed = job.source.isPersonsOwnRequest && !job.userWords.isEmpty && !job.content.contains(where: { if case .mention = $0 { true } else { false } })
        // A turn that failed hard is offered too: the reviewer takes it only to patch a skill it read.
        let reviewable = switch end {
        case .complete, .failed: true
        default: false
        }
        let steps: [ToolStep] = reply.parts.compactMap { if case .tool(let step) = $0 { step } else { nil } }
        if reviewable, typed { await prepared?.reviewed?(SkillTurn(request: job.userWords, steps: steps, reply: text, end: end)) }
        await prepared?.learned?(TurnEnding(end: end, source: job.source, channel: job.channel, goal: typed ? job.userWords : nil,
                                            request: job.userWords.isEmpty ? (job.storedPrompt ? job.prompt : nil) : job.userWords,
                                            steps: steps, reply: text, conversation: job.conversation, taskID: job.taskID))
        return TurnResult(end: end, failure: failure, saveError: saveError, replyStored: live != nil, outcome: outcome)
    }

    /// A background turn that asked a question is not finished: the task shows as needing input and continues when the person answers.
    private func park(_ id: TaskID, asking question: QuestionBox.Question, recorder: TurnRecorder, text: String) async -> Bool {
        let progress = BackgroundSummary.askedMarker + question.text
        await recorder.record(.textSnapshot(text: text))
        await recorder.record(.notice(text: progress))
        await recorder.flush()
        do {
            let parked = try await store.update(id) { record in
                guard record.status == .running else { return [] }
                record.status = .needsInput; record.pendingTool = nil; record.progress = progress; record.report = String(text.prefix(4000)); record.updatedAt = .now
                return [.question(id: "q_" + UUID().uuidString.lowercased().prefix(6), text: question.text, options: question.options),
                        .turnEnded(status: .needsInput, outcome: nil), .taskStatus(status: .needsInput, reason: "question")]
            }
            return parked?.status == .needsInput
        } catch {
            RickLog.error("Could not park task \(id, privacy: .public) on its question: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]")
            return false
        }
    }
}

extension WaitStore {
    /// A turn that ended with a wait or a follow-up pending is not finished: the task shows as waiting and continues when it ends.
    /// The Notch's chat turns end here too, so a wait set in either place is kept the same way.
    public func park(_ id: TaskID, recorder: TurnRecorder, text: String, store: TaskStore) async -> Bool {
        guard let pending = try? await parked(on: id), !pending.isEmpty else { return false }
        let progress = "Waiting for " + pending.joined(separator: ", and ")
        await recorder.record(.textSnapshot(text: text))
        await recorder.record(.notice(text: progress))
        await recorder.flush()
        do {
            _ = try await store.update(id) { record in
                guard record.status == .running else { return [] }
                record.status = .waiting; record.pendingTool = nil; record.progress = progress; record.report = String(text.prefix(4000)); record.updatedAt = .now
                return [.turnEnded(status: .waiting, outcome: nil), .taskStatus(status: .waiting, reason: "wait")]
            }
            NotificationCenter.default.announceScheduleChange()
            return true
        } catch {
            RickLog.error("Could not park task \(id, privacy: .public) on its wait: \(error.localizedDescription) [\(RickLog.kind(error), privacy: .public)]")
            return false
        }
    }
}
