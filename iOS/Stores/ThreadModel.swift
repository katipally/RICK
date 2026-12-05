import Foundation
import RChat
import RCore
import RPhone
import RStore
import RToolsCore
import SwiftChat

/// The thread on screen: a window of at most 300 rows (or 4 MB) over the stored messages, the turn running in it and the person's unsent draft.
/// Rows are replaced one at a time and keep their ids, so a streaming token changes one row and nothing else.
@MainActor @Observable
final class ThreadModel {
    private(set) var rows: [ChatRow] = [] { didSet { rowsChanged() } }
    /// The rows the transcript draws: `rows` without the reply that has nothing to show yet. Kept here so a screen reads one array and does no filtering of its own.
    private(set) var visibleRows: [ChatRow] = []
    private(set) var status = ThreadStatus.idle
    private(set) var hasOlder = false
    /// False until the first page has been read, or the database failed to open, so a chat that exists never shows as empty while it loads.
    private(set) var hasLoaded = false
    private(set) var segmentID: String?
    /// Why the newest reply could not be written because the model was not ready (no model, no key). The stored reply keeps only that it failed, so the reason lives here, with its row's id.
    private(set) var notReady: (id: String, reason: String)?
    /// The newest reply in the thread, which is the only one a setup problem can still be about. Stored, so a row reading it does not rebuild with every token.
    private(set) var newestReplyID: String?
    /// The newest reply that used Rick's browser, which carries the browser card, and whether it ran here (the person's message before it came from this iPhone) or on the Mac.
    private(set) var browsedReplyID: String?
    private(set) var browsedOnPhone = false
    /// Replies that came in since `trackUnseen` was given a time. Zero while nothing is tracked.
    private(set) var unseen = 0
    /// Counts the person's messages sent from anywhere, the composer or a card's button, so the transcript follows each one to the bottom.
    private(set) var sent = 0
    /// The thread's last row is not a reply that has begun, so typing dots stand in for it while a turn runs.
    private var lastIsPending = true
    /// Messages sent while the turn runs that it has not taken in yet. Empty in a thread the turn is not running in.
    var queuedHere: [SteerQueue.Item] { showsTurn ? queued : [] }
    /// What was queued and never landed because the reply was stopped or failed. The field takes it and clears this.
    var returned: String?
    /// A message to change and send again, which the field takes and clears.
    var editRequest: EditRequest?

    /// A message of the person's put back in the field: its words, mentions and attachments. `replacing` is the stored message that sending it takes back along with everything after it, or nil for one that never went out.
    struct EditRequest: Equatable {
        let id = UUID()
        var text: String
        var mentions: [Mention] = []
        var staged: [ComposerAttachment] = []
        var replacing: String?

        static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    }

    /// A message that failed to go out, kept with its attachments so Resend and Edit can use them.
    private struct Unsent {
        var text: String
        var media: [MessageMedia]
        var staged: [ComposerAttachment]
        var replyTo: String?
        var mentions: [Mention]
        var replacing: String?
    }

    /// Kept out of observation: the input owns the text while the person types, and tracking it would rebuild the screen on every key. A change is saved after 400 ms of quiet.
    var draft: String {
        get { draftText }
        set {
            guard newValue != draftText else { return }
            draftText = newValue
            saveDraftSoon()
        }
    }

    private struct Backing {
        let sessions: SessionManager
        let turns: PhoneTurnService
    }

    /// A page of stored messages as rows, with the `seq` of each, newest page first by `before`.
    fileprivate struct Page: Sendable {
        var rows: [ChatRow] = []
        var seqs: [String: Int] = [:]
        var fetched = 0
    }

    private var queued: [SteerQueue.Item] = []
    @ObservationIgnored private var settling: (segment: String?, clean: Bool) = (nil, false)
    @ObservationIgnored private var draftText = ""
    @ObservationIgnored private var draftSave: Task<Void, Never>?
    @ObservationIgnored private var draftDue: ContinuousClock.Instant?
    /// Set by `load` so the next `rowsChanged` rebuilds `visibleRows`: a fresh page restarts every row's `contentVersion`, so equal versions no longer mean equal rows.
    @ObservationIgnored private var rebuildVisible = false
    @ObservationIgnored private var draftDirty = false
    @ObservationIgnored private var backing: Backing?
    @ObservationIgnored private var startWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private var startFailed = false
    @ObservationIgnored private var seqs: [String: Int] = [:]
    @ObservationIgnored private var overlayCount = 0
    @ObservationIgnored private var streamingID: String?
    @ObservationIgnored private var unseenSince: Date?
    /// How far into the streaming reply's text the block Markdown check has read.
    @ObservationIgnored private var scanned = 0
    /// The newest reply of the turn that has not been put on its row yet, and the task that does it once per `replyInterval`.
    @ObservationIgnored private var heldReply: (id: String, reply: Reply)?
    @ObservationIgnored private var replyPump: Task<Void, Never>?
    /// The thread a turn is running in. Updates for it never touch the rows of another thread.
    @ObservationIgnored private var turnSegment: String?
    @ObservationIgnored private var paused = false
    @ObservationIgnored private var loadingOlder = false
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var consumer: Task<Void, Never>?
    @ObservationIgnored private var tailReload: Task<Void, Never>?
    /// A newer main thread may have arrived while a turn ran.
    @ObservationIgnored private var followPending = false
    @ObservationIgnored private var tasks: [String: MacTaskView] = [:]
    @ObservationIgnored private var approvals: [ApprovalView] = []
    @ObservationIgnored private var previewing: [String: Int] = [:]
    @ObservationIgnored private var unsent: [String: Unsent] = [:]

