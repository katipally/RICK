import Foundation
import RChat
import RHome
import RStore
import RTools

extension ChatStore {
    /// The card with this id as the chat holds it now, which a tap keeps current.
    func card(_ id: String) -> WidgetCard? {
        for message in messages.reversed() {
            for case .widget(let card) in message.reply.parts where card.id == id { return card }
        }
        return nil
    }

    /// The taps and composer calls being run, so a second tap on the same card, from another view of it or before the first one answered, is refused instead of running the call twice.
    private static var inFlight: Set<String> = []

    /// True while a tap or the composer's call is running, so the notch stays under the pointer's tap and any question it raises.
    var isActing: Bool { !Self.inFlight.isEmpty }

    private static func busy(_ action: WidgetAction) -> ToolStep {
        ToolStep(name: action.tool, argument: action.summary, status: .failed, result: String(localized: "Still working on the last tap."))
    }

    /// Runs a tap on a part of `card`: the part's tool call goes through the gate like the model's own, the card becomes what the call made (its own card, else the result with the Undo the part named, or for an Undo itself the neutral "Undone" line that replaces the claim it reversed),
    /// and the call joins the chat as a step the model reads next turn. Refused while a reply is running, since a step added then would land inside it, and for a button whose time has passed.
    func runCard(_ card: WidgetCard, _ run: WidgetCard.Run) async -> ToolStep {
        guard phase == .idle else {
            return ToolStep(name: run.action.tool, argument: run.action.summary, status: .failed, result: String(localized: "Rick is replying. Try again when it is done."))
        }
        if let expiry = run.expiry, expiry <= .now {
            return ToolStep(name: run.action.tool, argument: run.action.summary, status: .failed, result: String(localized: "That button has expired."))
        }
        guard Self.inFlight.insert(card.id).inserted else { return Self.busy(run.action) }
        defer { Self.inFlight.remove(card.id) }
        let result = await core.cardActions.run(run.action, origin: .cardTap)
        if let next = Self.replacement(for: card, after: result, run) { await replace(with: next, undoing: run.key == "undo" ? card : nil) }
        await keep(result.step, label: run.label)
        return result.step
    }

    /// Runs a tool call the composer built, such as the `/routine` form's, with no model turn. It joins the chat as the person's `line` and a reply of the step and the card the call made, so the card edits in place like any other.
    /// False when nothing was done, with the reason in `errorText`; the person's draft is not touched either way. Once the call has run it is true even when the chat could not record it, so the form does not close on a call that is made again.
    func runDirect(_ action: WidgetAction, line: String) async -> Bool {
        guard phase == .idle else { errorText = String(localized: "Rick is replying. Try again when it is done."); return false }
        guard Self.inFlight.insert(action.summary + line).inserted else { errorText = Self.busy(action).result; return false }
        defer { Self.inFlight.remove(action.summary + line) }
        let result = await core.cardActions.run(action, origin: .composer)
        guard result.step.status == .done else {
            errorText = result.step.status == .denied ? String(localized: "Declined. Nothing was changed.") : result.step.result
            return false
        }
        do {
            let shownBefore = activeSegmentID
            if messages.isEmpty { try await sessions.closeCurrentSegment() } // the greeting is what the person sees, so an unseen live chat is not where the action goes
            let opened = try await core.runner.open(.live, content: [.text(line)], source: .notch)
            core.runner.release(opened.segmentID)
            activeSegmentID = opened.segmentID
            if opened.startedNew { messages = [] }
            else if shownBefore != opened.segmentID { messages = await shownRows(of: opened.segmentID) }
            if let id = opened.userMessageID, !messages.contains(where: { $0.id == id }) { messages.append(.user(id: id, content: [.text(line)])) }
            let content: [ContentBlock] = [.tool(result.step)] + (result.card.map { [.widget($0)] } ?? [])
            guard let id = try await core.runner.appendReply(content, to: opened.segmentID) else { errorText = Self.unrecorded; return true }
            messages.append(DisplayMessage(id: id, role: .assistant, reply: Reply(blocks: content, end: .complete)))
            onUserSend?()
        } catch {
            errorText = Self.storageFailure(error)
        }
        return true
    }

    private static let unrecorded = String(localized: "Done, but Rick started replying before the chat could note it.")

    static func replacement(for card: WidgetCard, after result: CardActions.Result, _ run: WidgetCard.Run) -> WidgetCard? {
        if let made = result.card { return WidgetCard(id: card.id, tree: made.tree, fallback: made.fallback) }
        guard result.step.status == .done, run.undo != nil || run.key == "undo", let tree = try? WidgetTree.notice(result.step.result, tone: run.key == "undo" ? .neutral : .success, undo: run.undo) else { return nil }
        return WidgetCard(id: card.id, tree: tree, fallback: WidgetCard.fallback(result.step.result, for: tree))
    }

    /// `undone` is the card an Undo has just reversed: its words stay on the reply as what no longer holds, so the reply's own text, which was written before and is left as it was, reads as superseded.
    private func replace(with next: WidgetCard, undoing undone: WidgetCard? = nil) async {
        guard let index = messages.lastIndex(where: { $0.reply.parts.contains { if case .widget(let card) = $0 { card.id == next.id } else { false } } }), messages[index].reply.end != nil else { return }
        var reply = messages[index].reply
        reply.apply(.widgetUpdate(id: next.id, patch: WidgetPatch(target: nil, node: next.tree.root), fallback: next.fallback))
        if let undone { reply.markReverted(card: next.id, undone.fallback) }
        messages[index].reply = reply
        let (id, status, blocks) = (messages[index].id, MessageRecord.Status(reply.end), reply.blocks)
        do {
            try await sessions.updateStatus(messageID: id, status: status, content: blocks)
            if undone != nil, let segment = activeSegmentID { core.runner.forget(segment) } // what the model holds of this chat predates the undo; it reads the saved chat, which now says so, with the next message
        } catch { RickLog.error("Could not save the card as it changed: \(error.localizedDescription)") }
    }

    /// A finished tap leaves only its step for the model; the card already says what changed. A tap that did not change anything says so in words.
    private func keep(_ step: ToolStep, label: String) async {
        guard let segment = activeSegmentID else { return }
        var content: [ContentBlock] = [.tool(step)]
        switch step.status {
        case .done: break
        case .denied: content.append(.text(String(localized: "\(label): declined. Nothing was changed.")))
        default: content.append(.text(String(localized: "\(label): did not work. \(step.result)")))
        }
        do {
            guard let id = try await core.runner.appendReply(content, to: segment) else { errorText = Self.unrecorded; return }
            messages.append(DisplayMessage(id: id, role: .assistant, reply: Reply(blocks: content, end: .complete)))
        } catch { errorText = Self.storageFailure(error) }
    }
}