    private static let firstPage = 60, olderPage = 50, tailPage = 6
    private static let rowCap = 300, byteCap = 4_000_000, overlayCap = 5
    private static let draftLimit = 8_000
    /// Tokens arrive faster than frames, and each one re-reads the whole reply, so the row takes the newest at this pace.
    private static let replyInterval = Duration.milliseconds(33)
    private static let lowPowerReplyInterval = Duration.milliseconds(66)
    private static let pendingPrefix = "pending-"

    // MARK: attaching

    /// The one consumer of the turn's updates. It is never cancelled (cancelling an `AsyncStream` iteration ends the stream), so a paused model drains and drops the per-token ones.
    func attach(sessions: SessionManager, turns: PhoneTurnService) {
        backing = Backing(sessions: sessions, turns: turns)
        consumer = Task { [self] in for await update in turns.updates { await apply(update) } }
        resumeWaiters()
    }

    /// The database would not open: sends say so instead of waiting for it.
    func fail(_ message: String) {
        startFailed = true
        hasLoaded = true
        status = .failed(message)
        resumeWaiters()
    }

    /// Why the thread could not open, while it has not.
    var openFailure: String? {
        guard startFailed, backing == nil, case .failed(let message) = status else { return nil }
        return message
    }

    /// Lets the thread open again after `fail`, so sends wait for the services once more.
    func retryOpening() {
        startFailed = false
        hasLoaded = false
        status = .idle
    }

    private func resumeWaiters() {
        startWaiters.forEach { $0.resume() }
        startWaiters = []
    }

    private func ready() async -> Backing? {
        if backing == nil, !startFailed { await withCheckedContinuation { startWaiters.append($0) } }
        return backing
    }

    // MARK: showing

    /// The main chat's newest 60 rows. A fresh install has none, and the first send makes the chat.
    func showMain() async {
        guard let backing = await ready() else { return }
        await load(await backing.sessions.mainChat()?.id, backing)
    }

    func show(segment id: String) async {
        guard id != segmentID, let backing = await ready() else { return }
        await load(id, backing)
    }

    private func load(_ id: String?, _ backing: Backing) async {
        generation += 1
        let mine = generation
        let page = if let id { await Self.page(backing.sessions, segment: id, before: .max, limit: Self.firstPage) } else { Page() }
        guard mine == generation else { return }
        flushDraft()
        segmentID = id
        draftText = Self.savedDraft(for: id)
        if let id, AppFocus.isActive { Task { await ReplyNotifier.shared.withdraw(thread: id) } }
        seqs = page.seqs
        overlayCount = 0
        hasOlder = page.fetched == Self.firstPage
        rebuildVisible = true
        rows = page.rows
        hasLoaded = true
        LaunchSignpost.endRows()
        refreshOverlay()
    }

    /// The newest `limit` active messages below `before` through `SessionManager.recentMessages`: O(log N + limit) on the unique `(segment_id, seq)` index.
    /// The actor decodes the stored content, and the projection runs here, both off the main actor.
    @concurrent fileprivate static func page(_ sessions: SessionManager, segment: String, before: Int, limit: Int) async -> Page {
        var page = Page()
        let stored = await sessions.recentMessages(inSegment: segment, before: before, limit: limit)
        page.fetched = stored.count
        for message in stored {
            for row in ChatRow.rows(from: message) {
                page.rows.append(row)
                page.seqs[row.id] = message.seq
            }
        }
        return page
    }

    func loadOlder() async -> Bool {
        guard !loadingOlder, let backing, let segment = segmentID, let oldest = seqs.values.min() else { return hasOlder }
        loadingOlder = true
        defer { loadingOlder = false }
        let page = await Self.page(backing.sessions, segment: segment, before: oldest, limit: Self.olderPage)
        guard segment == segmentID else { return hasOlder }
        rows.insert(contentsOf: page.rows.filter { seqs[$0.id] == nil }, at: 0)
        seqs.merge(page.seqs) { $1 }
        hasOlder = page.fetched == Self.olderPage
        refreshOverlay()
        return hasOlder
    }

    /// Drops the rows swift-chat reports as off screen. O(rows + ids). They come back from `loadOlder`.
    func evict(_ ids: [String]) {
        let before = rows.count
        let dropped = Set(ids).subtracting([streamingID].compactMap { $0 })
        rows.removeAll { dropped.contains($0.id) && seqs[$0.id] != nil }
        guard rows.count != before else { return }
        dropped.forEach { seqs[$0] = nil }
        hasOlder = true
        refreshOverlay()
    }

    /// Keeps the newest page and lets the rest reload from the database.
    func trimForMemory() {
        dropOldest(rows.count - overlayCount - Self.firstPage)
    }

    private func dropOldest(_ count: Int) {
        guard count > 0 else { return }
        rows[..<count].forEach { seqs[$0.id] = nil }
        rows.removeFirst(count)
        hasOlder = true
    }

    /// Over 300 rows or 4 MB, the oldest go first. The newest two always stay, so one huge message is shown, not dropped.
    private func trim() {
        var bytes = rows.reduce(0) { $0 + $1.cost }
        var count = 0
        while rows.count - overlayCount - count > 2, rows.count - count > Self.rowCap || bytes > Self.byteCap {
            bytes -= rows[count].cost
            count += 1
        }
        dropOldest(count)
    }

    // MARK: sending

    /// `replyTo` is the id of a row of this thread the person is answering. `mentions` are the chips whose `@name` tokens are in `text`.
    /// `staged` are the composer's attachments behind `media`: when the send fails they are kept, so Resend and Edit still have them. Returns whether the message went out.
    /// `replacing` is a stored message of this thread that this one takes the place of: it and everything after it are deleted first.
    @discardableResult
    func send(_ text: String?, media: [MessageMedia], staged: [ComposerAttachment] = [], replyTo: String? = nil, mentions: [Mention] = [], replacing: String? = nil) async -> Bool {
        guard let backing = await ready() else { return false }
        let words = text ?? ""
        let attachments = media.compactMap(Self.attachment)
        guard !words.allSatisfy(\.isWhitespace) || !attachments.isEmpty else { return false }
        var pending = ChatRow(id: Self.pendingPrefix + UUID().uuidString, kind: .user, text: words, sentAt: .now, delivery: .sending, via: .phone)
        pending.replyTo = replyTo.flatMap(index(of:)).map { rows[$0].quote }
        draft = ""
        flushDraft()
        notReady = nil
        var stillReplacing = replacing
        do {
            if let replacing, let segment = segmentID {
                try await backing.turns.truncate(from: replacing, in: segment)
                cut(from: replacing, keeping: false)
                stillReplacing = nil
            }
            append(pending)
            sent += 1
            let segment = if let known = segmentID { known } else { try await backing.sessions.beginUserTurn(source: "phone").segmentID }
            segmentID = segment
            turnSegment = segment
            try await backing.turns.send(text: words, mentions: mentions, attachments: attachments, in: segment, replyTo: replyTo)
        } catch {
            turnSegment = nil
            if index(of: pending.id) == nil { append(pending) }
            unsent[pending.id] = Unsent(text: words, media: media, staged: staged, replyTo: replyTo, mentions: mentions, replacing: stillReplacing)
            update(pending.id) { $0.delivery = .failed(error.localizedDescription) }
            return false
        }
        await reloadTail(force: true)
        if let sent = rows.last(where: { $0.kind == .user }) { update(sent.id) { $0.delivery = .sent } }
        return true
    }

    /// Whether the row is a stored message, which the thread can edit, replay or delete from, and not one still being sent or an approval card.
    func isStored(_ id: String) -> Bool { seqs[id] != nil }

    /// Whether a failed row can still be sent again or edited.
    func canResend(_ id: String) -> Bool { unsent[id] != nil }

    /// Sends a message that failed again, with its attachments, in place of the failed row.
    func resend(_ id: String) async {
        guard let item = unsent.removeValue(forKey: id) else { return }
        dropPending(id)
        if await send(item.text, media: item.media, staged: item.staged, replyTo: item.replyTo, mentions: item.mentions, replacing: item.replacing) { item.staged.forEach(ComposerStaging.discard) }
    }

    /// Puts a message that failed back in the field, with its attachments, and takes its row away.
    func editUnsent(_ id: String) {
        guard let item = unsent.removeValue(forKey: id) else { return }
        dropPending(id)
        editRequest = EditRequest(text: item.text, mentions: item.mentions, staged: item.staged)
    }

    private func dropPending(_ id: String) {
        rows.removeAll { $0.id == id }
    }

    /// Puts a stored message of the person's in the field with its attachments, to change and send again. Sending it replaces that message and what followed.
    func beginEdit(_ id: String) async {
        guard !status.isRunning, let sessions = backing?.sessions, let row = rows.last(where: { $0.id == id }), row.kind == .user, let message = await sessions.message(id) else { return }
        let restored = await Self.restore(message, store: sessions.attachments)
        guard id == rows.last(where: { $0.id == id })?.id else { return }
        editRequest = EditRequest(text: row.text, mentions: restored.mentions, staged: restored.staged, replacing: id)
    }

    /// The chips and attachments a stored message had, as the composer holds them. Pictures are copied back out of the attachment store; a file that only reached the message as text comes back as a text file.
    /// Runs off the main actor: it copies files. O(attachments).
    @concurrent private static func restore(_ message: SessionManager.StoredMessage, store: AttachmentStore?) async -> (mentions: [Mention], staged: [ComposerAttachment]) {
        var mentions: [Mention] = [], staged: [ComposerAttachment] = []
        for block in message.content {
            switch block {
            case .mention(let mention) where mention.kind != .file: mentions.append(mention)
            case .mention(let mention): if let file = try? ComposerStaging.write(text: mention.text, named: textName(mention.name)) { staged.append(file) }
            case .image(let image): if let url = store?.url(for: image), let file = try? ComposerStaging.copy(url, kind: .image) { staged.append(file) }
            case .text(let text):
                if let attached = AttachedFile.split(text), let file = try? ComposerStaging.write(text: attached.text, named: textName(attached.name)) { staged.append(file) }
            default: break
            }
        }
        return (mentions, staged)
    }

    private nonisolated static func textName(_ name: String) -> String { ContentExtractor.kind(of: name) == nil ? name : name + ".txt" }

    /// Answers the person's message `id` again, after taking back everything that followed it.
    func replay(from id: String) async {
        guard let backing = await ready(), let segment = segmentID, !status.isRunning, seqs[id] != nil else { return }
        notReady = nil
        cut(from: id, keeping: true)
        turnSegment = segment
        do { try await backing.turns.replay(from: id, in: segment) } catch {
            turnSegment = nil
            status = .failed(error.localizedDescription)
            await load(segment, backing)
        }
    }

    /// Answers again from the message the reply `id` answered.
    func retry(reply id: String) async {
        guard let at = index(of: id), let user = rows[..<at].last(where: { $0.kind == .user && seqs[$0.id] != nil }) else { return }
        await replay(from: user.id)
    }

    /// Whether a reply has a message of the person's before it to answer again.
    func canRetry(reply id: String) -> Bool {
        guard !status.isRunning, let at = index(of: id) else { return false }
        return rows[..<at].contains { $0.kind == .user && seqs[$0.id] != nil }
    }

    /// Deletes a message and everything after it, here and in iCloud. The reactions, ratings and quotes on those messages go with them. Returns whether it was deleted.
    @discardableResult
    func delete(from id: String) async -> Bool {
        guard let backing = await ready(), let segment = segmentID, !status.isRunning, seqs[id] != nil else { return false }
        do { try await backing.turns.truncate(from: id, in: segment) } catch {
            status = .failed(error.localizedDescription)
            return false
        }
        cut(from: id, keeping: false)
        await load(segment, backing)
        return true
    }

    /// Drops the loaded rows from `id` on, or after it with `keeping`, apart from the approvals waiting at the end. O(rows).
    private func cut(from id: String, keeping: Bool) {
        guard let at = index(of: id) else { return }
        let end = rows.count - overlayCount, start = min(keeping ? at + 1 : at, end)
        rows[start..<end].forEach { seqs[$0.id] = nil }
        rows.removeSubrange(start..<end)
        refreshOverlay()
    }

    /// Puts `emoji` on a message as `actor`'s reaction, or clears it when `emoji` is nil or empty. The row shows it at once; a failed save puts the stored reactions back.
    func setReaction(messageID: String, emoji: String?, actor: ReactionActor = .user) {
        guard let sessions = backing?.sessions else { return }
        let typed = emoji ?? ""
        let clean = typed.isEmpty ? nil : Reaction.emoji(typed)
        guard typed.isEmpty || clean != nil else { return }
        update(messageID) { $0.reactions[actor] = clean }
        Task { [self] in
            do { try await sessions.setReaction(clean, by: actor, on: messageID) }
            catch {
                let stored = await sessions.reactions(ofMessages: [messageID])[messageID] ?? [:]
                update(messageID) { $0.reactions = stored }
            }
        }
    }

    /// Rates a reply, or clears the rating when `value` is nil. A reason is kept only with `.down`. The row shows it at once; a failed save puts the stored rating back.
    func rate(messageID: String, value: MessageRating.Value?, reason: String? = nil) {
        guard let sessions = backing?.sessions else { return }
        let rating = value.map { MessageRating($0, reason: reason) }
        update(messageID) { $0.rating = rating }
        Task { [self] in
            do { try await sessions.setRating(rating, on: messageID) }
            catch {
                let stored = await sessions.ratings(ofMessages: [messageID])[messageID]
                update(messageID) { $0.rating = stored }
            }
        }
    }

    /// Asks again for the last reply: it is removed here and by the runner, and the new one streams in its place.
    func retry() async {
        guard let backing = await ready(), let segment = segmentID else { return }
        if let newest = newestMessage, rows[newest].kind == .rick { dropNewest(newest) }
        notReady = nil
        turnSegment = segment
        do { try await backing.turns.retry(in: segment) } catch {
            turnSegment = nil
            status = .failed(error.localizedDescription)
            await reloadTail(force: true)
        }
    }

    /// Goes on from a reply that stopped at its limit: the new reply streams in after it, with no message from the person between.
    func continueAfterLimit(passingSpendLimit: Bool = false) async {
        guard let backing = await ready(), let segment = segmentID else { return }
        notReady = nil
        turnSegment = segment
        do { try await backing.turns.continueAfterLimit(in: segment, passingSpendLimit: passingSpendLimit) } catch {
            turnSegment = nil
            status = .failed(error.localizedDescription)
            await reloadTail(force: true)
        }
    }

    func stop() {
        guard let turns = backing?.turns else { return }
        Task { await turns.stop() }
    }

    // MARK: queueing

    /// Sends the words to the running reply, which takes them in at its next step. With no reply of this thread running, it is an ordinary send. Returns why it could not be queued, or nil.
    func queue(_ text: String, mentions: [Mention]) -> String? {
        guard let turns = backing?.turns, turns.isRunning else {
            Task { await send(text, media: [], mentions: mentions) }
            return nil
        }
        guard showsTurn else { return String(localized: "Rick is replying in another chat. Wait for it to finish.") }
        let words = MentionedText.plain(text, mentions: mentions)
        guard words.trimmingCharacters(in: .whitespacesAndNewlines).count <= SteerQueue.maxCharacters else {
            return String(localized: "That message is too long to send while Rick is replying. Wait for the reply, or shorten it.")
        }
        guard turns.steering.push(words) != nil else { return String(localized: "Too many messages are waiting. Send more when this reply ends.") }
        queued = turns.steering.pending
        return nil
    }

    /// Takes a queued message back, as the words to edit. Nil when the reply already took it in.
    func unqueue(_ id: Int) -> String? {
        guard let steering = backing?.turns.steering, let item = queued.first(where: { $0.id == id }), steering.withdraw(id) else { return nil }
        queued = steering.pending
        return item.text
    }

    /// Runs when the turn is fully over. What was queued and never landed goes out as the next message. After a stop or a failure it goes back to the field, so nothing is lost or restarted.
    /// If the thread on screen moved on meanwhile, it waits in that thread's draft.
    private func settleQueue() async {
        let items = backing?.turns.steering.drain() ?? []
        queued = []
        guard !items.isEmpty else { return }
        let text = SteerQueue.joined(items)
        guard settling.segment == segmentID else {
            if let segment = settling.segment { Self.store([Self.savedDraft(for: segment), text].filter { !$0.isEmpty }.joined(separator: "\n\n"), for: Self.draftKey(segment)) }
            return
        }
        if settling.clean { await send(text, media: []) } else { returned = text }
    }

    /// The newest row that is a message, not an answered approval sitting among them or one waiting at the end.
    private var newestMessage: Int? {
        rows[..<(rows.count - overlayCount)].lastIndex { if case .approvalResolved = $0.kind { false } else { true } }
    }

    private func dropNewest(_ index: Int) {
        seqs[rows[index].id] = nil
        rows.remove(at: index)
    }

    private static func attachment(_ media: MessageMedia) -> PhoneAttachment? {
        switch media {
        case .image(let url, _, _, _) where url.isFileURL:
            PhoneAttachment(kind: .image, name: url.lastPathComponent, url: url)
        case .file(let url, let name, _, _) where url.isFileURL:
            PhoneAttachment(kind: .file, name: name, url: url)
        default: nil
        }
    }

    // MARK: following the turn

    private func apply(_ update: TurnUIUpdate) async {
        switch update {
        case .replyStarted(let id):
            // A reply starting while another streams means the turn took in a queued message and went on.
            let steered = streamingID != nil && streamingID != id
            streamingID = id
            if steered { queued = backing?.turns.steering.pending ?? [] }
            showHeldReply()
            scanned = 0
            guard showsTurn, index(of: id) == nil else { return }
            append(ChatRow(id: id, kind: .rick, sentAt: .now))
            if steered { await reloadTail(force: true) }
        case .reply(let id, let reply):
            streamingID = id
            guard !paused, showsTurn else { return }
            heldReply = (id, reply)
            guard replyPump == nil else { return }
            replyPump = Task { [self] in
                repeat {
                    showHeldReply()
                    try? await Task.sleep(for: PerformanceMode.shared.lowPower ? Self.lowPowerReplyInterval : Self.replyInterval, tolerance: .milliseconds(8))
                } while heldReply != nil
                replyPump = nil
            }
        case .status(let next):
            // A reaction is a mark on the person's message, so it never reads as a step of work.
            let shown = next == .step(ReactTool.toolName) ? ThreadStatus.thinking : next
            if shown != status { status = shown }
        case .reacted:
            await reloadTail(force: true, annotations: true)
        case .finished(let result):
            showHeldReply()
            streamingID = nil
            settling = (turnSegment, result.failure == nil && (result.end == .complete || result.end == .limited))
            turnSegment = nil
            await reloadTail(force: true)
            if case .unavailable(let reason) = result.end, let id = newestReplyID {
                notReady = (id, reason)
                self.update(id) { $0.reply = Reply(blocks: [], end: .unavailable(reason), provider: nil) }
            }
        case .ended:
            await settleQueue()
            if followPending { await followNewestMain() }
        }
    }

    /// Puts the held reply on its row: an O(reply) read of the text, once per `replyInterval` and not once per token.
    private func showHeldReply() {
        guard let (id, reply) = heldReply else { return }
        heldReply = nil
        guard !paused, showsTurn else { return }
        if index(of: id) == nil {
            scanned = 0
            append(ChatRow(id: id, kind: .rick, sentAt: .now))
        }
        if let row = index(of: id) { rows[row].apply(reply, scanned: &scanned) }
    }

    func pause() {
        paused = true
        heldReply = nil
        flushDraft()
        tailReload?.cancel()
    }

    /// The scene is active again. The reply on screen may be behind the one the turn holds, so it reloads from the database until the next update replaces it.
    func resume() {
        guard paused else { return }
        paused = false
        streamingID = nil
        Task { [self] in await reloadTail(force: true, annotations: true) }
    }

    /// A message of this thread changed on this phone or in iCloud. One reload for a burst, and none while a turn runs: its own updates are newer than the database.
    func changed(segment id: String) {
        guard id == segmentID, turnSegment == nil, !paused else { return }
        tailReload?.cancel()
        tailReload = Task { [self] in
            guard (try? await Task.sleep(for: .milliseconds(300))) != nil else { return }
            await reloadTail(annotations: true)
        }
    }

    /// A newer main thread arrived from another device (a main thread made on both before they met settles on the newest), so the screen moves to it. It stays put while a turn runs, on a side chat, and
    /// while the person has typed something; the turn's end looks again. One read, O(log S).
    func followNewestMain() async {
        guard let backing, hasLoaded else { return }
        guard turnSegment == nil, !status.isRunning else { followPending = true; return }
        followPending = false
        let seen = generation
        guard draftText.isEmpty, let newest = await backing.sessions.newerMainThread(than: segmentID), turnSegment == nil, draftText.isEmpty, generation == seen else { return }
        await load(newest, backing)
    }

    /// Reads the newest six messages and merges them by id: O(log N + 6) in the database, O(6 x rows) here.
    /// With `annotations` the reactions and ratings of every loaded message are read again too, since one on an older message changes without it being among the newest six.
    private func reloadTail(force: Bool = false, annotations: Bool = false) async {
        guard let backing, let segment = segmentID, force || turnSegment == nil else { return }
        let page = await Self.page(backing.sessions, segment: segment, before: .max, limit: Self.tailPage)
        guard segment == segmentID else { return }
        var addedUser = false
        for stored in page.rows where stored.id != streamingID {
            var row = stored
            if row.id == notReady?.id, let reason = notReady?.reason { row.reply = Reply(blocks: [], end: .unavailable(reason), provider: nil) }
            if let i = index(of: row.id) {
                var next = row
                next.contentVersion = rows[i].contentVersion
                if next != rows[i] {
                    next.contentVersion += 1
                    rows[i] = next
                }
            } else {
                var position = rows.count - overlayCount
                while position > 0, seqs[rows[position - 1].id] == nil { position -= 1 }
                rows.insert(row, at: position)
                addedUser = addedUser || row.kind == .user
            }
            seqs[row.id] = page.seqs[row.id]
        }
        if addedUser { rows.removeAll { $0.id.hasPrefix(Self.pendingPrefix) && $0.delivery == .sending } }
        trim()
        refreshOverlay()
        if annotations { await refreshAnnotations(backing.sessions, segment: segment) }
    }

    /// Two indexed reads for every loaded stored message, then only the rows that differ are replaced. O(rows) here, O(rows log N) in the database.
    private func refreshAnnotations(_ sessions: SessionManager, segment: String) async {
        let ids = rows.compactMap { seqs[$0.id] != nil && ($0.kind == .user || $0.kind == .rick) ? $0.id : nil }
        async let reactions = sessions.reactions(ofMessages: ids)
        async let ratings = sessions.ratings(ofMessages: ids)
        async let missing = sessions.missing(ofMessages: ids)
        let (reacted, rated, gone) = await (reactions, ratings, missing)
        guard segment == segmentID else { return }
        if !gone.isEmpty {
            // Another device deleted these.
            rows.removeAll { gone.contains($0.id) && $0.id != streamingID }
            gone.forEach { seqs[$0] = nil }
        }
        for i in rows.indices where seqs[rows[i].id] != nil {
            let (reactions, rating) = (reacted[rows[i].id] ?? [:], rated[rows[i].id])
            guard rows[i].reactions != reactions || (rows[i].kind == .rick && rows[i].rating != rating) else { continue }
            rows[i].reactions = reactions
            if rows[i].kind == .rick { rows[i].rating = rating }
            rows[i].contentVersion += 1
        }
    }

    // MARK: rows

    private var showsTurn: Bool { turnSegment != nil && turnSegment == segmentID }

    private func index(of id: String) -> Int? { rows.lastIndex { $0.id == id } }

    /// The reply being written now, which is not stored yet and so cannot be reacted to or rated.
    func isStreaming(_ id: String) -> Bool { streamingID == id }

    /// Typing dots while a turn runs and nothing of the reply has landed yet.
    var awaitsReply: Bool {
        switch status {
        case .thinking, .step: lastIsPending
        case .idle, .needsYou, .macWorking, .failed: false
        }
    }

    /// Runs on every change of `rows`. O(rows) integer and id compares and no allocation while only a row's content changed (the streaming tail: one in-place patch, so the transcript is told once and nothing is rebuilt);
    /// O(rows) to rebuild when rows came, went or changed visibility. Each value is stored only when it changed, so what reads it is not rebuilt for nothing.
    private func rowsChanged() {
        syncVisible()
        let newest = rows.last { $0.kind == .rick }?.id
        if newest != newestReplyID { newestReplyID = newest }
        let browsed = rows.lastIndex { $0.browsed && !$0.drawsNothing }
        if browsed.map({ rows[$0].id }) != browsedReplyID { browsedReplyID = browsed.map { rows[$0].id } }
        let onPhone = browsed.map { at in rows[..<at].last { $0.kind == .user }?.via == .phone } ?? false
        if onPhone != browsedOnPhone { browsedOnPhone = onPhone }
        let pending = rows.last.map { $0.kind != .rick || ($0.text.isEmpty && $0.reply == nil) } ?? true
        if pending != lastIsPending { lastIsPending = pending }
        recountUnseen()
    }

    /// Every edit of a row bumps its `contentVersion`, so same id, kind and version mean the row on screen is current.
    private func syncVisible() {
        var at = 0
        var edited: (index: Int, row: ChatRow)?
        var rebuild = rebuildVisible
        if !rebuild {
            for row in rows where !row.drawsNothing {
                guard at < visibleRows.count, visibleRows[at].id == row.id, visibleRows[at].kind == row.kind else { rebuild = true; break }
                if visibleRows[at].contentVersion != row.contentVersion {
                    if edited != nil { rebuild = true; break }
                    edited = (at, row)
                }
                at += 1
            }
        }
        if rebuild || at != visibleRows.count {
            rebuildVisible = false
            visibleRows = rows.filter { !$0.drawsNothing }
        } else if let edited {
            visibleRows[edited.index] = edited.row
        }
    }

    private func recountUnseen() {
        guard let since = unseenSince else { return }
        let count = visibleRows.count { $0.sentAt > since && $0.kind != .user && $0.kind != .system }
        if count != unseen { unseen = count }
    }

    /// Counts the replies that arrive after `since`, for the jump button, or stops counting with nil. Touches only `unseen`.
    func trackUnseen(since: Date?) {
        unseenSince = since
        if unseen != 0 { unseen = 0 }
        recountUnseen()
    }

    private func append(_ row: ChatRow) {
        rows.insert(row, at: rows.count - overlayCount)
        trim()
    }

    private func update(_ id: String, _ change: (inout ChatRow) -> Void) {
        guard let i = index(of: id) else { return }
        var row = rows[i]
        change(&row)
        guard row != rows[i] else { return }
        row.contentVersion = rows[i].contentVersion + 1
        rows[i] = row
    }

    // MARK: files on screen

    /// A file Quick Look opened or closed. Counted, because the same file can sit in two rows.
    func previewChanged(from old: URL?, to new: URL?) {
        if let old { previewing[old.lastPathComponent, default: 1] -= 1 }
        if let new { previewing[new.lastPathComponent, default: 0] += 1 }
        previewing = previewing.filter { $0.value > 0 }
    }

    /// The attachments of the loaded rows and any open in Quick Look: what the attachment cache must keep. O(rows).
    var shownFiles: Set<String> {
        var files = Set(previewing.keys)
        for row in rows {
            for media in row.media {
                switch media.source {
                case .image(let file, _, _), .file(_, let file, _): if !file.isEmpty { files.insert(file) }
                }
            }
        }
        return files
    }

    // MARK: Mac work in the thread

    /// Approvals waiting on the person sit at the end of the thread. Answered ones stay where they were asked, for as long as the snapshot holds them (its newest 50, which pruning keeps 30 days). O(rows + A) for the A approvals in the snapshot.
    /// A snapshot that holds the same tasks and approvals as the last one (a heartbeat moved only the Mac's `lastSeen`) does nothing.
    func applyWork(_ snapshot: MacWorkSnapshot) {
        let incoming = Dictionary(snapshot.tasks.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        guard incoming != tasks || snapshot.approvals != approvals else { return }
        let before = tasks
        tasks = incoming
        for (id, task) in incoming where before[id] != task { cardChanged(id) }
        approvals = snapshot.approvals
        refreshOverlay()
    }

    /// A task card reads its own record, so its height changes without its row changing. A new version makes the transcript measure the row again instead of drawing the next row over it. O(rows).
    func cardChanged(_ task: TaskID) {
        for i in rows.indices {
            guard case .macWork(let id) = rows[i].kind, id == task else { continue }
            rows[i].contentVersion += 1
        }
    }

    private func refreshOverlay() {
        let previous = rows.suffix(overlayCount)
        var next: [ChatRow] = []
        for approval in approvals where approval.state == .pending && next.count < Self.overlayCap && belongs(approval) {
            var row = ChatRow(id: "approval-" + approval.id, kind: .approval(approval.id), text: approval.summary, sentAt: approval.createdAt)
            if let old = previous.first(where: { $0.id == row.id }) { row.contentVersion = old.contentVersion }
            next.append(row)
        }
        placeAnswered()
        guard Array(rows.suffix(overlayCount)) != next else { return }
        rows.removeLast(overlayCount)
        rows.append(contentsOf: next)
        overlayCount = next.count
    }

    private func belongs(_ approval: ApprovalView) -> Bool {
        approval.taskID.flatMap { tasks[$0]?.conversation }.map { $0 == segmentID } ?? true
    }

    /// Puts each answered approval of this thread among the loaded messages by the time it was asked. With older messages still unloaded, only those asked since the oldest loaded one belong.
    private func placeAnswered() {
        let end = rows.count - overlayCount
        var known: [String: ChatRow] = [:]
        var resolvedLoaded = false
        for row in rows {
            switch row.kind {
            case .approval: if known[row.id] == nil { known[row.id] = row }
            case .approvalResolved: resolvedLoaded = true; if known[row.id] == nil { known[row.id] = row }
            default: break
            }
        }
        let since = hasOlder ? rows[..<end].first { if case .approvalResolved = $0.kind { false } else { true } }?.sentAt ?? .distantFuture : .distantPast
        let answered = approvals.filter { $0.state != .pending && $0.createdAt >= since && belongs($0) }.sorted { $0.createdAt < $1.createdAt }
        guard !answered.isEmpty || resolvedLoaded else { return }
        let messages = rows[..<end].filter { if case .approvalResolved = $0.kind { false } else { true } }
        var merged: [ChatRow] = []
        var next = answered.makeIterator()
        var waiting = next.next()
        func flush(before date: Date?) {
            while let approval = waiting, date.map({ approval.createdAt <= $0 }) ?? true {
                var row = ChatRow(id: "approval-" + approval.id, kind: .approvalResolved(approval.id), text: approval.summary, sentAt: approval.createdAt)
                if let old = known[row.id] { row.contentVersion = old.contentVersion + (old.kind == row.kind && old.text == row.text ? 0 : 1) }
                merged.append(row)
                waiting = next.next()
            }
        }
        for message in messages {
            flush(before: message.sentAt)
            merged.append(message)
        }
        flush(before: nil)
        guard !rows[..<end].elementsEqual(merged, by: { $0.id == $1.id && $0.contentVersion == $1.contentVersion && $0.kind == $1.kind }) else { return }
        rows.replaceSubrange(..<end, with: merged)
    }

    // MARK: draft

    private static func draftKey(_ id: String?) -> String { "rick.draft." + (id ?? "main") }

    private static func savedDraft(for id: String?) -> String {
        UserDefaults.standard.string(forKey: draftKey(id)) ?? ""
    }

    /// One task serves every key: a key only moves the deadline, so typing makes no task per key.
    private func saveDraftSoon() {
        draftDirty = true
        draftDue = .now + .milliseconds(400)
        guard draftSave == nil else { return }
        draftSave = Task { [self] in
            while let due = draftDue {
                guard (try? await Task.sleep(until: due, tolerance: .milliseconds(100), clock: .continuous)) != nil else { return }
                if draftDue == due { flushDraft() }
            }
        }
    }

    /// Writes an unsaved change now: when the thread changes or the scene leaves the screen.
    private func flushDraft() {
        guard draftDirty else { return }
        draftDirty = false
        draftSave?.cancel()
        (draftSave, draftDue) = (nil, nil)
        Self.store(String(draftText.prefix(Self.draftLimit)), for: Self.draftKey(segmentID))
    }

    private static func store(_ text: String, for key: String) {
        if text.isEmpty { UserDefaults.standard.removeObject(forKey: key) } else { UserDefaults.standard.set(text, forKey: key) }
    }
}
